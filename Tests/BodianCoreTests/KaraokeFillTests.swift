import BodianCore
import XCTest

final class KaraokeFillTests: XCTestCase {
    func testTailClampedAccountsForEdgeSoftenBandOnLongTrailingWord() {
        let words = [
            SyncedLyricWord(text: "Hello ", startMs: 3_000, durationMs: 977),
            SyncedLyricWord(text: "world", startMs: 3_977, durationMs: 29_166),
        ]
        let clamped = KaraokeFill.tailClamped(words, nextLineStartMs: 33_143)
        let finishAtMs = 33_143 - KaraokeFill.lineTailLeadMs
        let fraction = KaraokeFill.fillFraction(for: clamped[1], atMs: finishAtMs)
        XCTAssertGreaterThanOrEqual(fraction, 1.0 + KaraokeFill.wordEdgeSoftenBand)
        XCTAssertLessThan(clamped[1].durationMs, words[1].durationMs)
    }

    func testTailClampedLeavesShortWordWithRoomUntouched() {
        let words = [
            SyncedLyricWord(text: "Stay", startMs: 1_000, durationMs: 400),
        ]
        let clamped = KaraokeFill.tailClamped(words, nextLineStartMs: 2_500)
        XCTAssertEqual(clamped, words)
    }

    func testTailClampedRespectsMinTailFillMsWhenCramped() {
        let words = [
            SyncedLyricWord(text: "Quick", startMs: 950, durationMs: 300),
        ]
        let clamped = KaraokeFill.tailClamped(words, nextLineStartMs: 1_000)
        XCTAssertEqual(clamped[0].durationMs, KaraokeFill.minTailFillMs)
    }
}
