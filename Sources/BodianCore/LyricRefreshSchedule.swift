import Foundation

/// 计算歌词和跑马灯的按需刷新延迟，在无需动画的静止阶段避免 30 Hz 空转唤醒。
public enum LyricRefreshSchedule {
    public static let frameInterval: TimeInterval = 1.0 / 30.0

    public static func nextDelay(
        positionMs: Int,
        playbackRate: Double,
        activeLineStartMs: Int?,
        activeLineEndMs: Int?,
        nextLineStartMs: Int?,
        words: [SyncedLyricWord],
        karaokeEnabled: Bool,
        marqueeCycle: MarqueeCycle?,
        marqueeAge: Double,
        isTransitioning: Bool
    ) -> TimeInterval? {
        if isTransitioning { return frameInterval }
        guard playbackRate > 0 else { return nil }

        var waits: [TimeInterval] = []

        if let cycle = marqueeCycle {
            let elapsed = (max(0, marqueeAge) + cycle.firstCycleTimeOffset)
                .truncatingRemainder(dividingBy: cycle.period)
            if elapsed >= cycle.startHold && elapsed < cycle.startHold + cycle.travel {
                return frameInterval
            }
            let wait = (elapsed < cycle.startHold ? (cycle.startHold - elapsed) : (cycle.period - elapsed)) / playbackRate
            if wait > 0, wait.isFinite { waits.append(wait) }
        }

        if karaokeEnabled && !words.isEmpty {
            let pos = Double(positionMs)
            let edge = KaraokeFill.wordEdgeSoftenBand
            var nextWordStartMs: Double?
            for word in words {
                let eff = Double(max(word.durationMs, KaraokeFill.minWordDurationMs))
                let sweepStartMs = Double(word.startMs) - edge * eff
                let sweepEndMs = Double(word.startMs) + (1.0 + edge) * eff
                if pos >= sweepStartMs && pos < sweepEndMs {
                    return frameInterval
                }
                if sweepStartMs > pos {
                    nextWordStartMs = nextWordStartMs.map { min($0, sweepStartMs) } ?? sweepStartMs
                }
            }
            if let nextWordStartMs {
                let wait = (nextWordStartMs - pos) / (1000.0 * playbackRate)
                if wait > 0, wait.isFinite { waits.append(wait) }
            }
        }

        let nextBoundaryMs: Int?
        if let nextLineStartMs {
            nextBoundaryMs = nextLineStartMs
        } else if activeLineStartMs != nil {
            nextBoundaryMs = activeLineEndMs
        } else {
            nextBoundaryMs = nil
        }
        if let nextBoundaryMs {
            let wait = Double(nextBoundaryMs - positionMs) / (1000.0 * playbackRate)
            if wait > 0, wait.isFinite { waits.append(wait) }
        }

        guard let minWait = waits.min() else { return nil }
        return max(frameInterval, minWait)
    }

    public static func marqueeNextDelay(cycle: MarqueeCycle?, age: Double, isPlaying: Bool) -> TimeInterval? {
        guard isPlaying, let cycle else { return nil }
        let elapsed = (max(0, age) + cycle.firstCycleTimeOffset)
            .truncatingRemainder(dividingBy: cycle.period)
        if elapsed >= cycle.startHold && elapsed < cycle.startHold + cycle.travel {
            return frameInterval
        }
        let wait = elapsed < cycle.startHold ? (cycle.startHold - elapsed) : (cycle.period - elapsed)
        return max(frameInterval, wait > 0 && wait.isFinite ? wait : frameInterval)
    }
}
