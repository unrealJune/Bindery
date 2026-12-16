import Foundation

/// One slide of the scrubber: where the finger is, as a place in the book.
///
/// The finger starts where the foot is, in the middle of the page, whatever the book is at.
/// So the place it took hold is the place the reader was, the two ends of the track are the
/// two ends of the book, and it is even in between on each side: nothing jumps at the start,
/// and both ends are always in reach.
///
/// It moves in steps, an even distance apart under the finger, with each chapter's start
/// among them. `Scrub.kt` is the same, for Android.
public struct Scrub: Sendable {
    public struct Stop: Sendable, Equatable {
        /// The place, as a fraction of the book.
        public let total: Double
        /// A chapter starts here, or the book does, or it ends.
        public let landmark: Bool
        let x: Double
    }

    public let stops: [Stop]
    private let pitch: Double
    private var index: Int

    public var total: Double { stops[index].total }

    /// - Parameters:
    ///   - from: where the reader is.
    ///   - x: where the finger took hold, in the same measure as `track`.
    ///   - chapters: where each chapter starts.
    ///   - pitch: how far apart the steps are under the finger.
    public init(from: Double, at x: Double, track: ClosedRange<Double>, chapters: [Double], pitch: Double = 7) {
        self.pitch = pitch
        let from = min(1, max(0, from))
        let left = min(track.lowerBound, x - 1)
        let right = max(track.upperBound, x + 1)

        func place(_ total: Double) -> Double {
            total < from ? left + (x - left) * total / from : from < 1 ? x + (right - x) * (total - from) / (1 - from) : x
        }
        func total(_ place: Double) -> Double {
            place < x ? from * (place - left) / (x - left) : from + (1 - from) * (place - x) / (right - x)
        }

        // In order of who gives way: where it began, the ends, chapters, the steps between.
        var kept = [Stop(total: from, landmark: false, x: x)]
        func add(_ total: Double, landmark: Bool, clear: Double) {
            let at = place(total)
            guard total != from, kept.allSatisfy({ abs($0.x - at) >= clear }) else { return }
            kept.append(Stop(total: total, landmark: landmark, x: at))
        }
        add(0, landmark: true, clear: 0)
        add(1, landmark: true, clear: 0)
        for chapter in chapters where chapter > 0 && chapter < 1 { add(chapter, landmark: true, clear: pitch * 0.6) }
        if from > 0 {
            for at in stride(from: x - pitch, to: left, by: -pitch) { add(total(at), landmark: false, clear: pitch * 0.6) }
        }
        if from < 1 {
            for at in stride(from: x + pitch, to: right, by: pitch) { add(total(at), landmark: false, clear: pitch * 0.6) }
        }

        stops = kept.sorted { $0.x < $1.x }
        index = stops.firstIndex { $0.total == from } ?? 0
    }

    public enum Step: Sendable, Equatable { case stop, landmark }

    /// The finger is at `x`. Nil while it is still on the same step; otherwise what it came
    /// to, or passed on the way.
    public mutating func move(to x: Double) -> Step? {
        var next = index
        for candidate in stops.indices where abs(stops[candidate].x - x) < abs(stops[next].x - x) { next = candidate }
        // A little past halfway before it lets go, so a resting finger doesn't chatter.
        guard next != index, abs(stops[index].x - x) > abs(stops[next].x - x) + pitch * 0.2 else { return nil }
        let passed = next > index ? stops[(index + 1)...next] : stops[next..<index]
        index = next
        return passed.contains(where: \.landmark) ? .landmark : .stop
    }
}

extension Epub {
    /// Where each chapter starts, as a fraction of the book: the parts the contents name, or
    /// every part when it names none.
    public var chapterStarts: [Double] {
        spine.indices.filter { $0 == 0 || toc.isEmpty || tocIndex(at: $0) != tocIndex(at: $0 - 1) }.map { spine[$0].start }
    }
}
