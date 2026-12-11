import AppKit
import QuartzCore
import QuickLookUI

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
    private var scrubber: NSSlider!
    private var durationLabel: NSTextField!
    private var muteButton: NSButton!

    private var player: MPVPlayer?
    private var duration: Double = 0
    private var isPaused: Bool = false
    private var isEOF: Bool = false
    private var isScrubbing: Bool = false
    private var hudHideTimer: Timer?
    private var pendingPreviewCompletion: ((Error?) -> Void)?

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
            hudView.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            hudView.heightAnchor.constraint(equalToConstant: 40),
        ])

        let preferredHudWidth = hudView.widthAnchor.constraint(equalToConstant: 520)
        preferredHudWidth.priority = .defaultHigh
        preferredHudWidth.isActive = true

        self.view = rootView
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        hudHideTimer?.invalidate()
        hudHideTimer = nil
        player?.setPaused(true)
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

            if self.player == nil {
                guard let mpvPlayer = MPVPlayer(metalLayer: self.videoView.metalLayer) else {
                    handler(NSError(
                        domain: "dev.abdus.quicklookvideo",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to initialize libmpv"]
                    ))
                    return
                }
                mpvPlayer.delegate = self
                self.player = mpvPlayer
            }

            self.duration = 0
            self.isEOF = false
            self.isScrubbing = false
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
        let container = NSVisualEffectView()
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

        scrubber = NSSlider(value: 0, minValue: 0, maxValue: 1, target: self, action: #selector(scrubberChanged(_:)))
        scrubber.isContinuous = true
        scrubber.controlSize = .small
        scrubber.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [
            playPauseButton,
            currentTimeLabel,
            scrubber,
            durationLabel,
            muteButton,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            playPauseButton.widthAnchor.constraint(equalToConstant: 26),
            playPauseButton.heightAnchor.constraint(equalToConstant: 26),
            muteButton.widthAnchor.constraint(equalToConstant: 26),
            muteButton.heightAnchor.constraint(equalToConstant: 26),
            currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
        ])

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
        player?.togglePause()
        showHUDAndScheduleHide()
    }

    @objc private func muteClicked() {
        player?.toggleMute()
        showHUDAndScheduleHide()
    }

    @objc private func scrubberChanged(_ sender: NSSlider) {
        guard duration > 0 else { return }
        let targetTime = sender.doubleValue
        currentTimeLabel.stringValue = formatTime(targetTime)

        let eventType = NSApp.currentEvent?.type
        switch eventType {
        case .leftMouseDown, .leftMouseDragged:
            isScrubbing = true
            hudHideTimer?.invalidate()
            player?.seek(to: targetTime, exact: false)
        case .leftMouseUp:
            isScrubbing = false
            player?.seek(to: targetTime, exact: true)
            showHUDAndScheduleHide()
        default:
            isScrubbing = false
            player?.seek(to: targetTime, exact: true)
            showHUDAndScheduleHide()
        }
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
        guard !isPaused, !isEOF, !isScrubbing else { return }

        hudHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, !self.isPaused, !self.isEOF, !self.isScrubbing else { return }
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
        let symbol = muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    func player(_ player: MPVPlayer, didUpdateEOF reached: Bool) {
        isEOF = reached
        updatePlayPauseIcon()
        if reached {
            showHUDAndScheduleHide()
        }
    }

    func player(_ player: MPVPlayer, didUpdateVideoSize size: CGSize) {
        preferredContentSize = fittedPreviewSize(for: size)
        finishPendingPreview()
    }
}
