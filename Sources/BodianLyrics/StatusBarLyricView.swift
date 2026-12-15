import AppKit
import BodianCore
import Combine
import CoreText
import SwiftUI

struct MenuText: Equatable {
    let text: String
    let words: [SyncedLyricWord]
    let width: CGFloat

    init(_ text: String, words: [SyncedLyricWord] = [], font: NSFont, characterLimit: Int = .max) {
        self.text = String(text.prefix(characterLimit))
        width = textWidth(self.text, font: font)

        var remaining = self.text.count
        var visibleWords: [SyncedLyricWord] = []
        for word in words where remaining > 0 {
            let prefix = word.text.prefix(remaining)
            visibleWords.append(SyncedLyricWord(text: String(prefix), startMs: word.startMs, durationMs: word.durationMs))
            remaining -= prefix.count
        }
        self.words = visibleWords.map(\.text).joined() == self.text ? visibleWords : []
    }
}

private struct PreparedLine {
    struct WordSpan {
        let leadingX: CGFloat
        let trailingX: CGFloat
        let minX: CGFloat
        let maxX: CGFloat
        let word: SyncedLyricWord
    }

    let content: MenuText
    let font: NSFont
    let ctLine: CTLine
    let typographicWidth: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let wordSpans: [WordSpan]
    let lineMinX: CGFloat
    let lineMaxX: CGFloat

    init(_ content: MenuText, font: NSFont) {
        self.content = content
        self.font = font
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]
        let attributed = NSAttributedString(string: content.text, attributes: attributes)
        let ctLine = CTLineCreateWithAttributedString(attributed)
        self.ctLine = ctLine

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        self.typographicWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        self.ascent = ascent
        self.descent = descent

        var spans: [WordSpan] = []
        spans.reserveCapacity(content.words.count)
        var utf16Offset = 0
        for word in content.words {
            let nextOffset = utf16Offset + word.text.utf16.count
            let x0 = CTLineGetOffsetForStringIndex(ctLine, utf16Offset, nil)
            let x1 = CTLineGetOffsetForStringIndex(ctLine, nextOffset, nil)
            spans.append(WordSpan(
                leadingX: x0, trailingX: x1,
                minX: min(x0, x1), maxX: max(x0, x1),
                word: word
            ))
            utf16Offset = nextOffset
        }
        self.wordSpans = spans
        self.lineMinX = spans.map(\.minX).min() ?? 0
        self.lineMaxX = spans.map(\.maxX).max() ?? 0
    }
}

@MainActor
final class StatusBarLyricView: NSView {
    private static let dimOpacity: CGFloat = 0.35
    private static let transitionDuration: TimeInterval = 0.32
    private static let marqueeFadeWidth: CGFloat = 12
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private struct LineID: Equatable {
        let songID: String
        let index: Int
    }

    private struct OutgoingLine {
        let line: PreparedLine
        let positionMs: Int?
        let age: Double
        let cycle: MarqueeCycle?
    }

    private struct RenderSnapshot: Equatable {
        enum Content: Equatable {
            case waveform
            case blank(outgoingText: String?, transitionQ: Int?)
            case song(text: String, marqueeQ: Int, fadeQ: Int)
            case lyric(lineID: LineID, text: String, wordBuckets: [Int16], marqueeQ: Int, fadeQ: Int,
                       outgoingText: String?, transitionQ: Int?)
        }

        let content: Content
        let statusWidth: CGFloat
        let contentWidth: CGFloat
        let alignment: AlignmentChoice
        let posX: Int
        let posY: Int
        let textColor: String
        let fillColor: String
        let fontFamily: String
        let fontWeight: WeightChoice
        let fontSize: Double
    }

    private let model: PlaybackModel
    private let preview: Bool
    private let onWidthChange: (CGFloat) -> Void
    private let previewStart = Date()

    private var subscriptions = Set<AnyCancellable>()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?

    private var isDisplayAsleep = false
    private var isScreenLocked = false
    private var isPreviewVisible = false
    private var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    private var previewLayoutKey: Preferences.LayoutKey?
    private var previewLayout: LyricLayout?
    private var lastReportedWidth: CGFloat = -1

    private var currentPrepared: PreparedLine?
    private var previousLineID: LineID?
    private var previousLineContent: MenuText?
    private var previousLineFont: NSFont?
    private var previousLinePositionMs: Int?
    private var previousLineAge: Double = 0
    private var previousLineCycle: MarqueeCycle?

    private var transitionStart: Date?
    private var outgoing: OutgoingLine?
    private var latestState: EvaluatedState?
    private var lastDrawnSnapshot: RenderSnapshot?
    private var refreshScheduled = false
    private(set) var drawCount = 0

    init(model: PlaybackModel, preview: Bool = false, onWidthChange: @escaping (CGFloat) -> Void = { _ in }) {
        self.model = model
        self.preview = preview
        self.onWidthChange = onWidthChange
        super.init(frame: .zero)

        let coalesce = { [weak self] (_: Any) in
            guard let self, !self.refreshScheduled else { return }
            self.refreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshScheduled = false
                self.refreshFromModel()
            }
        }
        model.$preferences.sink(receiveValue: coalesce).store(in: &subscriptions)
        model.$playback.sink(receiveValue: coalesce).store(in: &subscriptions)
        model.$layout.sink(receiveValue: coalesce).store(in: &subscriptions)
        model.$trackChangedAt.sink(receiveValue: coalesce).store(in: &subscriptions)

        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.refreshFromModel()
            }
        })

        if !preview {
            workspaceObservers.append(wsCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isDisplayAsleep = true
                    self?.refreshFromModel()
                }
            })
            workspaceObservers.append(wsCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isDisplayAsleep = false
                    self?.refreshFromModel()
                }
            })

            let distCenter = DistributedNotificationCenter.default()
            distributedObservers.append(distCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isScreenLocked = true
                    self?.refreshFromModel()
                }
            })
            distributedObservers.append(distCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isScreenLocked = false
                    self?.refreshFromModel()
                }
            })
        }

        refreshFromModel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        timer?.cancel()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { wsCenter.removeObserver(observer) }
        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers { distCenter.removeObserver(observer) }
        let defaultCenter = NotificationCenter.default
        for observer in windowObservers { defaultCenter.removeObserver(observer) }
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        preview ? super.hitTest(point) : nil
    }

    override func isAccessibilityElement() -> Bool { false }

    override var intrinsicContentSize: NSSize {
        let width = lastReportedWidth > 0 ? lastReportedWidth : 28
        return NSSize(width: width, height: NSStatusBar.system.thickness)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard preview else { return }

        let center = NotificationCenter.default
        for observer in windowObservers { center.removeObserver(observer) }
        windowObservers.removeAll()

        if let window {
            isPreviewVisible = window.isVisible && window.occlusionState.contains(.visible)
            windowObservers.append(center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isPreviewVisible = window?.isVisible == true
                        && window?.occlusionState.contains(.visible) == true
                    self.refreshFromModel()
                }
            })
            windowObservers.append(center.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isPreviewVisible = false
                    self?.cancelTimer()
                }
            })
        } else {
            isPreviewVisible = false
        }
        refreshFromModel()
    }

    func refreshFromModel() {
        if !preview, isPaused {
            cancelTimer()
            return
        }
        let state = evaluate(at: Date())
        latestState = state
        if state.statusWidth != lastReportedWidth {
            lastReportedWidth = state.statusWidth
            invalidateIntrinsicContentSize()
            onWidthChange(state.statusWidth)
        }
        if !isPaused, state.snapshot != lastDrawnSnapshot {
            needsDisplay = true
        }
        if isPaused {
            cancelTimer()
        } else {
            reschedule(delay: state.nextDelay)
        }
    }

    private var isPaused: Bool {
        if preview { return !isPreviewVisible }
        return isDisplayAsleep || isScreenLocked
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }

    private func reschedule(delay: TimeInterval?) {
        guard let delay else {
            cancelTimer()
            return
        }
        let clamped = max(LyricRefreshSchedule.frameInterval, delay)
        let leewayMs = clamped <= LyricRefreshSchedule.frameInterval + 0.001
            ? 4
            : min(20, max(4, Int(clamped * 50)))

        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: .main)
            source.setEventHandler { [weak self] in
                self?.refreshFromModel()
            }
            timer = source
            source.schedule(deadline: .now() + clamped, repeating: .never, leeway: .milliseconds(leewayMs))
            source.resume()
        } else {
            timer?.schedule(deadline: .now() + clamped, repeating: .never, leeway: .milliseconds(leewayMs))
        }
    }

    private struct EvaluatedState {
        let preferences: Preferences
        let showsTrack: Bool
        let isSongText: Bool
        let contentWidth: CGFloat
        let statusWidth: CGFloat
        let position: MenuPosition
        let prepared: PreparedLine?
        let positionMs: Int?
        let cycle: MarqueeCycle?
        let offset: CGFloat
        let fade: CGFloat
        let outgoing: OutgoingLine?
        let transitionProgress: CGFloat?
        let snapshot: RenderSnapshot
        let nextDelay: TimeInterval?
    }

    private func evaluate(at now: Date) -> EvaluatedState {
        let p = model.preferences
        let font = p.menuFont
        let track = model.playback.track
        let layout: LyricLayout
        if preview {
            if previewLayoutKey != p.layoutKey || previewLayout == nil {
                previewLayout = Self.makePreviewLayout(p)
                previewLayoutKey = p.layoutKey
            }
            layout = previewLayout!
        } else {
            layout = model.layout
        }

        let showsTrack = preview || track != nil
        let songText: MenuText? = track.flatMap { track in
            layout.lines.isEmpty
                ? MenuText([track.title, track.artist].filter { !$0.isEmpty }.joined(separator: " — "), font: font)
                : nil
        }
        let desired = songText?.width ?? layout.contentWidth
        let contentWidth = p.menuFixedWidth ? p.menuWidth : min(p.menuWidth, desired)
        let position = showsTrack ? p.menuPosition ?? MenuPosition() : MenuPosition()
        let padding = 2 * MenuPosition.horizontalLimit + 6
        let statusWidth = showsTrack ? max(24, ceil(contentWidth) + CGFloat(padding)) : 28

        if !showsTrack {
            resetLineTracking()
            let snapshot = makeSnapshot(content: .waveform, statusWidth: statusWidth,
                                        contentWidth: contentWidth, position: position, preferences: p)
            return EvaluatedState(preferences: p, showsTrack: false, isSongText: false,
                                  contentWidth: contentWidth, statusWidth: statusWidth, position: position,
                                  prepared: nil, positionMs: nil, cycle: nil, offset: 0, fade: 0,
                                  outgoing: nil, transitionProgress: nil, snapshot: snapshot, nextDelay: nil)
        }

        if let songText {
            resetLineTracking()
            let prepared = cachedPreparedLine(songText, font: font)
            let cycle = reduceMotion ? nil : MarqueeMath.cycle(contentWidth: songText.width, containerWidth: contentWidth)
            let age = now.timeIntervalSince(model.trackChangedAt)
            let offset = marqueeOffset(cycle: cycle, age: age)
            let fade = cycle == nil ? 0 : MarqueeMath.trailingFadeWidth(
                configured: Self.marqueeFadeWidth, contentWidth: songText.width,
                containerWidth: contentWidth, offset: offset
            )
            let isPlaying = preview || track?.playing == true
            let nextDelay = LyricRefreshSchedule.marqueeNextDelay(cycle: cycle, age: age, isPlaying: isPlaying)
            let snapshot = makeSnapshot(
                content: .song(text: songText.text, marqueeQ: Int((offset * 4).rounded()),
                               fadeQ: Int((fade * 4).rounded())),
                statusWidth: statusWidth, contentWidth: contentWidth, position: position, preferences: p
            )
            return EvaluatedState(preferences: p, showsTrack: true, isSongText: true,
                                  contentWidth: contentWidth, statusWidth: statusWidth, position: position,
                                  prepared: prepared, positionMs: 0, cycle: cycle, offset: offset, fade: fade,
                                  outgoing: nil, transitionProgress: nil, snapshot: snapshot, nextDelay: nextDelay)
        }

        let songID = preview ? "" : model.playback.id
        let lyricOffset = preview ? 0 : model.effectiveLyricOffset
        let clock = model.lyricClock
        let posMs: Int
        let rate: Double
        if preview {
            posMs = Int(max(0, now.timeIntervalSince(previewStart)) * 1000) % 10_000
            rate = 1.0
        } else {
            posMs = (clock?.position(at: now) ?? 0) + lyricOffset
            let baseRate = (track?.playing == true && (track?.timestamp ?? 0) > 0) ? max(0, track?.playbackRate ?? 0) : 0
            if baseRate > 0, let clock {
                let futurePos = clock.position(at: now.addingTimeInterval(0.5)) + lyricOffset
                rate = max(baseRate, Double(futurePos - posMs) / 500.0)
            } else {
                rate = baseRate
            }
        }

        let activeIndex = layout.activeIndex(at: posMs)
        let lineID = activeIndex.map { LineID(songID: songID, index: $0) }

        if lineID != previousLineID {
            if !reduceMotion, let previousLineID, lineID != nil || previousLineID.songID == songID {
                transitionStart = now
                if p.menuAlignment == .center, let prevContent = previousLineContent, let prevFont = previousLineFont {
                    let prevPrepared = cachedPreparedLine(prevContent, font: prevFont)
                    outgoing = OutgoingLine(
                        line: prevPrepared,
                        positionMs: previousLinePositionMs,
                        age: previousLineAge,
                        cycle: previousLineCycle
                    )
                } else {
                    outgoing = nil
                }
            } else {
                transitionStart = nil
                outgoing = nil
            }
            previousLineID = lineID
        }

        var transitionProgress: CGFloat?
        if let start = transitionStart, !reduceMotion {
            let elapsed = now.timeIntervalSince(start)
            if elapsed < Self.transitionDuration {
                let t = max(0, min(1, elapsed / Self.transitionDuration))
                transitionProgress = CGFloat(1 - pow(1 - t, 3))
            } else {
                transitionStart = nil
                outgoing = nil
            }
        } else {
            transitionStart = nil
            outgoing = nil
        }

        let isTransitioning = transitionProgress != nil

        guard let lineID else {
            previousLineContent = nil
            previousLineFont = nil
            previousLinePositionMs = nil
            previousLineAge = 0
            previousLineCycle = nil

            let nextStartMs: Int?
            if preview {
                nextStartMs = 10_000
            } else {
                nextStartMs = layout.lines.first { $0.startMs > posMs }?.startMs
            }
            let nextDelay = LyricRefreshSchedule.nextDelay(
                positionMs: posMs, playbackRate: rate, activeLineStartMs: nil, activeLineEndMs: nil,
                nextLineStartMs: nextStartMs, words: [], karaokeEnabled: p.menuKaraoke,
                marqueeCycle: nil, marqueeAge: 0, isTransitioning: isTransitioning
            )
            let snapshot = makeSnapshot(
                content: .blank(
                    outgoingText: outgoing?.line.content.text,
                    transitionQ: transitionProgress.map { Int(($0 * 256).rounded()) }
                ),
                statusWidth: statusWidth, contentWidth: contentWidth, position: position, preferences: p
            )
            return EvaluatedState(preferences: p, showsTrack: true, isSongText: false,
                                  contentWidth: contentWidth, statusWidth: statusWidth, position: position,
                                  prepared: nil, positionMs: nil, cycle: nil, offset: 0, fade: 0,
                                  outgoing: outgoing, transitionProgress: transitionProgress,
                                  snapshot: snapshot, nextDelay: nextDelay)
        }

        let line = layout.lines[lineID.index]
        let prepared = cachedPreparedLine(line.text, font: font)
        let cycle = reduceMotion ? nil : MarqueeMath.cycle(contentWidth: line.text.width, containerWidth: contentWidth)
        let age = cycle != nil ? Double(posMs - line.startMs) / 1000.0 : 0
        let offset = marqueeOffset(cycle: cycle, age: age)
        let fade = cycle == nil ? 0 : MarqueeMath.trailingFadeWidth(
            configured: Self.marqueeFadeWidth, contentWidth: line.text.width,
            containerWidth: contentWidth, offset: offset
        )
        let positionForKaraoke = p.menuKaraoke ? posMs : nil

        previousLineContent = line.text
        previousLineFont = font
        previousLinePositionMs = positionForKaraoke
        previousLineAge = age
        previousLineCycle = cycle

        let nextLineStartMs: Int?
        if lineID.index + 1 < layout.lines.count {
            nextLineStartMs = layout.lines[lineID.index + 1].startMs
        } else {
            nextLineStartMs = nil
        }

        let nextDelay = LyricRefreshSchedule.nextDelay(
            positionMs: posMs, playbackRate: rate,
            activeLineStartMs: line.startMs, activeLineEndMs: line.endMs,
            nextLineStartMs: nextLineStartMs, words: line.text.words,
            karaokeEnabled: p.menuKaraoke, marqueeCycle: cycle, marqueeAge: age,
            isTransitioning: isTransitioning
        )

        let buckets: [Int16]
        if let positionForKaraoke, !line.text.words.isEmpty {
            let edge = KaraokeFill.wordEdgeSoftenBand
            buckets = line.text.words.map { word in
                let f = KaraokeFill.fillFraction(for: word, atMs: positionForKaraoke)
                if f + edge <= 0 { return -1 }
                if f - edge >= 1 { return 256 }
                return Int16((f * 256).rounded())
            }
        } else {
            buckets = []
        }

        let snapshot = makeSnapshot(
            content: .lyric(
                lineID: lineID,
                text: line.text.text,
                wordBuckets: buckets,
                marqueeQ: Int((offset * 4).rounded()),
                fadeQ: Int((fade * 4).rounded()),
                outgoingText: outgoing?.line.content.text,
                transitionQ: transitionProgress.map { Int(($0 * 256).rounded()) }
            ),
            statusWidth: statusWidth, contentWidth: contentWidth, position: position, preferences: p
        )

        return EvaluatedState(preferences: p, showsTrack: true, isSongText: false,
                              contentWidth: contentWidth, statusWidth: statusWidth, position: position,
                              prepared: prepared, positionMs: positionForKaraoke, cycle: cycle,
                              offset: offset, fade: fade, outgoing: outgoing,
                              transitionProgress: transitionProgress, snapshot: snapshot, nextDelay: nextDelay)
    }

    private func resetLineTracking() {
        previousLineID = nil
        previousLineContent = nil
        previousLineFont = nil
        previousLinePositionMs = nil
        previousLineAge = 0
        previousLineCycle = nil
        transitionStart = nil
        outgoing = nil
    }

    private func cachedPreparedLine(_ content: MenuText, font: NSFont) -> PreparedLine {
        if let currentPrepared, currentPrepared.content == content, currentPrepared.font == font {
            return currentPrepared
        }
        let prepared = PreparedLine(content, font: font)
        currentPrepared = prepared
        return prepared
    }

    private func marqueeOffset(cycle: MarqueeCycle?, age: Double) -> CGFloat {
        guard let cycle else { return 0 }
        let elapsed = (max(0, age) + cycle.firstCycleTimeOffset).truncatingRemainder(dividingBy: cycle.period)
        return min(cycle.distance, max(0, elapsed - cycle.startHold) * MarqueeMath.pointsPerSecond)
    }

    private func makeSnapshot(content: RenderSnapshot.Content, statusWidth: CGFloat,
                              contentWidth: CGFloat, position: MenuPosition,
                              preferences p: Preferences) -> RenderSnapshot {
        RenderSnapshot(
            content: content,
            statusWidth: statusWidth,
            contentWidth: contentWidth,
            alignment: p.menuAlignment,
            posX: position.x,
            posY: position.y,
            textColor: p.menuTextColor,
            fillColor: p.menuFillColor,
            fontFamily: p.menuFontFamily,
            fontWeight: p.menuFontWeight,
            fontSize: p.menuFontSize
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCount += 1
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let state: EvaluatedState
        if let cached = latestState {
            state = cached
        } else {
            let evaluated = evaluate(at: Date())
            latestState = evaluated
            state = evaluated
        }
        lastDrawnSnapshot = state.snapshot

        let p = state.preferences
        let boundsRect = bounds

        if !state.showsTrack {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.labelColor]))
            if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let size = image.size
                let origin = NSPoint(
                    x: (boundsRect.width - size.width) / 2 + CGFloat(state.position.x),
                    y: (boundsRect.height - size.height) / 2 - CGFloat(state.position.y)
                )
                image.draw(in: NSRect(origin: origin, size: size))
            }
            return
        }

        let unsungExplicit = nsColor(hex: p.menuTextColor)
        let fillRaw = state.isSongText
            ? NSColor.labelColor
            : (nsColor(hex: p.menuFillColor) ?? unsungExplicit ?? NSColor.labelColor)
        let fillNS = fillRaw.usingColorSpace(.sRGB) ?? NSColor.white
        let unsungNS: NSColor
        if let unsungExplicit {
            unsungNS = unsungExplicit.usingColorSpace(.sRGB) ?? fillNS.withAlphaComponent(Self.dimOpacity)
        } else {
            let dim = fillNS.withAlphaComponent(fillNS.alphaComponent * Self.dimOpacity)
            unsungNS = dim.usingColorSpace(.sRGB) ?? dim
        }

        let clipX = (boundsRect.width - state.contentWidth) / 2 + CGFloat(state.position.x)
        let clipRect = CGRect(x: clipX, y: 0, width: state.contentWidth, height: boundsRect.height)
            .intersection(boundsRect)
        guard !clipRect.isEmpty else { return }

        if let out = state.outgoing, let progress = state.transitionProgress, p.menuAlignment == .center {
            let outOffset = marqueeOffset(cycle: out.cycle, age: out.age)
            let outFade = out.cycle == nil ? 0 : MarqueeMath.trailingFadeWidth(
                configured: Self.marqueeFadeWidth, contentWidth: out.line.content.width,
                containerWidth: state.contentWidth, offset: outOffset
            )
            drawPreparedLine(
                out.line, in: ctx, clipRect: clipRect, contentWidth: state.contentWidth,
                alignment: p.menuAlignment, posY: state.position.y,
                dx: 0, dy: boundsRect.height * progress, alpha: 1 - progress,
                hasCycle: out.cycle != nil, marqueeOffset: outOffset, fade: outFade,
                positionMs: out.positionMs, fillColor: fillNS, unsungColor: unsungNS
            )
        }

        if let prepared = state.prepared {
            let dx: CGFloat
            let dy: CGFloat
            let alpha: CGFloat
            if let progress = state.transitionProgress {
                dx = p.menuAlignment == .center ? 0 : 14 * (1 - progress)
                dy = p.menuAlignment == .center ? -14 * (1 - progress) : 0
                alpha = progress
            } else {
                dx = 0
                dy = 0
                alpha = 1
            }
            drawPreparedLine(
                prepared, in: ctx, clipRect: clipRect, contentWidth: state.contentWidth,
                alignment: p.menuAlignment, posY: state.position.y,
                dx: dx, dy: dy, alpha: alpha,
                hasCycle: state.cycle != nil, marqueeOffset: state.offset, fade: state.fade,
                positionMs: state.positionMs, fillColor: fillNS, unsungColor: unsungNS
            )
        }
    }

    private func drawPreparedLine(
        _ line: PreparedLine,
        in ctx: CGContext,
        clipRect: CGRect,
        contentWidth: CGFloat,
        alignment: AlignmentChoice,
        posY: Int,
        dx: CGFloat,
        dy: CGFloat,
        alpha: CGFloat,
        hasCycle: Bool,
        marqueeOffset: CGFloat,
        fade: CGFloat,
        positionMs: Int?,
        fillColor: NSColor,
        unsungColor: NSColor
    ) {
        guard alpha > 0.001 else { return }

        let textX: CGFloat
        if hasCycle {
            textX = clipRect.minX - marqueeOffset + dx
        } else if alignment == .center {
            textX = clipRect.minX + (contentWidth - line.typographicWidth) / 2 + dx
        } else {
            textX = clipRect.minX + (contentWidth - line.typographicWidth) + dx
        }
        let baselineY = (clipRect.height - line.ascent + line.descent) / 2 - CGFloat(posY) + dy

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: clipRect)
        ctx.textMatrix = .identity

        let spans = line.wordSpans
        let edge = KaraokeFill.wordEdgeSoftenBand
        var uniformColor: NSColor?
        if let positionMs, !spans.isEmpty {
            var allSung = true
            var allUnsung = true
            for span in spans {
                let f = KaraokeFill.fillFraction(for: span.word, atMs: positionMs)
                if f - edge < 1 { allSung = false }
                if f + edge > 0 { allUnsung = false }
                if !allSung && !allUnsung { break }
            }
            if allSung { uniformColor = fillColor }
            else if allUnsung { uniformColor = unsungColor }
        } else {
            uniformColor = fillColor
        }

        if let uniformColor {
            if fade <= 0 {
                let effective = uniformColor.withAlphaComponent(uniformColor.alphaComponent * alpha)
                ctx.setFillColor(effective.cgColor)
                ctx.textPosition = CGPoint(x: textX, y: baselineY)
                CTLineDraw(line.ctLine, ctx)
                return
            }
            ctx.setAlpha(alpha)
            ctx.beginTransparencyLayer(in: clipRect, auxiliaryInfo: nil)
            ctx.setFillColor(uniformColor.cgColor)
            ctx.textPosition = CGPoint(x: textX, y: baselineY)
            CTLineDraw(line.ctLine, ctx)
            applyTrailingFade(in: ctx, clipRect: clipRect, fade: fade)
            ctx.endTransparencyLayer()
            return
        }

        // 混合逐字填色路径：先以纯黑绘制文字建立 alpha 遮罩，再用 sourceIn 按词区间着色。
        ctx.setAlpha(alpha)
        ctx.beginTransparencyLayer(in: clipRect, auxiliaryInfo: nil)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.textPosition = CGPoint(x: textX, y: baselineY)
        CTLineDraw(line.ctLine, ctx)

        ctx.setBlendMode(.sourceIn)
        let activePos = positionMs ?? 0
        for span in spans {
            let f = KaraokeFill.fillFraction(for: span.word, atMs: activePos)
            let left = f - edge
            let right = f + edge
            let startX = span.minX == line.lineMinX ? min(span.minX - 4, clipRect.minX - textX) : span.minX
            let endX = span.maxX == line.lineMaxX ? max(span.maxX + 4, clipRect.maxX - textX) : span.maxX
            let rect = CGRect(x: textX + startX, y: clipRect.minY, width: max(0, endX - startX), height: clipRect.height)

            if right <= 0 || left >= 1 {
                ctx.setFillColor((left >= 1 ? fillColor : unsungColor).cgColor)
                ctx.fill(rect)
            } else if span.maxX <= span.minX {
                ctx.setFillColor((f >= 0.5 ? fillColor : unsungColor).cgColor)
                ctx.fill(rect)
            } else {
                let stops = KaraokeFill.stops(left: left, right: right)
                var components: [CGFloat] = []
                var locations: [CGFloat] = []
                components.reserveCapacity(stops.count * 4)
                locations.reserveCapacity(stops.count)
                for stop in stops {
                    let t = CGFloat(stop.intensity)
                    components.append(unsungColor.redComponent + (fillColor.redComponent - unsungColor.redComponent) * t)
                    components.append(unsungColor.greenComponent + (fillColor.greenComponent - unsungColor.greenComponent) * t)
                    components.append(unsungColor.blueComponent + (fillColor.blueComponent - unsungColor.blueComponent) * t)
                    components.append(unsungColor.alphaComponent + (fillColor.alphaComponent - unsungColor.alphaComponent) * t)
                    locations.append(CGFloat(stop.location))
                }
                if let gradient = CGGradient(colorSpace: Self.srgbColorSpace, colorComponents: components,
                                             locations: locations, count: stops.count) {
                    ctx.saveGState()
                    ctx.clip(to: rect)
                    ctx.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: textX + span.leadingX, y: 0),
                        end: CGPoint(x: textX + span.trailingX, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                    ctx.restoreGState()
                }
            }
        }

        if fade > 0 {
            applyTrailingFade(in: ctx, clipRect: clipRect, fade: fade)
        }
        ctx.endTransparencyLayer()
    }

    private func applyTrailingFade(in ctx: CGContext, clipRect: CGRect, fade: CGFloat) {
        let components: [CGFloat] = [
            1, 1, 1, 1,
            1, 1, 1, 0
        ]
        let locations: [CGFloat] = [0, 1]
        guard let gradient = CGGradient(colorSpace: Self.srgbColorSpace, colorComponents: components,
                                     locations: locations, count: 2) else { return }
        ctx.saveGState()
        ctx.setBlendMode(.destinationIn)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: clipRect.maxX - fade, y: 0),
            end: CGPoint(x: clipRect.maxX, y: 0),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }

    private func nsColor(hex: String) -> NSColor? {
        guard let value = UInt32(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255,
                       green: CGFloat(value >> 8 & 255) / 255,
                       blue: CGFloat(value & 255) / 255,
                       alpha: 1)
    }

    private static func makePreviewLayout(_ preferences: Preferences) -> LyricLayout {
        let samples = [
            ("Along the shore the lights go by", 0, 2700),
            ("Stay", 2900, 3500),
            ("Where the evening meets the sea", 3600, 6500),
            ("We can watch the moon rise", 6800, 9700)
        ]
        let lines = samples.map { text, start, end in
            let tokens = text.split(separator: " ")
            let duration = (end - start) / tokens.count
            let words = tokens.enumerated().map { i, token in
                SyncedLyricWord(text: i + 1 == tokens.count ? String(token) : String(token) + " ",
                               startMs: start + i * duration, durationMs: duration)
            }
            return LyricLine(startMs: start, endMs: end, text: text, words: words)
        }
        return LyricLayout(lines, preferences: preferences)
    }
}

struct MenuBarPreview: NSViewRepresentable {
    @ObservedObject var model: PlaybackModel

    func makeNSView(context: Context) -> StatusBarLyricView {
        StatusBarLyricView(model: model, preview: true)
    }

    func updateNSView(_ nsView: StatusBarLyricView, context: Context) {
        nsView.refreshFromModel()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: StatusBarLyricView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}
