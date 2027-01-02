import Foundation
import Synchronization
import Testing
@testable import BinderyKit

// Inside the suite that owns the stub server, so the two never run at once.
extension SyncTests {
    @Suite @MainActor struct DiagnosticsTests {
        let file = Fixtures.temporaryDirectory().appending(path: "diagnostics.json")
        let api = BinderyAPI(server: "http://stub.test", token: "secret", session: StubServer.session())!

        func log(enabled: Bool = true) -> DiagnosticsLog {
            DiagnosticsLog(file: file, enabled: enabled, resource: ["service.name": "bindery-ios"], session: StubServer.session())
        }

        /// Serves a session naming a collector, and answers what is sent there with `status`.
        func serve(otlp: String?, status: Int = 200, got: @escaping @Sendable (URLRequest, Data) -> Void = { _, _ in }) {
            StubServer.log = []
            StubServer.handler = { request, body in
                if request.url?.host() == "collector.test" {
                    got(request, body ?? Data())
                    return .init(status: status, body: Data("{}".utf8))
                }
                let telemetry = otlp.map { ",\"telemetry\":{\"otlp\":\"\($0)\"}" } ?? ""
                return .init(body: Data("{\"api\":{\"version\":\"1.3\"},\"server\":{\"name\":\"T\",\"version\":\"1\"},\"account\":{\"displayName\":\"Sam\"},\"device\":{\"id\":\"d\"}\(telemetry)}".utf8))
            }
        }

        @Test func sendsWhatIsWaitingToTheCollectorWithNoCredential() async throws {
            let sent = Mutex<[(URLRequest, Data)]>([])
            serve(otlp: "https://collector.test/") { request, body in sent.withLock { $0.append((request, body)) } }
            let log = log()
            log.record([DiagnosticEvent("reading", at: Date(timeIntervalSince1970: 0), ["seconds": .int(60), "low_power": .bool(false), "gone": nil])])
            await log.send(asking: api)

            let (request, body) = try #require(sent.withLock { $0.first })
            #expect(request.url?.absoluteString == "https://collector.test/v1/logs")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let text = String(decoding: body, as: UTF8.self)
            #expect(!text.contains("secret") && !text.contains("Sam") && !text.contains("gone"))
            #expect(text.contains(#"{"key":"seconds","value":{"intValue":"60"}}"#))
            #expect(text.contains(#"{"key":"low_power","value":{"boolValue":false}}"#))
            #expect(text.contains(#"{"key":"occurred_at","value":{"stringValue":"1970-01-01T00:00:00Z"}}"#))
            #expect(text.contains(log.install))
            // Stamped as sent, or Loki would drop it as too far behind.
            let stamp = try #require(text.firstMatch(of: /"timeUnixNano":"(\d+)"/)?.1)
            #expect(abs(Double(stamp)! / 1e9 - Date.now.timeIntervalSince1970) < 60)
            #expect(log.waiting.isEmpty && self.log().waiting.isEmpty)
        }

        @Test func asksNothingWithNothingToSendAndKeepsItWithNowhereToSendIt() async {
            serve(otlp: nil)
            let log = log()
            await log.send(asking: api)
            #expect(StubServer.log.isEmpty)
            log.record([DiagnosticEvent("reading", [:])])
            await log.send(asking: api)
            #expect(log.waiting.count == 1)
        }

        @Test(arguments: [(503, 1), (429, 1), (404, 1), (400, 0)])
        func keepsWhatDidNotArriveButNotWhatNeverWill(status: Int, left: Int) async {
            serve(otlp: "https://collector.test", status: status)
            let log = log()
            log.record([DiagnosticEvent("reading", [:])])
            await log.send(asking: api)
            #expect(log.waiting.count == left)
        }

        @Test func forgetsEverythingWhenSwitchedOff() async {
            let log = log()
            log.record([DiagnosticEvent("reading", [:])])
            let install = log.install
            #expect(self.log().waiting.count == 1 && self.log().install == install)
            log.enabled = false
            log.record([DiagnosticEvent("reading", [:])])
            #expect(log.waiting.isEmpty && log.install != install)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }

        @Test func keepsTheNewestWhenNobodyCollects() {
            let log = log()
            log.record((0..<600).map { DiagnosticEvent("n", ["i": .int($0)]) })
            #expect(log.waiting.count == 500 && log.waiting.first?.fields["i"] == .int(100))
        }
    }
}

@Suite struct DiagnosticShapes {
    @Test func aStretchSaysWhatItCost() throws {
        let start = Date(timeIntervalSince1970: 1000)
        var stretch = ReadingStretch(at: start, power: .init(percent: 80, charging: false))
        stretch.touch(at: start + 30, turned: true)
        stretch.touch(at: start + 40)
        #expect(stretch.ended(at: start + 5, power: nil) == nil)
        let event = try #require(stretch.ended(at: start + 100, power: .init(percent: 78, charging: false), ["theme": .string("dark")]))
        #expect(event.fields == [
            "seconds": .int(100), "turns": .int(1), "idle_seconds": .int(60), "battery_start": .int(80), "battery_end": .int(78),
            "charging": .bool(false), "theme": .string("dark"),
        ])
    }

    @Test func followsTheHeaviestPathOfTheThreadAtFault() throws {
        let json = """
        {"callStackPerThread":true,"callStacks":[
          {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"Other","offsetIntoBinaryTextSegment":1,"sampleCount":99}]},
          {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"Bindery","binaryUUID":"AA","offsetIntoBinaryTextSegment":10,"sampleCount":20,
            "subFrames":[{"binaryName":"UIKit","binaryUUID":"BB","offsetIntoBinaryTextSegment":5,"sampleCount":3},
                         {"binaryName":"Bindery","binaryUUID":"AA","offsetIntoBinaryTextSegment":30,"sampleCount":17}]}]}]}
        """
        let path = try #require(CallStack.heaviest(Data(json.utf8)))
        #expect(path.frames == "Bindery+10\nBindery+30" && path.images == "Bindery=AA")
        #expect(CallStack.heaviest(Data("{}".utf8)) == nil)
    }

    @Test @MainActor func aShelfSavedBeforeThisSettingIsStillRead() throws {
        let directory = Fixtures.temporaryDirectory()
        let old = #"{"books":[],"positions":[],"pairing":{"serverURL":"http://s.test","serverName":"S","rejected":false},"syncSettings":{"downloadAll":false,"wifiOnly":true,"backgroundRefresh":true,"notifyUpdates":true,"liveActivity":true}}"#
        try Data(old.utf8).write(to: directory.appending(path: "shelf.json"))
        let shelf = Shelf(directory: directory, vault: MemoryVault())
        #expect(shelf.pairing?.serverName == "S")
        #expect(!shelf.syncSettings.downloadAll && shelf.syncSettings.wifiOnly && shelf.syncSettings.shareDiagnostics)
    }
}
