import Foundation

/// Keeps the screen on while someone is reading, and only then.
///
/// Reading a page touches nothing, so a reader has to hold off the system's auto-lock. Held
/// for as long as a book is open, though, a phone put down on a page stays lit until its
/// battery is gone, and the screen is most of what a book costs. So the hold lasts for a
/// while after each sign of reading. After that the system's own auto-lock takes over, which
/// dims first, and a touch stops it.
@MainActor
public final class StayAwake {
    /// Longer than a page takes, even a full one on a large iPad.
    public static let patience = Duration.seconds(180)

    /// Whether the person wants the screen kept on at all.
    public var wanted = false {
        didSet {
            guard wanted != oldValue else { return }
            if wanted { touched() } else { rest() }
        }
    }
    public private(set) var holding = false

    private let patience: Duration
    private let hold: (Bool) -> Void
    private var last = ContinuousClock.now
    private var watching: Task<Void, Never>?

    /// - Parameter hold: told true to keep the screen on, false to let the system lock it.
    public init(patience: Duration = StayAwake.patience, hold: @escaping (Bool) -> Void) {
        self.patience = patience
        self.hold = hold
    }

    /// A page turned, a control was used: someone is there. Cheap enough for every frame of a scroll.
    public func touched() {
        guard wanted else { return }
        last = .now
        guard !holding else { return }
        set(true)
        watching = Task { [weak self] in
            while let until = self?.until, until > .now {
                try? await Task.sleep(until: until, tolerance: .seconds(1))
                if Task.isCancelled { return }
            }
            self?.rest()
        }
    }

    private var until: ContinuousClock.Instant { last + patience }

    private func rest() {
        watching?.cancel()
        watching = nil
        set(false)
    }

    private func set(_ on: Bool) {
        guard on != holding else { return }
        holding = on
        hold(on)
    }
}
