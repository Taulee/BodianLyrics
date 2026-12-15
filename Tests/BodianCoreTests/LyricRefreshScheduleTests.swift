import BodianCore
import Foundation
import XCTest

final class LyricRefreshScheduleTests: XCTestCase {
    private let words = [
        SyncedLyricWord(text: "Hello", startMs: 1_000, durationMs: 500),
        SyncedLyricWord(text: "world", startMs: 3_000, durationMs: 500),
    ]

    func testPausedReturnsNilUnlessTransitioning() {
        XCTAssertNil(LyricRefreshSchedule.nextDelay(
            positionMs: 1_100, playbackRate: 0, activeLineStartMs: 1_000, activeLineEndMs: 4_000,
            nextLineStartMs: 5_000, words: words, karaokeEnabled: true,
            marqueeCycle: nil, marqueeAge: 0, isTransitioning: false
        ))
        XCTAssertEqual(LyricRefreshSchedule.nextDelay(
            positionMs: 1_100, playbackRate: 0, activeLineStartMs: 1_000, activeLineEndMs: 4_000,
            nextLineStartMs: 5_000, words: words, karaokeEnabled: true,
            marqueeCycle: nil, marqueeAge: 0, isTransitioning: true
        ), LyricRefreshSchedule.frameInterval)
    }

    func testActiveKaraokeSweepUsesFrameInterval() {
        let delay = LyricRefreshSchedule.nextDelay(
            positionMs: 1_200, playbackRate: 1, activeLineStartMs: 1_000, activeLineEndMs: 4_000,
            nextLineStartMs: 5_000, words: words, karaokeEnabled: true,
            marqueeCycle: nil, marqueeAge: 0, isTransitioning: false
        )
        XCTAssertEqual(delay, LyricRefreshSchedule.frameInterval)
    }

    func testGapBetweenWordsSleepsUntilNextSweepStart() {
        let delay = LyricRefreshSchedule.nextDelay(
            positionMs: 2_000, playbackRate: 1, activeLineStartMs: 1_000, activeLineEndMs: 4_000,
            nextLineStartMs: 5_000, words: words, karaokeEnabled: true,
            marqueeCycle: nil, marqueeAge: 0, isTransitioning: false
        )!
        // 第二个词 sweepStartMs = 3000 - 0.08 * 500 = 2960 -> 等待 0.96s
        XCTAssertEqual(delay, 0.96, accuracy: 0.001)
    }

    func testKaraokeDisabledSleepsUntilNextLine() {
        let delay = LyricRefreshSchedule.nextDelay(
            positionMs: 1_200, playbackRate: 1, activeLineStartMs: 1_000, activeLineEndMs: 4_000,
            nextLineStartMs: 5_000, words: words, karaokeEnabled: false,
            marqueeCycle: nil, marqueeAge: 0, isTransitioning: false
        )!
        XCTAssertEqual(delay, 3.8, accuracy: 0.001)
    }

    func testAfterLastLineReturnsNil() {
        XCTAssertNil(LyricRefreshSchedule.nextDelay(
            positionMs: 5_000, playbackRate: 1, activeLineStartMs: nil, activeLineEndMs: nil,
            nextLineStartMs: nil, words: [], karaokeEnabled: true,
            marqueeCycle: nil, marqueeAge: 0, isTransitioning: false
        ))
    }

    func testMarqueeHoldSleepsAndTravelRunsAtFrameRate() {
        let cycle = MarqueeCycle(distance: 120, travel: 5.0, hold: 1.0)
        // firstCycleTimeOffset = 1.0, startHold = 2.0, period = 8.0
        // age = 0 -> elapsed = 1.0 (hold 阶段，剩余 1.0s 到 startHold)
        let holdDelay = LyricRefreshSchedule.marqueeNextDelay(cycle: cycle, age: 0, isPlaying: true)!
        XCTAssertEqual(holdDelay, 1.0, accuracy: 0.001)
        // age = 2.0 -> elapsed = 3.0 (travel 阶段)
        let travelDelay = LyricRefreshSchedule.marqueeNextDelay(cycle: cycle, age: 2.0, isPlaying: true)
        XCTAssertEqual(travelDelay, LyricRefreshSchedule.frameInterval)
        // paused -> nil
        XCTAssertNil(LyricRefreshSchedule.marqueeNextDelay(cycle: cycle, age: 2.0, isPlaying: false))
    }

    func testMarqueeHoldInNextDelayScalesWithPlaybackRate() {
        let cycle = MarqueeCycle(distance: 120, travel: 5.0, hold: 1.1)
        // firstCycleTimeOffset = 1.1, startHold = 2.2
        // marqueeAge = 0 -> 歌词时间内剩余停顿 1.1s，在 2x 播放速率下真实等待应为 0.55s
        let delay = LyricRefreshSchedule.nextDelay(
            positionMs: 1_000, playbackRate: 2.0, activeLineStartMs: 1_000, activeLineEndMs: 10_000,
            nextLineStartMs: 12_000, words: [], karaokeEnabled: false,
            marqueeCycle: cycle, marqueeAge: 0, isTransitioning: false
        )!
        XCTAssertEqual(delay, 0.55, accuracy: 0.001)
    }
}
