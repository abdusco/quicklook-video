import AppKit
import os.log
import QuartzCore
import QuickLookUI

private enum Prefs {
    static let volumeKey = "savedVolume"
    static let mutedKey = "savedMuted"
    static let defaultVolume: Double = 50.0

    static var volume: Double {
        get {
            guard let value = UserDefaults.standard.object(forKey: volumeKey) as? Double else {
                return defaultVolume
            }
            return min(max(value, 0), 100)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0), 100), forKey: volumeKey)
        }
    }

    static var muted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }
}

/// Slider that always jumps directly to the clicked track position using
/// non-blocking responder tracking (`mouseDown` / `mouseDragged` / `mouseUp`)
/// so AppKit flushes UI updates immediately without stalling in a modal loop
/// inside Quick Look's remote view service.
private final class JumpSlider: NSSlider {
    var onDragBegan: ((Double) -> Void)?
    var onDragChanged: ((Double) -> Void)?
    var onDragEnded: ((Double, Bool) -> Void)?

    private let logger = Logger(subsystem: "dev.abdus.quicklookvideo", category: "ui")
    private var isTrackingDrag = false
    private var didDrag = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func value(for windowPoint: NSPoint) -> Double {
        let local = convert(windowPoint, from: nil)
        let barRect = (cell as? NSSliderCell)?.barRect(flipped: isFlipped) ?? bounds
        let width = max(barRect.width, 1)
        let fraction = min(max((local.x - barRect.minX) / width, 0), 1)
        return minValue + Double(fraction) * (maxValue - minValue)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let eventLagMs = (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000
        logger.debug("slider mouseDown lag=\(eventLagMs, format: .fixed(precision: 1)) ms")

        isTrackingDrag = true
        didDrag = false
        let startValue = value(for: event.locationInWindow)
        doubleValue = startValue
        needsDisplay = true
        onDragBegan?(startValue)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingDrag else { return }
        didDrag = true
        let currentValue = value(for: event.locationInWindow)
        doubleValue = currentValue
        needsDisplay = true
        onDragChanged?(currentValue)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingDrag else { return }
        let endValue = value(for: event.locationInWindow)
        let dragged = didDrag
        isTrackingDrag = false
        didDrag = false
        doubleValue = endValue
        needsDisplay = true
        onDragEnded?(endValue, dragged)
    }
}

private final class HUDVisualEffectView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Dedicated layer-backed NSView hosting our MetalLayer so AppKit controls
/// overlay cleanly on top without colliding with MoltenVK presentation.
private final class VideoCanvasView: NSView {
    let metalLayer = MetalLayer()
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        return metalLayer
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick?()
        }
    }

    func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        metalLayer.frame = bounds
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if size.width > 1 && size.height > 1 {
            metalLayer.drawableSize = size
        }
    }
}

private final class RootTrackingView: NSView {
    var onMouseActivity: (() -> Void)?
    var onMouseExited: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onMouseActivity?()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseActivity?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseExited?()
    }
}

private func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
}

private func fittedPreviewSize(for videoSize: CGSize) -> CGSize {
    guard videoSize.width > 0, videoSize.height > 0 else {
        return CGSize(width: 854, height: 480)
    }

    let maxWidth: CGFloat = 1080
    let maxHeight: CGFloat = 720
    let minWidth: CGFloat = 480
    let minHeight: CGFloat = 300

    let aspect = videoSize.width / videoSize.height
    var width = min(videoSize.width, maxWidth)
    var height = width / aspect

    if height > maxHeight {
        height = maxHeight
        width = height * aspect
    }
    if width < minWidth && height < minHeight {
        let scale = max(minWidth / width, minHeight / height)
        width = min(width * scale, maxWidth)
        height = min(height * scale, maxHeight)
    }

    return CGSize(width: width.rounded(), height: height.rounded())
}

@objc(PreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController, MPVPlayerDelegate {
    private var rootView: RootTrackingView!
    private var videoView: VideoCanvasView!
    private var hudView: NSVisualEffectView!
    private var playPauseButton: NSButton!
    private var currentTimeLabel: NSTextField!
    private var scrubber: JumpSlider!
    private var durationLabel: NSTextField!
    private var muteButton: NSButton!
    private var volumeSlider: JumpSlider!

    private var player: MPVPlayer?
    private var duration: Double = 0
    private var isPaused: Bool = false
    private var isEOF: Bool = false
    private var isMuted: Bool = Prefs.muted
    private var currentVolume: Double = Prefs.volume
    private var lastNonZeroVolume: Double = Prefs.volume > 0 ? Prefs.volume : Prefs.defaultVolume
    private var isScrubbing: Bool = false
    private var isAdjustingVolume: Bool = false
    private var lastSeekDispatchTime: CFAbsoluteTime = 0
    private var lastSeekTarget: Double = -1
    private var suppressTimeUpdatesUntil: CFAbsoluteTime = 0
    private var isSeekInFlight: Bool = false
    private var hudHideTimer: Timer?
    private var pendingPreviewCompletion: ((Error?) -> Void)?
    private var ancestorRecognizers: [NSGestureRecognizer] = []

    override func loadView() {
        let initialSize = CGSize(width: 854, height: 480)
        preferredContentSize = initialSize

        rootView = RootTrackingView(frame: NSRect(origin: .zero, size: initialSize))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.black.cgColor
        rootView.onMouseActivity = { [weak self] in self?.showHUDAndScheduleHide() }
        rootView.onMouseExited = { [weak self] in self?.scheduleHUDHide(delay: 0.6) }

        videoView = VideoCanvasView(frame: rootView.bounds)
        videoView.translatesAutoresizingMaskIntoConstraints = false
        videoView.onClick = { [weak self] in
            self?.player?.togglePause()
            self?.showHUDAndScheduleHide()
        }
        rootView.addSubview(videoView)

        hudView = makeHUDView()
        rootView.addSubview(hudView)

        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: rootView.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            hudView.centerXAnchor.constraint(equalTo: rootView.centerXAnchor),
            hudView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -16),
            hudView.leadingAnchor.constraint(greaterThanOrEqualTo: rootView.leadingAnchor, constant: 20),
            hudView.trailingAnchor.constraint(lessThanOrEqualTo: rootView.trailingAnchor, constant: -20),
            hudView.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            hudView.heightAnchor.constraint(equalToConstant: 40),
        ])

        let preferredHudWidth = hudView.widthAnchor.constraint(equalToConstant: 580)
        preferredHudWidth.priority = .defaultHigh
        preferredHudWidth.isActive = true

        self.view = rootView
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        configureAncestorRecognizers()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        setAncestorRecognizersEnabled(true)
        hudHideTimer?.invalidate()
        hudHideTimer = nil
        player?.setPaused(true)
    }

    private func configureAncestorRecognizers() {
        var found: [NSGestureRecognizer] = []
        var current = view.superview
        while let ancestor = current {
            for recognizer in ancestor.gestureRecognizers {
                if recognizer.delaysPrimaryMouseButtonEvents {
                    recognizer.delaysPrimaryMouseButtonEvents = false
                }
                found.append(recognizer)
            }
            current = ancestor.superview
        }
        ancestorRecognizers = found
    }

    private func setAncestorRecognizersEnabled(_ enabled: Bool) {
        if ancestorRecognizers.isEmpty {
            configureAncestorRecognizers()
        }
        for recognizer in ancestorRecognizers {
            recognizer.isEnabled = enabled
        }
    }

    private func cancelAncestorRecognizers() {
        setAncestorRecognizersEnabled(false)
        DispatchQueue.main.async { [weak self] in
            self?.setAncestorRecognizersEnabled(true)
        }
    }

    deinit {
        hudHideTimer?.invalidate()
        player?.shutdown()
    }

    // MARK: - QLPreviewingController

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                handler(nil)
                return
            }

            self.finishPendingPreview()
            _ = self.view // triggers loadView() if needed
            self.videoView.updateDrawableSize()

            let savedVolume = Prefs.volume
            let savedMuted = Prefs.muted
            self.currentVolume = savedVolume
            self.isMuted = savedMuted
            if savedVolume > 0 {
                self.lastNonZeroVolume = savedVolume
            }
            self.volumeSlider.doubleValue = savedMuted ? 0 : savedVolume
            self.updateVolumeIcon()

            if self.player == nil {
                guard let mpvPlayer = MPVPlayer(
                    metalLayer: self.videoView.metalLayer,
                    initialVolume: savedVolume,
                    initialMuted: savedMuted
                ) else {
                    handler(NSError(
                        domain: "dev.abdus.quicklookvideo",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to initialize libmpv"]
                    ))
                    return
                }
                mpvPlayer.delegate = self
                self.player = mpvPlayer
            } else {
                self.player?.setVolume(savedVolume)
                self.player?.setMuted(savedMuted)
            }

            self.duration = 0
            self.isEOF = false
            self.isScrubbing = false
            self.isSeekInFlight = false
            self.suppressTimeUpdatesUntil = 0
            self.scrubber.minValue = 0
            self.scrubber.maxValue = 1
            self.scrubber.doubleValue = 0
            self.currentTimeLabel.stringValue = "0:00"
            self.durationLabel.stringValue = "0:00"

            self.pendingPreviewCompletion = handler
            self.player?.loadFile(url)
            self.showHUDAndScheduleHide()

            // Wait briefly for video dimensions so Quick Look sizes the panel to match
            // the aspect ratio, without delaying startup if probing takes longer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.finishPendingPreview()
            }
        }
    }

    private func finishPendingPreview() {
        guard let completion = pendingPreviewCompletion else { return }
        pendingPreviewCompletion = nil
        completion(nil)
    }

    // MARK: - HUD construction

    private func makeHUDView() -> NSVisualEffectView {
        let container = HUDVisualEffectView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.material = .hudWindow
        container.blendingMode = .withinWindow
        container.state = .active
        container.appearance = NSAppearance(named: .darkAqua)
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        playPauseButton = makeIconButton(symbol: "pause.fill", action: #selector(playPauseClicked))
        muteButton = makeIconButton(symbol: "speaker.wave.2.fill", action: #selector(muteClicked))

        currentTimeLabel = makeTimeLabel(alignment: .right)
        durationLabel = makeTimeLabel(alignment: .left)

        scrubber = JumpSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
        scrubber.controlSize = .small
        scrubber.translatesAutoresizingMaskIntoConstraints = false
        scrubber.onDragBegan = { [weak self] target in
            self?.handleScrubBegan(target)
        }
        scrubber.onDragChanged = { [weak self] target in
            self?.handleScrubChanged(target)
        }
        scrubber.onDragEnded = { [weak self] target, didDrag in
            self?.handleScrubEnded(target, didDrag: didDrag)
        }

        volumeSlider = JumpSlider(
            value: isMuted ? 0 : currentVolume,
            minValue: 0,
            maxValue: 100,
            target: nil,
            action: nil
        )
        volumeSlider.controlSize = .small
        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.onDragBegan = { [weak self] val in
            self?.isAdjustingVolume = true
            self?.setAncestorRecognizersEnabled(false)
            self?.hudHideTimer?.invalidate()
            self?.applyVolumeChange(val)
        }
        volumeSlider.onDragChanged = { [weak self] val in
            self?.applyVolumeChange(val)
        }
        volumeSlider.onDragEnded = { [weak self] val, _ in
            guard let self else { return }
            self.applyVolumeChange(val)
            self.isAdjustingVolume = false
            self.setAncestorRecognizersEnabled(true)
            self.persistAudioPrefs()
            self.showHUDAndScheduleHide()
        }

        let stack = NSStackView(views: [
            playPauseButton,
            currentTimeLabel,
            scrubber,
            durationLabel,
            muteButton,
            volumeSlider,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.setCustomSpacing(4, after: muteButton)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            playPauseButton.widthAnchor.constraint(equalToConstant: 26),
            playPauseButton.heightAnchor.constraint(equalToConstant: 26),
            muteButton.widthAnchor.constraint(equalToConstant: 24),
            muteButton.heightAnchor.constraint(equalToConstant: 26),
            volumeSlider.widthAnchor.constraint(equalToConstant: 68),
            currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
        ])

        updateVolumeIcon()
        return container
    }

    private func makeIconButton(symbol: String, action: Selector) -> NSButton {
        let button = NSButton(frame: .zero)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.contentTintColor = .white
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.target = self
        button.action = action
        return button
    }

    private func makeTimeLabel(alignment: NSTextAlignment) -> NSTextField {
        let label = NSTextField(labelWithString: "0:00")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = NSColor.white.withAlphaComponent(0.85)
        label.alignment = alignment
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    // MARK: - Actions

    @objc private func playPauseClicked() {
        cancelAncestorRecognizers()
        player?.togglePause()
        showHUDAndScheduleHide()
    }

    @objc private func muteClicked() {
        cancelAncestorRecognizers()
        if isMuted || currentVolume <= 0 {
            let restored = lastNonZeroVolume > 0 ? lastNonZeroVolume : Prefs.defaultVolume
            currentVolume = restored
            isMuted = false
            player?.setVolume(restored)
            player?.setMuted(false)
            volumeSlider.doubleValue = restored
        } else {
            lastNonZeroVolume = currentVolume
            isMuted = true
            player?.setMuted(true)
            volumeSlider.doubleValue = 0
        }
        updateVolumeIcon()
        persistAudioPrefs()
        showHUDAndScheduleHide()
    }

    private func applyVolumeChange(_ value: Double) {
        let clamped = min(max(value.rounded(), 0), 100)
        currentVolume = clamped
        if clamped > 0 {
            lastNonZeroVolume = clamped
            if isMuted {
                isMuted = false
                player?.setMuted(false)
            }
            player?.setVolume(clamped)
        } else {
            isMuted = true
            player?.setVolume(0)
            player?.setMuted(true)
        }
        updateVolumeIcon()
    }

    private func persistAudioPrefs() {
        Prefs.muted = isMuted
        if currentVolume > 0 {
            Prefs.volume = currentVolume
        } else {
            Prefs.volume = lastNonZeroVolume
        }
    }

    private func handleScrubBegan(_ target: Double) {
        guard duration > 0 else { return }
        isScrubbing = true
        setAncestorRecognizersEnabled(false)
        hudHideTimer?.invalidate()
        currentTimeLabel.stringValue = formatTime(target)
        dispatchSeek(to: target, exact: duration < 15)
    }

    private func handleScrubChanged(_ target: Double) {
        guard duration > 0 else { return }
        currentTimeLabel.stringValue = formatTime(target)
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastSeekDispatchTime >= 0.05 {
            dispatchSeek(to: target, exact: false)
        }
    }

    private func handleScrubEnded(_ target: Double, didDrag: Bool) {
        setAncestorRecognizersEnabled(true)
        guard duration > 0 else {
            isScrubbing = false
            return
        }
        currentTimeLabel.stringValue = formatTime(target)
        if didDrag && abs(target - lastSeekTarget) > 0.05 {
            dispatchSeek(to: target, exact: duration < 15)
        }
        isScrubbing = false
        showHUDAndScheduleHide()
    }

    private func dispatchSeek(to target: Double, exact: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        lastSeekDispatchTime = now
        lastSeekTarget = target
        isSeekInFlight = true
        suppressTimeUpdatesUntil = now + 0.6
        player?.seek(to: target, exact: exact)
    }

    // MARK: - HUD visibility

    private func showHUDAndScheduleHide() {
        hudHideTimer?.invalidate()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            hudView.animator().alphaValue = 1.0
        }
        scheduleHUDHide(delay: 2.5)
    }

    private func scheduleHUDHide(delay: TimeInterval) {
        hudHideTimer?.invalidate()
        guard !isPaused, !isEOF, !isScrubbing, !isAdjustingVolume else { return }

        hudHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, !self.isPaused, !self.isEOF, !self.isScrubbing, !self.isAdjustingVolume else { return }
            if let window = self.view.window {
                let mouseInHUD = self.hudView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if self.hudView.bounds.contains(mouseInHUD) {
                    return
                }
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                self.hudView.animator().alphaValue = 0.0
            }
        }
    }

    private func updatePlayPauseIcon() {
        let symbol = (isPaused || isEOF) ? "play.fill" : "pause.fill"
        playPauseButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    private func updateVolumeIcon() {
        let symbol: String
        if isMuted || currentVolume <= 0 {
            symbol = "speaker.slash.fill"
        } else if currentVolume < 34 {
            symbol = "speaker.wave.1.fill"
        } else if currentVolume < 67 {
            symbol = "speaker.wave.2.fill"
        } else {
            symbol = "speaker.wave.3.fill"
        }
        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    // MARK: - MPVPlayerDelegate

    func player(_ player: MPVPlayer, didUpdatePaused paused: Bool) {
        isPaused = paused
        updatePlayPauseIcon()
        if paused {
            showHUDAndScheduleHide()
        } else {
            scheduleHUDHide(delay: 2.0)
        }
    }

    func player(_ player: MPVPlayer, didUpdateTimePosition seconds: Double) {
        guard !isScrubbing else { return }
        if isSeekInFlight && CFAbsoluteTimeGetCurrent() < suppressTimeUpdatesUntil {
            return
        }
        isSeekInFlight = false
        currentTimeLabel.stringValue = formatTime(seconds)
        if duration > 0 {
            scrubber.doubleValue = min(max(seconds, 0), duration)
        }
    }

    func player(_ player: MPVPlayer, didUpdateDuration seconds: Double) {
        duration = max(0, seconds)
        durationLabel.stringValue = formatTime(duration)
        scrubber.maxValue = max(duration, 1)
    }

    func player(_ player: MPVPlayer, didUpdateMuted muted: Bool) {
        guard !isAdjustingVolume else { return }
        isMuted = muted
        volumeSlider.doubleValue = muted ? 0 : currentVolume
        updateVolumeIcon()
    }

    func player(_ player: MPVPlayer, didUpdateVolume volume: Double) {
        guard !isAdjustingVolume else { return }
        currentVolume = min(max(volume, 0), 100)
        if currentVolume > 0 {
            lastNonZeroVolume = currentVolume
        }
        if !isMuted {
            volumeSlider.doubleValue = currentVolume
        }
        updateVolumeIcon()
    }

    func player(_ player: MPVPlayer, didUpdateEOF reached: Bool) {
        isEOF = reached
        updatePlayPauseIcon()
        if reached {
            showHUDAndScheduleHide()
        }
    }

    func player(_ player: MPVPlayer, didUpdateSeeking seeking: Bool) {
        if !seeking {
            isSeekInFlight = false
            suppressTimeUpdatesUntil = 0
        }
    }

    func player(_ player: MPVPlayer, didUpdateVideoSize size: CGSize) {
        preferredContentSize = fittedPreviewSize(for: size)
        finishPendingPreview()
    }
}
