import AppKit
import Foundation
import Libmpv
import os.log

protocol MPVPlayerDelegate: AnyObject {
    func player(_ player: MPVPlayer, didUpdatePaused paused: Bool)
    func player(_ player: MPVPlayer, didUpdateTimePosition seconds: Double)
    func player(_ player: MPVPlayer, didUpdateDuration seconds: Double)
    func player(_ player: MPVPlayer, didUpdateMuted muted: Bool)
    func player(_ player: MPVPlayer, didUpdateVolume volume: Double)
    func player(_ player: MPVPlayer, didUpdateEOF reached: Bool)
    func player(_ player: MPVPlayer, didUpdateSeeking seeking: Bool)
    func player(_ player: MPVPlayer, didUpdateVideoSize size: CGSize)
}

final class MPVPlayer {
    weak var delegate: MPVPlayerDelegate?

    private let metalLayer: MetalLayer
    private let eventQueue = DispatchQueue(label: "dev.abdus.quicklookvideo.mpv.events", qos: .userInitiated)
    private let lock = NSLock()
    private let logger = Logger(subsystem: "dev.abdus.quicklookvideo", category: "mpv")

    private var mpv: OpaquePointer?
    private var videoWidth: Double = 0
    private var videoHeight: Double = 0
    private var isPaused: Bool = false
    private var isMuted: Bool = false
    private var isEOF: Bool = false
    private var seekStartTime: CFAbsoluteTime = 0

    init?(metalLayer: MetalLayer, initialVolume: Double = 50.0, initialMuted: Bool = false) {
        self.metalLayer = metalLayer
        self.isMuted = initialMuted

        guard let handle = mpv_create() else {
            logger.error("mpv_create() returned nil")
            return nil
        }

        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))
        checkError(mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid), "wid")

        let clampedVolume = min(max(initialVolume, 0), 100)
        let options: [(String, String)] = [
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox"),
            ("hr-seek", "no"),
            ("hr-seek-framedrop", "yes"),
            ("volume", String(format: "%.1f", clampedVolume)),
            ("mute", initialMuted ? "yes" : "no"),
            ("config", "no"),
            ("load-scripts", "no"),
            ("load-stats-overlay", "no"),
            ("osc", "no"),
            ("osd-level", "0"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("input-media-keys", "no"),
            ("ytdl", "no"),
            ("keep-open", "yes"),
            ("subs-match-os-language", "yes"),
            ("subs-fallback", "yes"),
            ("audio-display", "no"),
            ("idle", "yes"),
        ]
        for (key, value) in options {
            checkError(mpv_set_option_string(handle, key, value), key)
        }

        let initStatus = mpv_initialize(handle)
        if initStatus < 0 {
            logger.error("mpv_initialize failed: \(String(cString: mpv_error_string(initStatus)), privacy: .public)")
            mpv_terminate_destroy(handle)
            return nil
        }

        self.mpv = handle

        mpv_observe_property(handle, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "mute", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "volume", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "seeking", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "video-params/dw", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "video-params/dh", MPV_FORMAT_DOUBLE)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { rawCtx in
            guard let rawCtx else { return }
            let player = Unmanaged<MPVPlayer>.fromOpaque(rawCtx).takeUnretainedValue()
            player.scheduleEventRead()
        }, ctx)
    }

    deinit {
        shutdown()
    }

    func loadFile(_ url: URL) {
        lock.lock()
        videoWidth = 0
        videoHeight = 0
        isEOF = false
        lock.unlock()

        commandAsync("loadfile", args: [url.path, "replace"])
        setFlag("pause", false)
    }

    func setPaused(_ paused: Bool) {
        setFlag("pause", paused)
    }

    func togglePause() {
        lock.lock()
        let eof = isEOF
        let paused = isPaused
        lock.unlock()

        if eof {
            seek(to: 0, exact: false)
            setFlag("pause", false)
        } else {
            setFlag("pause", !paused)
        }
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        isMuted = muted
        lock.unlock()
        setFlag("mute", muted)
    }

    func toggleMute() {
        lock.lock()
        let muted = isMuted
        lock.unlock()
        setMuted(!muted)
    }

    func setVolume(_ volume: Double) {
        let clamped = min(max(volume, 0), 100)
        setDouble("volume", clamped)
    }

    func seek(to seconds: Double, exact: Bool) {
        let clamped = max(0, seconds)
        let mode = exact ? "absolute+exact" : "absolute+keyframes"
        lock.lock()
        seekStartTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()
        commandAsync("seek", args: [String(clamped), mode])
    }

    func shutdown() {
        lock.lock()
        guard let handle = mpv else {
            lock.unlock()
            return
        }
        mpv = nil
        lock.unlock()

        mpv_set_wakeup_callback(handle, nil, nil)

        // Keep metalLayer alive until mpv finishes tearing down its Vulkan surface.
        let layerRef = metalLayer
        eventQueue.async {
            _ = layerRef
            mpv_terminate_destroy(handle)
        }
    }

    // MARK: - Private helpers

    private func setFlag(_ name: String, _ flag: Bool) {
        lock.lock()
        guard let handle = mpv else {
            lock.unlock()
            return
        }
        var value: CInt = flag ? 1 : 0
        let status = mpv_set_property_async(handle, 0, name, MPV_FORMAT_FLAG, &value)
        lock.unlock()
        checkError(status, "set \(name)")
    }

    private func setDouble(_ name: String, _ number: Double) {
        lock.lock()
        guard let handle = mpv else {
            lock.unlock()
            return
        }
        var value = number
        let status = mpv_set_property_async(handle, 0, name, MPV_FORMAT_DOUBLE, &value)
        lock.unlock()
        checkError(status, "set \(name)")
    }

    private func commandAsync(_ name: String, args: [String] = []) {
        lock.lock()
        guard let handle = mpv else {
            lock.unlock()
            return
        }

        var cArgs: [UnsafePointer<CChar>?] = ([name] + args).map { UnsafePointer(strdup($0)) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }

        let status = mpv_command_async(handle, 0, &cArgs)
        lock.unlock()
        checkError(status, "command \(name)")
    }

    private func scheduleEventRead() {
        eventQueue.async { [weak self] in
            self?.drainEvents()
        }
    }

    private func drainEvents() {
        while true {
            lock.lock()
            guard let handle = mpv else {
                lock.unlock()
                return
            }
            let eventPtr = mpv_wait_event(handle, 0)
            lock.unlock()

            guard let event = eventPtr?.pointee else { return }
            if event.event_id == MPV_EVENT_NONE {
                return
            }

            handleEvent(event)
        }
    }

    private func handleEvent(_ event: mpv_event) {
        switch event.event_id {
        case MPV_EVENT_PROPERTY_CHANGE:
            guard let dataPtr = event.data else { return }
            let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
            guard let nameCStr = prop.name else { return }
            let name = String(cString: nameCStr)

            switch name {
            case "pause":
                guard prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data else { return }
                let paused = valPtr.assumingMemoryBound(to: CInt.self).pointee != 0
                lock.lock()
                isPaused = paused
                lock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdatePaused: paused)
                }

            case "time-pos":
                guard prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data else { return }
                let pos = valPtr.assumingMemoryBound(to: Double.self).pointee
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdateTimePosition: pos)
                }

            case "duration":
                guard prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data else { return }
                let duration = valPtr.assumingMemoryBound(to: Double.self).pointee
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdateDuration: duration)
                }

            case "mute":
                guard prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data else { return }
                let muted = valPtr.assumingMemoryBound(to: CInt.self).pointee != 0
                lock.lock()
                isMuted = muted
                lock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdateMuted: muted)
                }

            case "volume":
                guard prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data else { return }
                let volume = valPtr.assumingMemoryBound(to: Double.self).pointee
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdateVolume: volume)
                }

            case "eof-reached":
                guard prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data else { return }
                let eof = valPtr.assumingMemoryBound(to: CInt.self).pointee != 0
                lock.lock()
                isEOF = eof
                lock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdateEOF: eof)
                }

            case "seeking":
                guard prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data else { return }
                let seeking = valPtr.assumingMemoryBound(to: CInt.self).pointee != 0
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.player(self, didUpdateSeeking: seeking)
                }

            case "video-params/dw":
                guard prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data else { return }
                let width = valPtr.assumingMemoryBound(to: Double.self).pointee
                updateVideoDimensions(width: width, height: nil)

            case "video-params/dh":
                guard prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data else { return }
                let height = valPtr.assumingMemoryBound(to: Double.self).pointee
                updateVideoDimensions(width: nil, height: height)

            default:
                break
            }

        case MPV_EVENT_PLAYBACK_RESTART:
            lock.lock()
            let elapsedMs = seekStartTime > 0 ? (CFAbsoluteTimeGetCurrent() - seekStartTime) * 1000 : -1
            seekStartTime = 0
            lock.unlock()
            if elapsedMs >= 0 {
                logger.debug("seek completed in \(elapsedMs, format: .fixed(precision: 1)) ms")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.player(self, didUpdateSeeking: false)
            }

        case MPV_EVENT_SHUTDOWN:
            shutdown()

        default:
            break
        }
    }

    private func updateVideoDimensions(width: Double?, height: Double?) {
        lock.lock()
        if let width { videoWidth = width }
        if let height { videoHeight = height }
        let w = videoWidth
        let h = videoHeight
        lock.unlock()

        guard w > 0, h > 0 else { return }
        let size = CGSize(width: w, height: h)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.player(self, didUpdateVideoSize: size)
        }
    }

    private func checkError(_ status: CInt, _ context: String) {
        if status < 0 {
            let msg = String(cString: mpv_error_string(status))
            logger.error("mpv error [\(context, privacy: .public)]: \(msg, privacy: .public)")
        }
    }
}
