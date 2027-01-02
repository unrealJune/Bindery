import Foundation

/// A number, a flag or a few words, said about an event.
public enum DiagnosticValue: Codable, Sendable, Equatable {
    case int(Int), double(Double), bool(Bool), string(String)

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let flag = try? value.decode(Bool.self) { self = .bool(flag) }
        else if let whole = try? value.decode(Int.self) { self = .int(whole) }
        else if let number = try? value.decode(Double.self) { self = .double(number) }
        else { self = .string(try value.decode(String.self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .int(let whole): try value.encode(whole)
        case .double(let number): try value.encode(number)
        case .bool(let flag): try value.encode(flag)
        case .string(let text): try value.encode(text)
        }
    }

    /// To a thousandth, which is finer than anything measured here; nil for what is not a number.
    public static func rounded(_ number: Double) -> DiagnosticValue? {
        number.isFinite ? .double((number * 1000).rounded() / 1000) : nil
    }
}

/// Something that says how the app is running. Never what is read, or by whom.
public struct DiagnosticEvent: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var at: Date
    public var fields: [String: DiagnosticValue]

    public init(_ name: String, at: Date = .now, _ fields: [String: DiagnosticValue?]) {
        self.name = name
        self.at = at
        self.fields = fields.compactMapValues { $0 }
    }
}

/// What the app has noticed about itself, kept until it can be sent to the collector the
/// server's operator named (docs/CLIENT-API.md §3.1).
///
/// That collector is not Bindery: it is sent no credential, and what goes to it carries a
/// random install id, never the token, the account, or anything about a book.
@MainActor
public final class DiagnosticsLog {
    /// Months of reading. Past it the oldest go: nobody has asked for them.
    static let most = 500
    static let batch = 200

    private struct Saved: Codable {
        var install = UUID().uuidString.lowercased()
        var events: [DiagnosticEvent] = []
    }

    /// Off, nothing is noted, and what was noted is forgotten, the install id with it.
    public var enabled: Bool { didSet { if !enabled { clear() } } }

    private let file: URL
    private let resource: [String: String]
    private let session: URLSession
    private var saved: Saved
    private var sending = false

    public var waiting: [DiagnosticEvent] { saved.events }
    var install: String { saved.install }

    /// - Parameter resource: what is reporting — a service name, versions, a device model.
    public init(file: URL, enabled: Bool, resource: [String: String], session: URLSession = BinderyAPI.defaultSession) {
        self.file = file
        self.enabled = enabled
        self.resource = resource
        self.session = session
        saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        if !enabled { clear() }
    }

    public func record(_ events: [DiagnosticEvent]) {
        guard enabled, !events.isEmpty else { return }
        saved.events.append(contentsOf: events)
        saved.events.removeFirst(max(0, saved.events.count - Self.most))
        save()
    }

    public func clear() {
        saved = Saved()
        try? FileManager.default.removeItem(at: file)
    }

    private func save() {
        try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }

    /// Sends what is waiting. The server is asked where each time there is something to
    /// send, so an operator who stops inviting it stops getting it.
    public func send(asking api: BinderyAPI) async {
        guard enabled, !sending, !saved.events.isEmpty else { return }
        sending = true
        defer { sending = false }

        guard let named = try? await api.sessionInfo().telemetry?.otlp, let base = BinderyAPI.normalize(named) else { return }

        while enabled, !saved.events.isEmpty {
            let going = Array(saved.events.prefix(Self.batch))
            var request = URLRequest(url: base.appending(path: "v1/logs"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let from = resource.merging(["device.id": saved.install]) { _, new in new }
            guard let body = try? OTLP.logs(going, from: from, sentAt: .now) else { return }
            request.httpBody = body

            guard let (_, response) = try? await session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return }
            // Refused as it is, it would be refused for ever, and hold back what comes after.
            let refused = (400..<500).contains(status) && ![401, 403, 404, 408, 429].contains(status)
            guard (200..<300).contains(status) || refused else { return }

            let gone = Set(going.map(\.id))
            saved.events.removeAll { gone.contains($0.id) }
            save()
        }
    }
}

/// OpenTelemetry's JSON, as much of it as log records need.
enum OTLP {
    /// The body of a `POST /v1/logs`. An event's name is the record's body and its fields are
    /// attributes, as the KOReader plugin sends them.
    ///
    /// Records are stamped with when they are sent, and say when they happened in
    /// `occurred_at`. Loki drops what is over an hour older than the newest line of its
    /// stream, and every iPhone and iPad shares one: a phone that sends yesterday's reading
    /// after an iPad sent today's would lose it, and be told it had arrived.
    static func logs(_ events: [DiagnosticEvent], from resource: [String: String], sentAt: Date) throws -> Data {
        let sent = String(Int(sentAt.timeIntervalSince1970 * 1000)) + "000000"
        let records = events.map { event -> [String: Any] in
            var fields = event.fields
            fields["occurred_at"] = .string(event.at.formatted(.iso8601))
            return [
                "timeUnixNano": sent, "severityNumber": 9, "severityText": "INFO",
                "body": ["stringValue": event.name], "attributes": attributes(fields),
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["resourceLogs": [[
            "resource": ["attributes": attributes(resource.mapValues { .string($0) })],
            "scopeLogs": [["scope": ["name": "bindery.apple"], "logRecords": records]],
        ]]], options: .sortedKeys)
    }

    private static func attributes(_ fields: [String: DiagnosticValue]) -> [[String: Any]] {
        fields.sorted { $0.key < $1.key }.map { key, value in
            let said: [String: Any] = switch value {
            case .int(let whole): ["intValue": String(whole)] // 64-bit integers are strings in OTLP's JSON
            case .double(let number): ["doubleValue": number]
            case .bool(let flag): ["boolValue": flag]
            case .string(let text): ["stringValue": text]
            }
            return ["key": key, "value": said]
        }
    }
}

/// The part of a MetricKit call-stack tree that says what happened, short enough to send.
public enum CallStack {
    /// The path most samples took down the thread at fault, as `binary+offset` frames, and the
    /// build of each binary in it: with the matching dSYM, `atos` turns that into lines.
    public static func heaviest(_ json: Data, frames most: Int = 60) -> (frames: String, images: String)? {
        guard let tree = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = tree["callStacks"] as? [[String: Any]] else { return nil }

        func samples(_ frame: [String: Any]) -> Int { frame["sampleCount"] as? Int ?? 0 }
        func roots(_ stack: [String: Any]) -> [[String: Any]] { stack["callStackRootFrames"] as? [[String: Any]] ?? [] }
        func weight(_ stack: [String: Any]) -> Int { roots(stack).map(samples).reduce(0, +) }

        let blamed = stacks.filter { $0["threadAttributed"] as? Bool == true }
        guard let stack = (blamed.isEmpty ? stacks : blamed).max(by: { weight($0) < weight($1) }) else { return nil }

        var path: [String] = []
        var images: [String] = []
        var next = roots(stack).max { samples($0) < samples($1) }
        while let frame = next, path.count < most {
            let binary = frame["binaryName"] as? String ?? "?"
            path.append("\(binary)+\(frame["offsetIntoBinaryTextSegment"] as? Int ?? 0)")
            if let build = frame["binaryUUID"] as? String, !images.contains("\(binary)=\(build)") { images.append("\(binary)=\(build)") }
            next = (frame["subFrames"] as? [[String: Any]])?.max { samples($0) < samples($1) }
        }
        return path.isEmpty ? nil : (path.joined(separator: "\n"), images.joined(separator: "\n"))
    }
}

/// One stretch of reading, from the book appearing to the screen leaving it, and what it cost.
public struct ReadingStretch: Sendable {
    /// The battery, 0–100, and whether it was being charged.
    public struct Power: Sendable {
        public var percent: Int
        public var charging: Bool
        public init(percent: Int, charging: Bool) { self.percent = percent; self.charging = charging }
    }

    private let began: Date
    private let power: Power?
    private var touched: Date
    private var turns = 0

    public init(at: Date = .now, power: Power?) {
        began = at
        touched = at
        self.power = power
    }

    public mutating func touch(at: Date = .now, turned: Bool = false) {
        touched = at
        if turned { turns += 1 }
    }

    /// nil for a glance, which measures nothing.
    public func ended(at: Date = .now, power end: Power?, _ more: [String: DiagnosticValue?] = [:]) -> DiagnosticEvent? {
        let seconds = at.timeIntervalSince(began)
        guard seconds >= 10 else { return nil }
        var fields: [String: DiagnosticValue?] = [
            "seconds": .int(Int(seconds)),
            "turns": .int(turns),
            // How long the book lay open after the last touch: a screen lit for nobody.
            "idle_seconds": .int(Int(max(0, at.timeIntervalSince(touched)))),
            "battery_start": power.map { .int($0.percent) },
            "battery_end": end.map { .int($0.percent) },
            "charging": power.flatMap { start in end.map { .bool(start.charging || $0.charging) } },
        ]
        fields.merge(more) { own, _ in own }
        return DiagnosticEvent("reading", at: at, fields)
    }
}
