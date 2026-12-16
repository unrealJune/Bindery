import SwiftUI

/// What the scrubber feels like: a firm catch when it is taken hold of, a crisp click at
/// every step, and a harder one at a chapter.
///
/// The generators are kept, and woken when the finger lands. `sensoryFeedback` wakes the
/// engine as it plays, and a click that comes late is felt as a buzz.
@MainActor final class ScrubFeedback {
    #if os(iOS)
    private let hold = UIImpactFeedbackGenerator(style: .medium)
    private let click = UIImpactFeedbackGenerator(style: .rigid)

    func prepare() {
        hold.prepare()
        click.prepare()
    }

    func caught() { hold.impactOccurred() }

    func moved(_ landmark: Bool) {
        click.impactOccurred(intensity: landmark ? 1 : 0.55)
        click.prepare()
    }
    #else
    func prepare() {}
    func caught() { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
    func moved(_ landmark: Bool) {
        NSHapticFeedbackManager.defaultPerformer.perform(landmark ? .levelChange : .alignment, performanceTime: .now)
    }
    #endif
}
