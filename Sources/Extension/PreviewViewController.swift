import AppKit
import Libavcodec
import Libavformat
import Libavutil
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

/// Dedicated layer-backed NSView hosting our MetalLayer as a sublayer.
/// Keeps `metalLayer.bounds`, `contentsScale`, and `drawableSize` locked to the
/// surface dimensions configured before `loadfile`, and scales/centers the layer
/// via `CATransform3D` + `position` on window resize. Because MoltenVK derives
/// its swapchain extent from `layer.bounds * layer.contentsScale` while
/// `context_moltenvk.m` only updates mpv's viewport during `reconfig`, keeping
/// `bounds` fixed prevents MoltenVK from recreating the swapchain at a size
/// mpv doesn't know about.
private final class VideoCanvasView: NSView {
    let metalLayer = MetalLayer()
    var onClick: (() -> Void)?

    private let surfaceScale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsGravity = .resize
        metalLayer.contentsScale = surfaceScale
        metalLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "transform": NSNull(),
        ]
        layer?.addSublayer(metalLayer)
        setSurfaceSize(CGSize(width: 1920, height: 1080))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        updateLayerTransform()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerTransform()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerTransform()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick?()
        }
    }

    /// Scales and centers `metalLayer` to aspect-fit `bounds` without changing
    /// `metalLayer.bounds` or `drawableSize`.
    func updateLayerTransform() {
        let layerSize = metalLayer.bounds.size
        guard layerSize.width > 0, layerSize.height > 0,
              bounds.width > 0, bounds.height > 0 else { return }

        let fitScale = min(bounds.width / layerSize.width, bounds.height / layerSize.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        metalLayer.transform = CATransform3DMakeScale(fitScale, fitScale, 1)
        CATransaction.commit()
    }

    /// Sets the Metal swapchain backing resolution before mpv configures the VO.
    func setSurfaceSize(_ pixelSize: CGSize) {
        guard pixelSize.width > 1, pixelSize.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = surfaceScale
        metalLayer.bounds = CGRect(
            x: 0,
            y: 0,
            width: pixelSize.width / surfaceScale,
            height: pixelSize.height / surfaceScale
        )
        metalLayer.drawableSize = pixelSize
        CATransaction.commit()
        updateLayerTransform()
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

/// Probes the video stream's display dimensions (including SAR and rotation)
/// directly from the container header using Libavformat so we can size the
/// Metal swapchain to the exact video aspect ratio before mpv configures its VO.
private func probeVideoDisplaySize(at url: URL) -> CGSize? {
    guard url.isFileURL else { return nil }
    var formatCtx: UnsafeMutablePointer<AVFormatContext>?
    guard avformat_open_input(&formatCtx, url.path, nil, nil) == 0, let ctx = formatCtx else {
        return nil
    }
    defer { avformat_close_input(&formatCtx) }

    func findVideoStream() -> UnsafeMutablePointer<AVStream>? {
        let count = Int(ctx.pointee.nb_streams)
        guard let streams = ctx.pointee.streams else { return nil }
        for i in 0..<count {
            guard let stream = streams[i], let codecpar = stream.pointee.codecpar else { continue }
            if codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
               (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) == 0
            {
                return stream
            }
        }
        return nil
    }

    var videoStream = findVideoStream()
    if videoStream == nil ||
        (videoStream?.pointee.codecpar?.pointee.width ?? 0) <= 0 ||
        (videoStream?.pointee.codecpar?.pointee.height ?? 0) <= 0
    {
        if avformat_find_stream_info(ctx, nil) >= 0 {
            videoStream = findVideoStream()
        }
    }

    guard let stream = videoStream, let codecpar = stream.pointee.codecpar else { return nil }
    var width = Double(codecpar.pointee.width)
    var height = Double(codecpar.pointee.height)
    guard width > 0, height > 0 else { return nil }

    let sar = av_guess_sample_aspect_ratio(ctx, stream, nil)
    if sar.num > 0 && sar.den > 0 && sar.num != sar.den {
        width *= Double(sar.num) / Double(sar.den)
    }

    if let sideData = av_packet_side_data_get(
        codecpar.pointee.coded_side_data,
        codecpar.pointee.nb_coded_side_data,
        AV_PKT_DATA_DISPLAYMATRIX
    ), let data = sideData.pointee.data {
        let matrix = data.withMemoryRebound(to: Int32.self, capacity: 9) { $0 }
        let rotation = av_display_rotation_get(matrix)
        if rotation.isFinite {
            let normalized = abs(Int(rotation.rounded())) % 180
            if normalized >= 45 && normalized <= 135 {
                swap(&width, &height)
            }
        }
    }

    return CGSize(width: width, height: height)
}

/// Computes a crisp Metal backing resolution matching `videoSize`'s aspect ratio
/// so mpv renders edge-to-edge without baked-in letterbox/pillarbox bars and
/// CoreAnimation can smoothly scale the layer to any window size.
private func optimalSurfaceSize(for videoSize: CGSize?) -> CGSize {
    let base = (videoSize != nil && videoSize!.width > 0 && videoSize!.height > 0)
        ? videoSize!
        : CGSize(width: 1920, height: 1080)

    let screen = NSScreen.main
    let screenScale = screen?.backingScaleFactor ?? 2.0
    let screenMaxDim = max(
        (screen?.frame.width ?? 1440) * screenScale,
        (screen?.frame.height ?? 900) * screenScale
    )
    let maxLongEdge = max(min(screenMaxDim, 3840), 2560)
    let minLongEdge: CGFloat = 1280

    let longEdge = max(base.width, base.height)
    let targetLongEdge = min(max(longEdge, minLongEdge), maxLongEdge)
    let scale = targetLongEdge / longEdge

    return CGSize(
        width: max((base.width * scale).rounded(), 2),
        height: max((base.height * scale).rounded(), 2)
    )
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
            hudView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -12),
            hudView.leadingAnchor.constraint(greaterThanOrEqualTo: rootView.leadingAnchor, constant: 12),
            hudView.trailingAnchor.constraint(lessThanOrEqualTo: rootView.trailingAnchor, constant: -12),
            hudView.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            hudView.heightAnchor.constraint(equalToConstant: 40),
        ])

        let preferredHudWidth = hudView.widthAnchor.constraint(equalToConstant: 580)
        preferredHudWidth.priority = .defaultHigh
        preferredHudWidth.isActive = true

        self.view = rootView
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateHUDLayoutForWidth(view.bounds.width)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        configureAncestorRecognizers()
        updateHUDLayoutForWidth(view.bounds.width)
    }

    private func updateHUDLayoutForWidth(_ width: CGFloat) {
        let showVolumeSlider = width >= 380
        let showDuration = width >= 290
        let showCurrentTime = width >= 220

        if volumeSlider.isHidden == showVolumeSlider {
            volumeSlider.isHidden = !showVolumeSlider
        }
        if durationLabel.isHidden == showDuration {
            durationLabel.isHidden = !showDuration
        }
        if currentTimeLabel.isHidden == showCurrentTime {
            currentTimeLabel.isHidden = !showCurrentTime
        }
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

            let probedSize = probeVideoDisplaySize(at: url)
            if let probedSize {
                self.preferredContentSize = fittedPreviewSize(for: probedSize)
            }
            self.videoView.setSurfaceSize(optimalSurfaceSize(for: probedSize))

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
        scrubber.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        volumeSlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        stack.detachesHiddenViews = true
        stack.setCustomSpacing(4, after: muteButton)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let volumeWidth = volumeSlider.widthAnchor.constraint(equalToConstant: 68)
        volumeWidth.priority = .defaultHigh
        let currentTimeMinWidth = currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38)
        currentTimeMinWidth.priority = .defaultHigh
        let durationMinWidth = durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38)
        durationMinWidth.priority = .defaultHigh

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
            volumeWidth,
            currentTimeMinWidth,
            durationMinWidth,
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
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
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
