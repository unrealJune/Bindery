import Foundation
import Testing
@testable import BinderyKit

@MainActor @Suite struct StayAwakeTests {
    private final class Screen { var said: [Bool] = [] }

    private func make(_ patience: Duration) -> (StayAwake, Screen) {
        let screen = Screen()
        return (StayAwake(patience: patience) { screen.said.append($0) }, screen)
    }

    private func settle(_ awake: StayAwake) async {
        for _ in 0..<500 where awake.holding { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func letsGoWhenNobodyIsReading() async {
        let (awake, screen) = make(.milliseconds(50))
        awake.wanted = true
        #expect(screen.said == [true])
        await settle(awake)
        #expect(screen.said == [true, false])
    }

    @Test func holdsOnWhilePagesTurn() async {
        let (awake, screen) = make(.milliseconds(400))
        let began = ContinuousClock.now
        awake.wanted = true
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(100))
            awake.touched()
        }
        await settle(awake)
        // Once on and once off, however many pages, and not before the last of them had its time.
        #expect(screen.said == [true, false])
        #expect(ContinuousClock.now - began >= .milliseconds(1200))
    }

    @Test func takesHoldAgainWhenReadingGoesOn() async {
        let (awake, screen) = make(.milliseconds(50))
        awake.wanted = true
        await settle(awake)
        awake.touched()
        #expect(screen.said == [true, false, true])
    }

    @Test func neverHoldsWhenNotWanted() {
        let (awake, screen) = make(.seconds(60))
        awake.touched()
        #expect(screen.said.isEmpty)
        awake.wanted = true
        awake.wanted = false
        awake.touched()
        #expect(screen.said == [true, false])
    }
}
