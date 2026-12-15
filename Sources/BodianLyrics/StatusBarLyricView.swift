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

private final class PreparedLine {
    struct WordSpan {
        let leadingX: CGFloat
        let trailingX: CGFloat
        let minX: CGFloat
        let maxX: CGFloat
        let word: SyncedLyricWord
    }

    static let maskPadding: CGFloat = 4

    let content: MenuText
    let font: NSFont
    let ctLine: CTLine
    let typographicWidth: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let wordSpans: [WordSpan]
    let lineMinX: CGFloat
    let lineMaxX: CGFloat

    private var cachedMask: CGImage?
    private var cachedMaskScale: CGFloat = 0
    private var cachedMaskLogicalSize: CGSize = .zero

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

    func glyphMask(for scale: CGFloat) -> (image: CGImage, logicalSize: CGSize)? {
        guard !content.text.isEmpty, typographicWidth > 0 else { return nil }
        if let cachedMask, cachedMaskScale == scale {
            return (cachedMask, cachedMaskLogicalSize)
        }

        let widthPt = max(1, ceil(typographicWidth) + 2 * Self.maskPadding)
        let heightPt = max(1, ceil(ascent + descent) + 2 * Self.maskPadding)
        let pixelWidth = max(1, Int((widthPt * scale).rounded(.up)))
        let pixelHeight = max(1, Int((heightPt * scale).rounded(.up)))

        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return nil }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.textMatrix = CGAffineTransform.identity
        ctx.textPosition = CGPoint(x: Self.maskPadding, y: Self.maskPadding + descent)
        CTLineDraw(ctLine, ctx)

        guard let image = ctx.makeImage() else { return nil }
        let logicalSize = CGSize(width: widthPt, height: heightPt)
        cachedMask = image
        cachedMaskScale = scale
        cachedMaskLogicalSize = logicalSize
        return (image, logicalSize)
    }
}

@MainActor
final class StatusBarLyricView: NSView {
    private static let dimOpacity: CGFloat = 0.35
    private static let transitionDuration: TimeInterval = 0.32
    private static let marqueeFadeWidth: CGFloat = 12
    private static let replicantSyncInterval: TimeInterval = 0.2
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

    private struct StructuralKey: Equatable {
        let showsTrack: Bool
        let isSongText: Bool
        let lineID: LineID?
        let text: String?
        let statusWidth: CGFloat
        let contentWidth: CGFloat
        let alignment: AlignmentChoice
        let karaoke: Bool
        let posX: Int
        let posY: Int
        let textColor: String
        let fillColor: String
        let fontFamily: String
        let fontWeight: WeightChoice
        let fontSize: Double
        let isTransitioning: Bool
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
    private let onAccessibilityChange: (String?) -> Void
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
    private var lastAccessibilityValue: String?
    private var hasReportedAccessibility = false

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
    private var refreshScheduled = false

    private var frameContext: CGContext?
    private var frameContextPixelWidth = 0
    private var frameContextPixelHeight = 0
    private var frameContextScale: CGFloat = 0

    private var cachedLightImage: CGImage?
    private var cachedDarkImage: CGImage?
    private var lastRenderedSnapshot: RenderSnapshot?
    private var lastRenderedSize: CGSize = .zero
    private var lastRenderedScale: CGFloat = 0
    private var lastRenderedKey: StructuralKey?
    private var lastReplicantSyncAt = Date.distantPast
    private(set) var drawCount = 0

    init(
        model: PlaybackModel,
        preview: Bool = false,
        onWidthChange: @escaping (CGFloat) -> Void = { _ in },
        onAccessibilityChange: @escaping (String?) -> Void = { _ in }
    ) {
        self.model = model
        self.preview = preview
        self.onWidthChange = onWidthChange
        self.onAccessibilityChange = onAccessibilityChange
        super.init(frame: .zero)

        // 纯 layer-hosted 位图更新，避免 AppKit 在多屏 replicant 同步期间反复触发 draw(_:) 软光栅重绘。
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resize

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

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width > 0, newSize.height > 0, let state = latestState else { return }
        let scale = currentRenderScale()
        if newSize != lastRenderedSize || scale != lastRenderedScale || state.snapshot != lastRenderedSnapshot {
            updateRenderedLayer(with: state, at: Date(), syncReplicantsNow: true)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard bounds.width > 0, bounds.height > 0, let state = latestState else { return }
        let scale = currentRenderScale()
        if scale != lastRenderedScale || bounds.size != lastRenderedSize {
            updateRenderedLayer(with: state, at: Date(), syncReplicantsNow: true)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard let state = latestState, bounds.width > 0, bounds.height > 0 else { return }
        let p = state.preferences
        let usesDynamicAppearance = !state.showsTrack || state.isSongText
            || (nsColor(hex: p.menuFillColor) == nil && nsColor(hex: p.menuTextColor) == nil)
        guard usesDynamicAppearance else { return }
        let scale = currentRenderScale()
        if let image = imageForCurrentAppearance(state: state, size: bounds.size, scale: scale) {
            assignLayerContents(image, scale: scale)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if preview {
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
        } else if window != nil, let state = latestState, bounds.width > 0, bounds.height > 0 {
            updateRenderedLayer(with: state, at: Date(), syncReplicantsNow: true)
        }
    }

    func refreshFromModel() {
        if !preview, isPaused {
            cancelTimer()
            return
        }
        let now = Date()
        let scale = currentRenderScale()
        let state = evaluate(at: now, scale: scale)
        latestState = state
        if state.statusWidth != lastReportedWidth {
            lastReportedWidth = state.statusWidth
            invalidateIntrinsicContentSize()
            onWidthChange(state.statusWidth)
        }
        if !preview, !hasReportedAccessibility || state.accessibilityText != lastAccessibilityValue {
            hasReportedAccessibility = true
            lastAccessibilityValue = state.accessibilityText
            onAccessibilityChange(state.accessibilityText)
        }
        if !isPaused, bounds.width > 0, bounds.height > 0,
           state.snapshot != lastRenderedSnapshot || bounds.size != lastRenderedSize || scale != lastRenderedScale {
            updateRenderedLayer(with: state, at: now, syncReplicantsNow: false)
        }
        if isPaused {
            cancelTimer()
        } else {
            reschedule(delay: state.nextDelay)
        }
    }

    private func currentRenderScale() -> CGFloat {
        if preview {
            return max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        }
        let screenMax = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        return max(1, max(window?.backingScaleFactor ?? 1, screenMax))
    }

    private func updateRenderedLayer(with state: EvaluatedState, at now: Date, syncReplicantsNow: Bool) {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = currentRenderScale()

        if state.snapshot != lastRenderedSnapshot || size != lastRenderedSize || scale != lastRenderedScale {
            cachedLightImage = nil
            cachedDarkImage = nil
            lastRenderedSnapshot = state.snapshot
            lastRenderedSize = size
            lastRenderedScale = scale
        }

        if let image = imageForCurrentAppearance(state: state, size: size, scale: scale) {
            assignLayerContents(image, scale: scale)
        }

        if !preview {
            let structuralChanged = state.structuralKey != lastRenderedKey
                || syncReplicantsNow
                || lastReplicantSyncAt == .distantPast
            if structuralChanged || now.timeIntervalSince(lastReplicantSyncAt) >= Self.replicantSyncInterval {
                lastRenderedKey = state.structuralKey
                lastReplicantSyncAt = now
                // 通知 AppKit 刷新副屏 replicant，在主帧间按 5 Hz 节流或结构变化时立即同步。
                needsDisplay = true
            }
        }
    }

    private func assignLayerContents(_ image: CGImage, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        layer?.contentsGravity = .resize
        layer?.contents = image
        CATransaction.commit()
    }

    private func imageForCurrentAppearance(state: EvaluatedState, size: CGSize, scale: CGFloat) -> CGImage? {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark, let cachedDarkImage { return cachedDarkImage }
        if !isDark, let cachedLightImage { return cachedLightImage }

        guard let image = renderImage(for: state, appearance: effectiveAppearance, size: size, scale: scale) else {
            return nil
        }
        if isDark {
            cachedDarkImage = image
        } else {
            cachedLightImage = image
        }
        return image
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
        let accessibilityText: String?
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
        let structuralKey: StructuralKey
        let snapshot: RenderSnapshot
        let nextDelay: TimeInterval?
    }

    private func evaluate(at now: Date, scale: CGFloat) -> EvaluatedState {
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
        let effectiveKaraoke = hasDistinctKaraokeColors(p)

        if !showsTrack {
            resetLineTracking()
            let structural = makeStructuralKey(
                showsTrack: false, isSongText: false, lineID: nil, text: nil,
                statusWidth: statusWidth, contentWidth: contentWidth, karaoke: effectiveKaraoke,
                position: position, preferences: p, isTransitioning: false
            )
            let snapshot = makeSnapshot(content: .waveform, statusWidth: statusWidth,
                                        contentWidth: contentWidth, position: position, preferences: p)
            return EvaluatedState(preferences: p, showsTrack: false, isSongText: false,
                                  accessibilityText: nil, contentWidth: contentWidth,
                                  statusWidth: statusWidth, position: position, prepared: nil,
                                  positionMs: nil, cycle: nil, offset: 0, fade: 0, outgoing: nil,
                                  transitionProgress: nil, structuralKey: structural,
                                  snapshot: snapshot, nextDelay: nil)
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
            let accessibility = songText.text.isEmpty ? nil : songText.text
            let structural = makeStructuralKey(
                showsTrack: true, isSongText: true, lineID: nil, text: songText.text,
                statusWidth: statusWidth, contentWidth: contentWidth, karaoke: effectiveKaraoke,
                position: position, preferences: p, isTransitioning: false
            )
            let snapshot = makeSnapshot(
                content: .song(text: songText.text, marqueeQ: Int((offset * 4).rounded()),
                               fadeQ: Int((fade * 4).rounded())),
                statusWidth: statusWidth, contentWidth: contentWidth, position: position, preferences: p
            )
            return EvaluatedState(preferences: p, showsTrack: true, isSongText: true,
                                  accessibilityText: accessibility, contentWidth: contentWidth,
                                  statusWidth: statusWidth, position: position, prepared: prepared,
                                  positionMs: 0, cycle: cycle, offset: offset, fade: fade,
                                  outgoing: nil, transitionProgress: nil, structuralKey: structural,
                                  snapshot: snapshot, nextDelay: nextDelay)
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
            let rawClockPos = clock?.position(at: now) ?? 0
            posMs = rawClockPos + lyricOffset
            let baseRate = (track?.playing == true && (track?.timestamp ?? 0) > 0) ? max(0, track?.playbackRate ?? 0) : 0
            if baseRate > 0, let clock {
                let futureRawPos = clock.position(at: now.addingTimeInterval(0.5))
                if let duration = track?.duration, duration > 0,
                   rawClockPos >= Int(duration * 1000), futureRawPos == rawClockPos {
                    rate = 0
                } else {
                    rate = max(baseRate, Double(futureRawPos - rawClockPos) / 500.0)
                }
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
                nextLineStartMs: nextStartMs, words: [], karaokeEnabled: effectiveKaraoke,
                marqueeCycle: nil, marqueeAge: 0, isTransitioning: isTransitioning
            )
            let structural = makeStructuralKey(
                showsTrack: true, isSongText: false, lineID: nil, text: nil,
                statusWidth: statusWidth, contentWidth: contentWidth, karaoke: effectiveKaraoke,
                position: position, preferences: p, isTransitioning: isTransitioning
            )
            let snapshot = makeSnapshot(
                content: .blank(
                    outgoingText: outgoing?.line.content.text,
                    transitionQ: transitionProgress.map { Int(($0 * 256).rounded()) }
                ),
                statusWidth: statusWidth, contentWidth: contentWidth, position: position, preferences: p
            )
            return EvaluatedState(preferences: p, showsTrack: true, isSongText: false,
                                  accessibilityText: nil, contentWidth: contentWidth,
                                  statusWidth: statusWidth, position: position, prepared: nil,
                                  positionMs: nil, cycle: nil, offset: 0, fade: 0, outgoing: outgoing,
                                  transitionProgress: transitionProgress, structuralKey: structural,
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
        let positionForKaraoke = effectiveKaraoke ? posMs : nil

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
            karaokeEnabled: effectiveKaraoke, marqueeCycle: cycle, marqueeAge: age,
            isTransitioning: isTransitioning
        )

        let buckets: [Int16]
        if let positionForKaraoke, !prepared.wordSpans.isEmpty {
            let edge = KaraokeFill.wordEdgeSoftenBand
            buckets = prepared.wordSpans.map { span in
                let f = KaraokeFill.fillFraction(for: span.word, atMs: positionForKaraoke)
                let steps = max(1, min(64, Int(((span.maxX - span.minX) * scale).rounded(.up) + 1) / 2))
                if f + edge <= 0 { return -1 }
                if f - edge >= 1 { return Int16(steps + 1) }
                return Int16((f * Double(steps)).rounded())
            }
        } else {
            buckets = []
        }

        let accessibility = line.text.text.isEmpty ? nil : line.text.text
        let structural = makeStructuralKey(
            showsTrack: true, isSongText: false, lineID: lineID, text: line.text.text,
            statusWidth: statusWidth, contentWidth: contentWidth, karaoke: effectiveKaraoke,
            position: position, preferences: p, isTransitioning: isTransitioning
        )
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
                              accessibilityText: accessibility, contentWidth: contentWidth,
                              statusWidth: statusWidth, position: position, prepared: prepared,
                              positionMs: positionForKaraoke, cycle: cycle, offset: offset,
                              fade: fade, outgoing: outgoing, transitionProgress: transitionProgress,
                              structuralKey: structural, snapshot: snapshot, nextDelay: nextDelay)
    }

    private func hasDistinctKaraokeColors(_ p: Preferences) -> Bool {
        guard p.menuKaraoke else { return false }
        let fill = nsColor(hex: p.menuFillColor)
        let unsung = nsColor(hex: p.menuTextColor)
        if fill == nil, unsung != nil { return false }
        if let fillRGB = fill?.usingColorSpace(.sRGB), let unsungRGB = unsung?.usingColorSpace(.sRGB) {
            return fillRGB != unsungRGB
        }
        return true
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

    private func makeStructuralKey(
        showsTrack: Bool,
        isSongText: Bool,
        lineID: LineID?,
        text: String?,
        statusWidth: CGFloat,
        contentWidth: CGFloat,
        karaoke: Bool,
        position: MenuPosition,
        preferences p: Preferences,
        isTransitioning: Bool
    ) -> StructuralKey {
        StructuralKey(
            showsTrack: showsTrack,
            isSongText: isSongText,
            lineID: lineID,
            text: text,
            statusWidth: statusWidth,
            contentWidth: contentWidth,
            alignment: p.menuAlignment,
            karaoke: karaoke,
            posX: position.x,
            posY: position.y,
            textColor: p.menuTextColor,
            fillColor: p.menuFillColor,
            fontFamily: p.menuFontFamily,
            fontWeight: p.menuFontWeight,
            fontSize: p.menuFontSize,
            isTransitioning: isTransitioning
        )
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

    private func ensureFrameContext(size: CGSize, scale: CGFloat) -> CGContext? {
        let pixelWidth = max(1, Int((size.width * scale).rounded(.up)))
        let pixelHeight = max(1, Int((size.height * scale).rounded(.up)))
        if let frameContext,
           frameContextPixelWidth == pixelWidth,
           frameContextPixelHeight == pixelHeight,
           frameContextScale == scale {
            frameContext.clear(CGRect(origin: .zero, size: size))
            return frameContext
        }
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.srgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        frameContext = ctx
        frameContextPixelWidth = pixelWidth
        frameContextPixelHeight = pixelHeight
        frameContextScale = scale
        return ctx
    }

    private func renderImage(for state: EvaluatedState, appearance: NSAppearance,
                             size: CGSize, scale: CGFloat) -> CGImage? {
        guard let ctx = ensureFrameContext(size: size, scale: scale) else { return nil }
        drawCount += 1

        var result: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            let boundsRect = CGRect(origin: .zero, size: size)

            if !state.showsTrack {
                let prevNSContext = NSGraphicsContext.current
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                defer { NSGraphicsContext.current = prevNSContext }

                let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.labelColor]))
                if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
                    .withSymbolConfiguration(config) {
                    let imgSize = image.size
                    let origin = NSPoint(
                        x: (boundsRect.width - imgSize.width) / 2 + CGFloat(state.position.x),
                        y: (boundsRect.height - imgSize.height) / 2 - CGFloat(state.position.y)
                    )
                    image.draw(in: NSRect(origin: origin, size: imgSize))
                }
                result = ctx.makeImage()
                return
            }

            let p = state.preferences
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
            guard !clipRect.isEmpty else {
                result = ctx.makeImage()
                return
            }

            let hasOutgoing = state.outgoing != nil && state.transitionProgress != nil && p.menuAlignment == .center
            if let out = state.outgoing, let progress = state.transitionProgress, p.menuAlignment == .center {
                let outOffset = marqueeOffset(cycle: out.cycle, age: out.age)
                let outFade = out.cycle == nil ? 0 : MarqueeMath.trailingFadeWidth(
                    configured: Self.marqueeFadeWidth, contentWidth: out.line.content.width,
                    containerWidth: state.contentWidth, offset: outOffset
                )
                drawPreparedLine(
                    out.line, in: ctx, scale: scale, clipRect: clipRect, contentWidth: state.contentWidth,
                    alignment: p.menuAlignment, posY: state.position.y,
                    dx: 0, dy: boundsRect.height * progress, alpha: 1 - progress,
                    hasCycle: out.cycle != nil, marqueeOffset: outOffset, fade: outFade,
                    positionMs: out.positionMs, fillColor: fillNS, unsungColor: unsungNS,
                    needsIsolationLayer: false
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
                    prepared, in: ctx, scale: scale, clipRect: clipRect, contentWidth: state.contentWidth,
                    alignment: p.menuAlignment, posY: state.position.y,
                    dx: dx, dy: dy, alpha: alpha,
                    hasCycle: state.cycle != nil, marqueeOffset: state.offset, fade: state.fade,
                    positionMs: state.positionMs, fillColor: fillNS, unsungColor: unsungNS,
                    needsIsolationLayer: hasOutgoing
                )
            }

            result = ctx.makeImage()
        }
        return result
    }

    private func drawPreparedLine(
        _ line: PreparedLine,
        in ctx: CGContext,
        scale: CGFloat,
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
        unsungColor: NSColor,
        needsIsolationLayer: Bool
    ) {
        guard alpha > 0.001, let mask = line.glyphMask(for: scale) else { return }

        let textX: CGFloat
        if hasCycle {
            textX = clipRect.minX - marqueeOffset + dx
        } else if alignment == .center {
            textX = clipRect.minX + (contentWidth - line.typographicWidth) / 2 + dx
        } else {
            textX = clipRect.minX + (contentWidth - line.typographicWidth) + dx
        }
        let baselineY = (clipRect.height - line.ascent + line.descent) / 2 - CGFloat(posY) + dy
        let pad = PreparedLine.maskPadding
        let maskDestRect = CGRect(
            x: textX - pad,
            y: baselineY - line.descent - pad,
            width: mask.logicalSize.width,
            height: mask.logicalSize.height
        )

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

        let needsLayer = needsIsolationLayer && (fade > 0 || alpha < 1)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: clipRect)

        let effectiveFill = needsLayer ? fillColor : fillColor.withAlphaComponent(fillColor.alphaComponent * alpha)
        let effectiveUnsung = needsLayer ? unsungColor : unsungColor.withAlphaComponent(unsungColor.alphaComponent * alpha)

        if needsLayer {
            ctx.setAlpha(alpha)
            ctx.beginTransparencyLayer(in: clipRect, auxiliaryInfo: nil)
        }

        if let uniformColor {
            let solid = needsLayer ? uniformColor : uniformColor.withAlphaComponent(uniformColor.alphaComponent * alpha)
            ctx.saveGState()
            ctx.clip(to: maskDestRect, mask: mask.image)
            ctx.setFillColor(solid.cgColor)
            ctx.fill(clipRect)
            ctx.restoreGState()
        } else {
            ctx.saveGState()
            ctx.clip(to: maskDestRect, mask: mask.image)

            let fillCG = effectiveFill.cgColor
            let unsungCG = effectiveUnsung.cgColor
            let activePos = positionMs ?? 0

            var pendingRect: CGRect?
            var pendingIsSung = false

            func flushPending() {
                guard let rect = pendingRect else { return }
                ctx.setFillColor(pendingIsSung ? fillCG : unsungCG)
                ctx.fill(rect)
                pendingRect = nil
            }

            for span in spans {
                let f = KaraokeFill.fillFraction(for: span.word, atMs: activePos)
                let left = f - edge
                let right = f + edge
                let startX = span.minX == line.lineMinX ? min(span.minX - 4, clipRect.minX - textX) : span.minX
                let endX = span.maxX == line.lineMaxX ? max(span.maxX + 4, clipRect.maxX - textX) : span.maxX
                let rect = CGRect(x: textX + startX, y: clipRect.minY,
                                  width: max(0, endX - startX), height: clipRect.height)

                if right <= 0 || left >= 1 || span.maxX <= span.minX {
                    let isSung = (span.maxX <= span.minX) ? (f >= 0.5) : (left >= 1)
                    if let current = pendingRect,
                       pendingIsSung == isSung,
                       abs(rect.minX - current.maxX) < 0.05 || abs(current.minX - rect.maxX) < 0.05 {
                        let minX = min(current.minX, rect.minX)
                        let maxX = max(current.maxX, rect.maxX)
                        pendingRect = CGRect(x: minX, y: clipRect.minY, width: maxX - minX, height: clipRect.height)
                    } else {
                        flushPending()
                        pendingRect = rect
                        pendingIsSung = isSung
                    }
                } else {
                    flushPending()
                    let stops = KaraokeFill.stops(left: left, right: right)
                    var components: [CGFloat] = []
                    var locations: [CGFloat] = []
                    components.reserveCapacity(stops.count * 4)
                    locations.reserveCapacity(stops.count)
                    for stop in stops {
                        let t = CGFloat(stop.intensity)
                        components.append(effectiveUnsung.redComponent + (effectiveFill.redComponent - effectiveUnsung.redComponent) * t)
                        components.append(effectiveUnsung.greenComponent + (effectiveFill.greenComponent - effectiveUnsung.greenComponent) * t)
                        components.append(effectiveUnsung.blueComponent + (effectiveFill.blueComponent - effectiveUnsung.blueComponent) * t)
                        components.append(effectiveUnsung.alphaComponent + (effectiveFill.alphaComponent - effectiveUnsung.alphaComponent) * t)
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
            flushPending()
            ctx.restoreGState()
        }

        if fade > 0 {
            applyTrailingFade(in: ctx, clipRect: clipRect, fade: fade)
        }
        if needsLayer {
            ctx.endTransparencyLayer()
        }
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
