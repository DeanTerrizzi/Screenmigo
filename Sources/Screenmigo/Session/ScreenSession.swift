import AppKit
import CoreGraphics
import CoreVideo
import ScreenmigoPrivate

/// What the UI shows for one connected screen.
struct SessionSnapshot: Identifiable, Equatable {
    let id: String
    var name: String
    var address: String
    var transport: String
    var status: String
    var isStreaming: Bool
    var mode: ScreenMode
    var isTest: Bool
    var looksLike: String
    var codec: String
    var resolution: String
    var fps: Double
    var mbps: Double
    var latencyMs: Double?
    var sizePreset: DisplaySizePreset
    var placement: Placement
}

/// One remote screen: its virtual display, and the capture → encode → send pipeline.
///
/// Threading: properties in the "main" section are only touched on the main queue; those in
/// the "queue" section only on `queue` (which also receives capture callbacks).
final class ScreenSession {
    enum Phase: Equatable {
        case starting, waitingForPermission, streaming, reconnecting, failed(String), closed

        var label: String {
            switch self {
            case .starting: return "Starting…"
            case .waitingForPermission: return "Waiting for Screen Recording permission"
            case .streaming: return "Connected"
            case .reconnecting: return "Reconnecting…"
            case .failed(let message): return message
            case .closed: return "Disconnected"
            }
        }
    }

    private enum Codec { case h264, jpeg }
    private enum SourceKind { case display(CGDirectDisplayID), testPattern }
    private struct Counters { var frames = 0; var bytes = 0 }
    private struct StatsSample { var fps = 0.0; var mbps = 0.0; var latencyMs: Double?; var codec = ""; var width = 0; var height = 0 }

    let clientId: String
    let isTest: Bool
    let mode: ScreenMode
    let queue: DispatchQueue
    private weak var model: AppModel?

    // MARK: Main-queue state
    private(set) var name: String
    private var device: String
    private(set) var address: String
    private(set) var transport: String
    private(set) var screen: ClientScreen
    private var codecs: [String]
    private(set) var sizePreset: DisplaySizePreset
    private(set) var placement: Placement
    private(set) var phase: Phase = .starting
    private var display: SMVirtualDisplay?
    private(set) var displayID: CGDirectDisplayID = 0
    private var startedSourceSize = CGSize.zero
    private var configGeneration = 0
    private var awaitingMode = false
    private var placementPending = false
    private var graceWork: DispatchWorkItem?
    private var restartWork: DispatchWorkItem?
    private var settings: StreamSettings
    private var stats = StatsSample()
    private var isConnected = true

    // MARK: Session-queue state
    private var conn: ClientConnection?
    private var codec: Codec = .h264
    private var source: FrameSource?
    private var h264: H264Encoder?
    private var qSettings: StreamSettings
    private var qDisplayID: CGDirectDisplayID = 0
    private var pendingFrame: Frame?
    private var lastFrame: Frame?
    private var encoderBusy = false
    private var encodeToken = 0
    private var encodeStartedAt: UInt64 = 0
    private var needsKeyframe = true
    private var inflight = 0
    private var lastAckAt: UInt64 = 0
    private var nextFrameId: UInt32 = 0
    private var sentAvcC: Data?
    private var refineStep = 0
    private var refineWork: DispatchWorkItem?
    private var pipelineGeneration = 0
    private var encodeWidth = 0
    private var encodeHeight = 0
    private var statsTimer: DispatchSourceTimer?
    private var counters = Counters()
    private var latencyMs: Double?
    private var statsTicks = 0
    private let input = InputInjector()
    private let epoch = monotonicNanos()
    private let jpegQueue = DispatchQueue(label: "screenmigo.jpeg", qos: .userInteractive)

    init(hello: ClientHello, connection: ClientConnection, mode: ScreenMode, preset: DisplaySizePreset,
         placement: Placement, settings: StreamSettings, model: AppModel) {
        clientId = hello.clientId
        isTest = hello.wantsTestPattern
        self.mode = mode
        queue = DispatchQueue(label: "screenmigo.session.\(hello.clientId.prefix(8))", qos: .userInteractive)
        self.model = model
        name = hello.displayName
        device = hello.device
        address = connection.remoteHost
        transport = connection.transport
        screen = hello.screen
        codecs = hello.codecs
        sizePreset = preset
        self.placement = placement
        self.settings = settings
        qSettings = settings
        conn = connection
        connection.session = self
        input.onUntrusted = { [weak self] in
            DispatchQueue.main.async { self?.model?.touchInputNeedsAccessibility() }
            self?.send(["type": "notice", "message": "Touch control is off until you allow Accessibility for Screenmigo on your Mac."])
        }
    }

    // MARK: - Lifecycle (main queue)

    func begin() {
        if isTest {
            startPipeline(kind: .testPattern, sourceSize: screen.physicalSize)
            return
        }
        guard Permissions.screenRecording else {
            setPhase(.waitingForPermission)
            send(["type": "status", "state": "permission",
                  "message": "Almost there! On your Mac, allow Screen Recording for Screenmigo, then reopen Screenmigo."])
            model?.sessionNeedsScreenRecording()
            return
        }
        setPhase(.starting)
        switch mode {
        case .mirror:
            displayID = CGMainDisplayID()
            startDisplayPipeline()
        case .extend:
            if display != nil {
                apply(DisplaySpec(screen: screen, preset: sizePreset))
            } else {
                createVirtualDisplay()
            }
        }
    }

    /// The same tablet reconnected (network blip, page reload, …): reuse its display.
    func attach(_ connection: ClientConnection, hello: ClientHello) {
        graceWork?.cancel()
        graceWork = nil
        connection.session = self
        name = hello.displayName
        device = hello.device
        address = connection.remoteHost
        transport = connection.transport
        codecs = hello.codecs
        let previousScreen = screen
        screen = hello.screen
        queue.async {
            let previous = self.conn
            self.conn = connection
            if let previous = previous, previous !== connection {
                previous.send(["type": "bye", "reason": "replaced", "message": "This screen was opened in another window."])
                previous.close()
            }
        }
        isConnected = true
        Log.info("\(name) reconnected")
        switch phase {
        case .waitingForPermission, .failed:
            begin()
        case .starting:
            break // the display is still being set up; streaming starts when it's ready
        default:
            if previousScreen != screen, !isTest, mode == .extend, display != nil {
                apply(DisplaySpec(screen: screen, preset: sizePreset))
            } else {
                restartPipeline()
            }
        }
    }

    func destroy(message: String? = nil) {
        guard phase != .closed else { return }
        setPhase(.closed)
        graceWork?.cancel()
        restartWork?.cancel()
        configGeneration += 1
        queue.sync {
            if let message = message { conn?.send(["type": "bye", "reason": "closed", "message": message]) }
            conn?.close()
            conn = nil
            qStopPipeline()
            input.releaseAll()
            statsTimer?.cancel()
            statsTimer = nil
        }
        if let display = display {
            Log.info("Removed the display for \(name)")
            display.invalidate()
        }
        display = nil
        displayID = 0
        model?.sessionEnded(self)
    }

    func screenRecordingGranted() {
        if phase == .waitingForPermission { begin() }
    }

    // MARK: - Display management (main queue)

    private func createVirtualDisplay() {
        guard SMVirtualDisplay.isSupported() else {
            return fail("This Mac can't create virtual displays (macOS 11 or later is required).")
        }
        let spec = DisplaySpec(screen: screen, preset: sizePreset)
        let title = String("Screenmigo – \(device)".prefix(48))
        let created = SMVirtualDisplay(name: title, serial: stableHash32(clientId) | 1,
                                       maxPixelsWide: UInt32(spec.maxPixels), maxPixelsHigh: UInt32(spec.maxPixels),
                                       sizeInMillimeters: spec.sizeInMillimeters) { [weak self] in
            self?.virtualDisplayTerminated()
        }
        guard let virtualDisplay = created else { return fail("macOS refused to create the virtual display.") }
        display = virtualDisplay
        displayID = virtualDisplay.displayID
        Log.info("Created display \(displayID) for \(name)")
        apply(spec)
    }

    private func apply(_ spec: DisplaySpec) {
        guard let display = display else { return }
        configGeneration += 1
        let generation = configGeneration
        awaitingMode = true
        if !display.applyMode(withWidth: UInt32(spec.pointsWidth), height: UInt32(spec.pointsHeight),
                              refreshRate: 60, hiDPI: spec.hiDPI) {
            Log.error("macOS rejected the \(spec.pointsWidth)×\(spec.pointsHeight) mode")
        }
        waitForMode(width: spec.pixelWidth, height: spec.pixelHeight, generation: generation,
                    deadline: Date().addingTimeInterval(3)) { [weak self] in
            guard let self = self else { return }
            self.awaitingMode = false
            self.placeDisplay()
            self.startDisplayPipeline()
        }
    }

    private func waitForMode(width: Int, height: Int, generation: Int, deadline: Date, then: @escaping () -> Void) {
        guard generation == configGeneration, phase != .closed else { return }
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.pixelWidth == width, mode.pixelHeight == height {
            return then()
        }
        if Date() > deadline {
            Log.error("Display \(displayID) didn't switch to \(width)×\(height) in time; continuing")
            return then()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.waitForMode(width: width, height: height, generation: generation, deadline: deadline, then: then)
        }
    }

    private func placeDisplay() {
        guard display != nil, displayID != 0 else { return }
        placementPending = !DisplayArranger.place(displayID, placement: placement)
    }

    private func virtualDisplayTerminated() {
        guard phase != .closed, display != nil else { return }
        Log.error("macOS removed the display for \(name); recreating it")
        display = nil
        displayID = 0
        queue.async { self.qStopPipeline() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.phase != .closed, self.display == nil else { return }
            self.createVirtualDisplay()
        }
    }

    /// Display configuration changed somewhere (main queue).
    func displaysReconfigured() {
        if placementPending { placeDisplay() }
        guard phase == .streaming, !isTest, !awaitingMode, displayID != 0,
              let mode = CGDisplayCopyDisplayMode(displayID) else { return }
        let size = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        guard size != startedSourceSize else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startDisplayPipeline() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: - User changes (main queue)

    func setSizePreset(_ preset: DisplaySizePreset) {
        guard preset != sizePreset else { return }
        sizePreset = preset
        publish()
        send(["type": "size", "size": preset.rawValue])
        if !isTest, mode == .extend, display != nil {
            apply(DisplaySpec(screen: screen, preset: preset))
        }
    }

    func setPlacement(_ newPlacement: Placement) {
        placement = newPlacement
        publish()
        placeDisplay()
    }

    func updateSettings(_ newSettings: StreamSettings) {
        guard newSettings != settings else { return }
        let restart = newSettings.quality != settings.quality || newSettings.maxFPS != settings.maxFPS
        settings = newSettings
        queue.async { self.qSettings = newSettings }
        if restart, phase == .streaming { restartPipeline() }
    }

    private func clientScreenChanged(_ newScreen: ClientScreen) {
        guard newScreen != screen else { return }
        screen = newScreen
        Log.info("\(name) is now \(Int(newScreen.w))×\(Int(newScreen.h))")
        guard phase == .streaming || phase == .starting else { return }
        if !isTest, mode == .extend, display != nil {
            apply(DisplaySpec(screen: newScreen, preset: sizePreset))
        } else {
            restartPipeline()
        }
    }

    // MARK: - Pipeline control (main queue)

    private func restartPipeline() {
        if isTest {
            startPipeline(kind: .testPattern, sourceSize: screen.physicalSize)
        } else if displayID != 0 {
            startDisplayPipeline()
        }
    }

    private func startDisplayPipeline() {
        guard phase != .closed else { return }
        guard displayID != 0, let mode = CGDisplayCopyDisplayMode(displayID) else {
            return fail("The display isn't available.")
        }
        startPipeline(kind: .display(displayID), sourceSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight))
    }

    private func startPipeline(kind: SourceKind, sourceSize: CGSize) {
        startedSourceSize = sourceSize
        let target = EncodeSizing.fit(source: sourceSize, into: screen.physicalSize)
        let settings = self.settings
        let codecs = self.codecs
        let label = name
        setPhase(isConnected ? .streaming : .reconnecting)
        queue.async {
            self.qStartPipeline(kind: kind, width: Int(target.width), height: Int(target.height),
                                settings: settings, codecs: codecs, label: label)
        }
    }

    private func fail(_ message: String) {
        Log.error("\(name): \(message)")
        setPhase(.failed(message))
        send(["type": "status", "state": "error", "message": message])
    }

    private func setPhase(_ newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
        publish()
    }

    private func enterGracePeriod() {
        guard phase != .closed else { return }
        isConnected = false
        setPhase(.reconnecting)
        graceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            Log.info("\(self.name) didn't come back")
            self.destroy()
        }
        graceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    // MARK: - Messages from the client (server queue)

    func handleMessage(_ message: [String: Any], from connection: ClientConnection) {
        guard let type = message["type"] as? String else { return }
        switch type {
        case "ack", "keyframe", "input":
            queue.async {
                guard self.conn === connection else { return }
                self.qHandle(type, message)
            }
        case "resize":
            if let newScreen = ClientScreen(json: message["screen"]) {
                DispatchQueue.main.async { self.clientScreenChanged(newScreen) }
            }
        case "size":
            if let raw = message["size"] as? String, let preset = DisplaySizePreset(rawValue: raw) {
                DispatchQueue.main.async { self.setSizePreset(preset) }
            }
        case "bye":
            DispatchQueue.main.async {
                Log.info("\(self.name) disconnected")
                self.destroy()
            }
        default:
            break
        }
    }

    func connectionClosed(_ connection: ClientConnection) {
        queue.async {
            guard self.conn === connection else { return }
            self.conn = nil
            self.qStopPipeline()
            self.input.releaseAll()
            DispatchQueue.main.async { self.enterGracePeriod() }
        }
    }

    /// Sends a JSON message to the client (thread-safe; ordered after earlier queue work).
    func send(_ message: [String: Any]) {
        queue.async { self.conn?.send(message) }
    }

    // MARK: - Pipeline (session queue)

    private func qStartPipeline(kind: SourceKind, width: Int, height: Int, settings: StreamSettings,
                                codecs: [String], label: String) {
        qStopPipeline()
        guard let conn = conn else { return }
        pipelineGeneration &+= 1
        let generation = pipelineGeneration
        qSettings = settings
        encodeWidth = width
        encodeHeight = height
        if case .display(let id) = kind { qDisplayID = id } else { qDisplayID = 0 }
        sentAvcC = nil
        needsKeyframe = true
        inflight = 0
        lastAckAt = monotonicNanos()
        refineStep = 0

        codec = codecs.contains("h264") ? .h264 : .jpeg
        if codec == .h264 {
            do {
                let bitrate = ScreenSession.bitrate(width: width, height: height, fps: settings.maxFPS, quality: settings.quality)
                let encoder = try H264Encoder(width: width, height: height, fps: settings.maxFPS, bitrate: bitrate)
                h264 = encoder
                Log.info("Streaming \(width)×\(height) H.264 (\(encoder.modeDescription), \(bitrate / 1_000_000) Mbps) to \(label)")
            } catch {
                Log.error("H.264 encoder unavailable (\(error)); using JPEG")
                codec = .jpeg
            }
        }
        if codec == .jpeg {
            Log.info("Streaming \(width)×\(height) JPEG (compatibility mode) to \(label)")
            conn.send(["type": "config", "codec": "jpeg", "width": width, "height": height])
        }

        let fps = codec == .h264 ? settings.maxFPS : min(settings.maxFPS, 30)
        let handler: (Frame) -> Void = { [weak self] frame in self?.qOnFrame(frame, generation: generation) }
        let pixelFormat = codec == .h264 ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let newSource: FrameSource
        switch kind {
        case .display(let id):
            newSource = DisplayCaptureSource(displayID: id, width: width, height: height, pixelFormat: pixelFormat,
                                             fps: fps, queue: queue, handler: handler)
        case .testPattern:
            newSource = TestPatternSource(width: width, height: height, fps: min(fps, 30), queue: queue, handler: handler)
        }
        if newSource.start() {
            source = newSource
        } else {
            Log.error("Couldn't start capturing the screen")
            conn.send(["type": "status", "state": "error",
                       "message": "Screenmigo couldn't capture the screen. Check Screen Recording permission on the Mac and reopen Screenmigo."])
        }
        startStatsTimer()
    }

    private func qStopPipeline() {
        source?.stop()
        source = nil
        h264?.invalidate()
        h264 = nil
        pendingFrame = nil
        lastFrame = nil
        encoderBusy = false
        encodeToken &+= 1
        refineWork?.cancel()
        refineWork = nil
        pipelineGeneration &+= 1
        qDisplayID = 0
    }

    private func qOnFrame(_ frame: Frame, generation: Int) {
        guard generation == pipelineGeneration else { return }
        pendingFrame = frame
        refineStep = 0
        refineWork?.cancel()
        refineWork = nil
        qPump()
    }

    private var maxInflight: Int { codec == .h264 ? 3 : 2 }

    /// Encodes the newest frame when the network and client have room for it. Older frames are
    /// simply replaced, so latency stays low on slow links instead of building a queue.
    private func qPump() {
        guard let conn = conn, !encoderBusy, let frame = pendingFrame else { return }
        guard inflight < maxInflight, conn.socket.pendingBytes < 3_000_000 else { return }
        pendingFrame = nil
        qEncode(frame, refine: false)
    }

    private func qEncode(_ frame: Frame, refine: Bool) {
        encoderBusy = true
        encodeStartedAt = monotonicNanos()
        encodeToken &+= 1
        let token = encodeToken
        lastFrame = frame
        let keyframe = needsKeyframe
        needsKeyframe = false

        switch codec {
        case .h264:
            guard let encoder = h264 else { encoderBusy = false; return }
            encoder.encode(frame.pixelBuffer, forceKeyframe: keyframe) { [weak self] result in
                guard let self = self else { return }
                self.queue.async {
                    guard token == self.encodeToken else { return }
                    self.encoderBusy = false
                    switch result {
                    case .success(let output):
                        self.qSendH264(output, refine: refine)
                    case .failure(let error):
                        Log.debug("Frame not encoded: \(error)")
                        // A frame the rate controller skipped leaves the reference chain intact, so
                        // only a real failure, or a skipped keyframe, calls for a new keyframe.
                        // (Forcing one after every skip snowballs: big keyframe → skip → keyframe…)
                        if case H264Encoder.EncoderError.dropped = error, !keyframe {} else {
                            self.needsKeyframe = true
                        }
                    }
                    self.qScheduleRefine()
                    self.qPump()
                }
            }
        case .jpeg:
            let quality = refine ? 0.92 : qSettings.quality.jpegQuality
            jpegQueue.async { [weak self] in
                let data = JPEGEncoder.encode(frame.pixelBuffer, quality: quality)
                guard let self = self else { return }
                self.queue.async {
                    guard token == self.encodeToken else { return }
                    self.encoderBusy = false
                    if let data = data { self.qSendFrame(kind: 2, keyframe: true, refine: refine, payload: data) }
                    self.qScheduleRefine()
                    self.qPump()
                }
            }
        }
    }

    private func qSendH264(_ output: H264Encoder.Output, refine: Bool) {
        guard let conn = conn else { return }
        if output.isKeyframe, let avcC = output.avcC, avcC != sentAvcC {
            sentAvcC = avcC
            conn.send([
                "type": "config", "codec": "h264",
                "codecString": H264Encoder.codecString(from: avcC),
                "description": avcC.base64EncodedString(),
                "width": encodeWidth, "height": encodeHeight,
            ])
        }
        guard sentAvcC != nil else {
            needsKeyframe = true
            return
        }
        qSendFrame(kind: 1, keyframe: output.isKeyframe, refine: refine, payload: output.data)
    }

    /// Binary frame: [kind u8][flags u8][frame id u32 LE][send time ms u32 LE][payload]
    private func qSendFrame(kind: UInt8, keyframe: Bool, refine: Bool, payload: Data) {
        guard let conn = conn else { return }
        nextFrameId &+= 1
        var header = Data(capacity: 10)
        header.append(kind)
        header.append((keyframe ? 1 : 0) | (refine ? 2 : 0))
        withUnsafeBytes(of: nextFrameId.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: qNowMs().littleEndian) { header.append(contentsOf: $0) }
        conn.socket.send(binaryParts: [header, payload])
        inflight += 1
        counters.frames += 1
        counters.bytes += payload.count + 10
    }

    /// After the screen goes still, re-encode the last frame a few times: each pass sharpens
    /// text that was compressed while things were moving, and nudges the client's decoder.
    private func qScheduleRefine() {
        refineWork?.cancel()
        refineWork = nil
        let delays: [Double] = codec == .h264 ? [0.05, 0.25, 1.0] : [0.3]
        guard refineStep < delays.count, lastFrame != nil, conn != nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.qRefine() }
        refineWork = work
        queue.asyncAfter(deadline: .now() + delays[refineStep], execute: work)
    }

    private func qRefine() {
        guard pendingFrame == nil, !encoderBusy, let frame = lastFrame, conn != nil else { return }
        guard inflight < maxInflight else {
            qScheduleRefine()
            return
        }
        refineStep += 1
        qEncode(frame, refine: true)
    }

    private func qHandle(_ type: String, _ message: [String: Any]) {
        switch type {
        case "ack":
            inflight = max(0, inflight - 1)
            lastAckAt = monotonicNanos()
            if let sent = message["t"] as? Double {
                var rtt = Double(qNowMs()) - sent
                if rtt < 0 { rtt += 4_294_967_296 }
                if rtt < 10_000 { latencyMs = latencyMs.map { $0 * 0.85 + rtt * 0.15 } ?? rtt }
            }
            qPump()
        case "keyframe":
            if message["reset"] as? Bool == true { inflight = 0 }
            needsKeyframe = true
            if pendingFrame == nil, !encoderBusy, let frame = lastFrame { pendingFrame = frame }
            qPump()
        case "input":
            guard qSettings.allowInput, qDisplayID != 0 else { return }
            input.handle(message, displayID: qDisplayID)
        default:
            break
        }
    }

    private func startStatsTimer() {
        guard statsTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.qStatsTick() }
        timer.resume()
        statsTimer = timer
    }

    private func qStatsTick() {
        let sample = StatsSample(fps: Double(counters.frames), mbps: Double(counters.bytes) * 8 / 1_000_000,
                                 latencyMs: latencyMs, codec: codec == .h264 ? "H.264" : "JPEG",
                                 width: encodeWidth, height: encodeHeight)
        counters = Counters()

        // Watchdogs: never let a lost ack or a stuck encoder freeze the stream.
        let now = monotonicNanos()
        if inflight > 0, now - lastAckAt > 3_000_000_000 {
            inflight = 0
            needsKeyframe = true
            if pendingFrame == nil { pendingFrame = lastFrame }
        }
        if encoderBusy, now - encodeStartedAt > 2_000_000_000 {
            encoderBusy = false
            encodeToken &+= 1
            needsKeyframe = true
        }
        qPump()

        statsTicks += 1
        if statsTicks % 2 == 0, let conn = conn {
            conn.send(["type": "stats", "fps": sample.fps, "mbps": (sample.mbps * 10).rounded() / 10,
                       "latency": latencyMs.map { $0.rounded() } ?? -1, "codec": sample.codec,
                       "width": encodeWidth, "height": encodeHeight])
            conn.send(["type": "ping", "t": qNowMs()])
        }
        DispatchQueue.main.async {
            self.stats = sample
            self.publish()
        }
    }

    private func qNowMs() -> UInt32 {
        UInt32(truncatingIfNeeded: (monotonicNanos() - epoch) / 1_000_000)
    }

    static func bitrate(width: Int, height: Int, fps: Int, quality: StreamQuality) -> Int {
        let bitsPerSecond = Double(width * height * fps) * quality.bitsPerPixel
        return Int(min(max(bitsPerSecond, 3_000_000), 60_000_000))
    }

    // MARK: - UI (main queue)

    private func publish() {
        model?.sessionUpdated(self)
    }

    func snapshot() -> SessionSnapshot {
        var looksLike = isTest ? "Test pattern" : "—"
        if !isTest, displayID != 0, let mode = CGDisplayCopyDisplayMode(displayID) {
            looksLike = "\(mode.width) × \(mode.height)" + (mode.pixelWidth > mode.width ? " Retina" : "")
        }
        return SessionSnapshot(
            id: clientId, name: name, address: address, transport: transport, status: phase.label,
            isStreaming: phase == .streaming, mode: mode, isTest: isTest, looksLike: looksLike,
            codec: stats.codec, resolution: stats.width > 0 ? "\(stats.width)×\(stats.height)" : "",
            fps: stats.fps, mbps: stats.mbps, latencyMs: stats.latencyMs,
            sizePreset: sizePreset, placement: placement)
    }
}
