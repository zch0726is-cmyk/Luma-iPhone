import AVFoundation
import Combine
import CoreMotion
import CoreImage
import UIKit
import Photos

enum EditStyle: String, CaseIterable {
    case auto = "自动", landscape = "风光", portrait = "人像"
}

final class MotionFile {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }
}

struct Options {
    var tuning = ColourTune()
    var mode = Mode.photo
    var aperture: Float = 2.8
    var ai = true          // AI framing: zoom, lens and crop
    var level = true       // straighten small tilts
    var bestShot = true
    var look = Look.auto   // .auto = AI colour, .clear = no grading
    var grain = false      // off by default: accuracy first
    var original = false
    var flash = false
    var live = false       // Live Photo: still + 1.5 s movie; turns off best-shot bursts and AI crop
}

enum ZoomOwner { case ai, user, off }

struct Meter {
    var plan = Plan()
    var zoom: CGFloat = 1
    var minZoom: CGFloat = 1
    var lenses: [CGFloat] = [1]
    var iso = 0
    var speed = 0
    var bias: Float = 0
    var front = false
    var flash = false
    var depth = false
    var liveSupported = false
    var liveActive = false
    var director = ZoomOwner.ai
    var roll: Double?
}

final class Finder: ObservableObject {
    @Published var frame: CGImage?
}

// Device state and the video delegate are confined to queue. Only UI publications run on main.
final class Capture: NSObject, ObservableObject {
    let finder = Finder()
    @Published private(set) var meter = Meter()
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published private(set) var fullscreen = false
    @Published private(set) var last: Data?
    @Published private(set) var saved = false
    @Published private(set) var saveFailed = false
    @Published private(set) var developing = 0     // photos still being processed in the background
    @Published private(set) var lastOriginal: Data?
    @Published private(set) var lastMovie: MotionFile?
    @Published private(set) var importBusy = false
    @Published private(set) var editStyle = EditStyle.auto
    @Published private(set) var trimImport = true
    @Published private(set) var importTune = ColourTune()
    @Published private(set) var importFailed = false
    private var reviewID = UUID()
    @Published private(set) var pendingImport = false   // an edited import waiting for 存储
    @Published var problem: String?
    @Published var notice: String?
    @Published var options = Options() {
        didSet {
            let value = options, aiChanged = options.ai != oldValue.ai
            let modeChanged = options.mode != oldValue.mode || options.live != oldValue.live
            queue.async {
                self.settings = value
                if modeChanged { self.applyMode() }
                if aiChanged || modeChanged { self.userZoom = false; self.aiSteady = 0 }
                if let d = self.input?.device { self.publish(d) }
            }
        }
    }

    private let queue = DispatchQueue(label: "luma.camera", qos: .userInitiated)
    private let analysis = DispatchQueue(label: "luma.vision", qos: .userInitiated)
    private let processor = DispatchQueue(label: "luma.still", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let photo = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private let preview = Recipe.context()
    private var previewRecipe: Recipe?
    @Published private(set) var lastSelection = ""
    private let developer = Developer()
    private var guide = VisionGuide()
    private var input: AVCaptureDeviceInput?
    private var settings = Options()
    private var plan = Plan()
    private var generation = 0
    private var reading = false
    private var nextAnalysis = 0.0, nextFrame = 0.0, nextFocus = 0.0, nextEV = 0.0
    private var lastReading = 0.0
    private var lastZoom: CGFloat = 1
    private var lastFocus: CGPoint?
    private var frameInFlight = false
    private struct Burst {
        let info: SequenceInfo
        let started: Double
        let limit: Int
        let zoom: CGFloat
        var ids: [Int64] = []
        var outstanding = Set<Int64>()
        var frames = [Int64: Data]()
        var tries = 0
        var stopped = false
        var movie: MotionFile?
        // Later frames only count while the scene can still be the same moment.
        var window: Double { 0.5 + 0.45 * Double(limit - 1) }
    }
    private var pending: Burst?
    private var responsive = false
    private let motion = CMMotionManager()
    // AI framing state. userZoom: the user took over the zoom; AI waits until they hand it back.
    private var userZoom = false
    private var aiSteady = 0
    private var aiLast = 0.0
    private var aiTarget: CGFloat?
    private var stops: [CGFloat] = [1]
    private var manualUntil = 0.0
    private var requested = false
    private var tokens: [NSObjectProtocol] = []

    override init() {
        super.init()
        for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification, AVCaptureSession.interruptionEndedNotification] {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: .main) { [weak self] note in
                guard let self else { return }
                if note.name == AVCaptureSession.interruptionEndedNotification {
                    self.queue.async { if self.requested { self.start() } }
                } else {
                    self.ready = false
                    self.problem = "相机暂时不可用，请稍后重试"
                }
            })
        }
    }
    deinit { for t in tokens { NotificationCenter.default.removeObserver(t) } }

    func activate(_ active: Bool) {
        if !active { ready = false }
        queue.async {
            self.requested = active
            if !active {
                if self.motion.isDeviceMotionActive { self.motion.stopDeviceMotionUpdates() }
                if self.session.isRunning { self.session.stopRunning() }
                self.resetGuide()
                return
            }
            #if targetEnvironment(simulator)
            self.start()
            return
            #endif
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { _ in self.queue.async { self.start() } }
            } else { self.start() }
        }
    }

    private func start() {
        guard requested else { return }
        #if targetEnvironment(simulator)
        startDemo()
        return
        #endif
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            report("请在系统设置中允许「映光」使用相机")
            return
        }
        do {
            if input == nil { try configure(front: false) }
            if !session.isRunning { session.startRunning() }
            if motion.isDeviceMotionAvailable && !motion.isDeviceMotionActive {
                motion.deviceMotionUpdateInterval = 1.0 / 60
                motion.startDeviceMotionUpdates()
            }
            guard session.isRunning else { throw Failure.configuration }
            DispatchQueue.main.async { self.problem = nil; self.ready = true }
        } catch { report("无法启动相机，请在有摄像头的 iPhone 上重试") }
    }

    private func report(_ text: String) {
        DispatchQueue.main.async { self.ready = false; self.problem = text }
    }

    private func resetGuide() {
        generation += 1
        guide = VisionGuide()
        plan = Plan()
        lastReading = 0
        nextFocus = 0
        lastFocus = nil
        previewRecipe = nil
        manualUntil = 0
        nextEV = 0
    }

    private func configure(front: Bool) throws {
        let types: [AVCaptureDevice.DeviceType] = front ? [.builtInTrueDepthCamera, .builtInWideAngleCamera] :
            [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let position: AVCaptureDevice.Position = front ? .front : .back
        guard let d = types.compactMap({ AVCaptureDevice.default($0, for: .video, position: position) }).first else { throw Failure.noDevice }
        let newInput = try AVCaptureDeviceInput(device: d)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if let old = input { session.removeInput(old) }
        guard session.canAddInput(newInput) else {
            if let old = input, session.canAddInput(old) { session.addInput(old) }
            throw Failure.configuration
        }
        session.addInput(newInput)
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        if input == nil {
            guard session.canAddOutput(photo) else { session.removeInput(newInput); throw Failure.configuration }
            session.addOutput(photo)
            video.alwaysDiscardsLateVideoFrames = true
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            guard session.canAddOutput(video) else {
                session.removeOutput(photo); session.removeInput(newInput); throw Failure.configuration
            }
            session.addOutput(video)
            video.setSampleBufferDelegate(self, queue: queue)
        }
        input = newInput
        photo.maxPhotoQualityPrioritization = .quality
        // Zero shutter lag takes the frame from the moment of the press, not after the delay.
        // Responsive capture lets the next best-shot frame start while the previous one processes.
        if photo.isZeroShutterLagSupported { photo.isZeroShutterLagEnabled = true }
        if photo.isResponsiveCaptureSupported { photo.isResponsiveCaptureEnabled = true }
        responsive = photo.isResponsiveCaptureEnabled
        configureDepth()
        let dimensions = d.activeFormat.supportedMaxPhotoDimensions
        let sizes = dimensions.sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
        if let size = sizes.filter({ Int($0.width) * Int($0.height) <= 25_000_000 }).last ?? sizes.first {
            photo.maxPhotoDimensions = size
        }
        for output in [video as AVCaptureOutput, photo as AVCaptureOutput] {
            guard let c = output.connection(with: .video) else { continue }
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = front && (output === video || photo.isLivePhotoCaptureEnabled)
            }
        }
        if session.supportsControls {
            session.setControlsDelegate(self, queue: queue)
            for control in session.controls { session.removeControl(control) }
            let slider = AVCaptureSystemZoomSlider(device: d)
            if session.canAddControl(slider) { session.addControl(slider) }
        }
        resetGuide()
        userZoom = false
        aiTarget = nil
        setZoom(1)
        if (try? d.lockForConfiguration()) != nil {
            defer { d.unlockForConfiguration() }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        }
        publish(d)
    }

    // Portrait needs depth and the portrait matte from the photo output. Changing it reconfigures
    // the session briefly, so it only happens on a mode switch or a lens flip.
    // Live Photo capture keeps a short movie buffer running, so it is only enabled while asked for.
    private func configureDepth() {
        // Live takes precedence over hardware depth. Vision can segment the key photo.
        let live = settings.live && photo.isLivePhotoCaptureSupported
        let want = settings.mode == .portrait && !live
        if photo.isLivePhotoCaptureSupported && !live { photo.isLivePhotoCaptureEnabled = false }
        if photo.isDepthDataDeliverySupported { photo.isDepthDataDeliveryEnabled = want }
        let matte = want && photo.isDepthDataDeliveryEnabled && photo.isPortraitEffectsMatteDeliverySupported
        if photo.isPortraitEffectsMatteDeliverySupported { photo.isPortraitEffectsMatteDeliveryEnabled = matte }
        if photo.isLivePhotoCaptureSupported && live { photo.isLivePhotoCaptureEnabled = true }
        if let c = photo.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = input?.device.position == .front && photo.isLivePhotoCaptureEnabled
        }
    }
    private func applyMode() {
        guard input != nil else { return }
        session.beginConfiguration()
        configureDepth()
        session.commitConfiguration()
        resetGuide()
    }

    func resumeAI() {
        queue.async {
            self.userZoom = false
            self.aiSteady = 0
            self.aiLast = 0
            if let d = self.input?.device { self.publish(d) }
        }
    }

    func flip() {
        guard ready && !busy else { return }
        ready = false
        queue.async {
            do { try self.configure(front: self.input?.device.position != .front) }
            catch { DispatchQueue.main.async { self.notice = "无法切换镜头" } }
            DispatchQueue.main.async { self.ready = true }
        }
    }

    // Pinch, lens buttons and the Camera Control all hand the zoom to the user.
    func zoom(_ value: CGFloat) {
        queue.async {
            guard self.pending == nil else { return }
            self.userZoom = true
            self.aiTarget = nil
            let before = self.lastZoom
            self.setZoom(value)
            if abs(before - self.lastZoom) > 0.1 { self.resetGuide() }
            if let d = self.input?.device { self.publish(d) }
        }
    }
    private func setZoom(_ value: CGFloat) {
        guard let d = input?.device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        d.videoZoomFactor = min(d.maxAvailableVideoZoomFactor, max(d.minAvailableVideoZoomFactor, value / d.displayVideoZoomFactorMultiplier))
        lastZoom = d.videoZoomFactor
    }

    func tap(_ p: CGPoint) {
        queue.async {
            guard self.pending == nil else { return }
            self.focus(p)
            self.nextFocus = CACurrentMediaTime() + 4
            self.manualUntil = self.nextFocus
        }
    }
    private func focus(_ p: CGPoint) {
        guard let d = input?.device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let sensor = CGPoint(x: p.y, y: d.position == .front ? p.x : 1 - p.x)
        lastFocus = p
        if d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.continuousAutoFocus) {
            d.focusPointOfInterest = sensor
            d.focusMode = .continuousAutoFocus
        }
        if d.isExposurePointOfInterestSupported && d.isExposureModeSupported(.continuousAutoExposure) {
            d.exposurePointOfInterest = sensor
            d.exposureMode = .continuousAutoExposure
        }
    }

    private func update(_ p: Plan, device d: AVCaptureDevice, capturedAt: Double) {
        plan = p
        previewRecipe = nil
        let now = CACurrentMediaTime()
        lastReading = capturedAt
        guard pending == nil, now > manualUntil else { publish(d); return }
        if now > nextFocus && !d.isAdjustingFocus {
            let point = p.subject?.anchor ?? CGPoint(x: 0.5, y: 0.5)
            if lastFocus.map({ hypot($0.x - point.x, $0.y - point.y) > (p.moving ? 0.05 : 0.08) }) ?? true {
                focus(point)
                nextFocus = now + (p.moving ? 0.34 : 0.95)
            }
        }
        direct(p, device: d, now: now)
        if now > nextEV && !d.isAdjustingExposure && abs(d.exposureTargetBias - p.ev) > 0.10 && (try? d.lockForConfiguration()) != nil {
            let limited = d.exposureTargetBias + min(0.28, max(-0.28, p.ev - d.exposureTargetBias))
            let ev = min(d.maxExposureTargetBias, max(d.minExposureTargetBias, limited))
            d.setExposureTargetBias(ev, completionHandler: nil)
            d.unlockForConfiguration()
            nextEV = now + 0.65
        }
        publish(d)
    }

    // AI framing: move the zoom (and with it the lens on multi-camera iPhones) toward the view the
    // framing engine wants. Changes need three agreeing readings, at least 18%, and 1.6 s apart.
    // Moving subjects only get large corrections. The final position is done by the still crop.
    private func direct(_ p: Plan, device d: AVCaptureDevice, now: Double) {
        guard settings.ai, !userZoom, !d.isRampingVideoZoom, let f = p.framing, f.zoomable else { aiSteady = 0; return }
        let m = d.displayVideoZoomFactorMultiplier
        let current = d.videoZoomFactor * m
        let low = d.minAvailableVideoZoomFactor * m
        // AI never goes past twice the longest lens (the front camera only crops).
        // Portrait stays optical so depth and detail hold up.
        let longest = stops.max() ?? 1
        let ceiling = d.position == .front ? low : (settings.mode == .portrait ? longest : longest * 2)
        let high = max(low, min(d.maxAvailableVideoZoomFactor * m, ceiling))
        let target = Framer.zoom(for: f, current: current, range: low...high, lenses: stops)
        let change = abs(log(target / current))
        guard change > log(1.18) else { aiSteady = 0; return }
        aiSteady += 1
        guard aiSteady >= 3, now - aiLast > 1.6, !p.moving || change > log(1.6),
              (try? d.lockForConfiguration()) != nil else { return }
        d.ramp(toVideoZoomFactor: target / m, withRate: 2.4)
        d.unlockForConfiguration()
        aiTarget = target / m
        aiLast = now
        aiSteady = 0
    }

    private func roll() -> Double? {
        guard let g = motion.deviceMotion?.gravity, abs(g.z) < 0.8 else { return nil }
        return atan2(g.x, -g.y)
    }

    private func publish(_ d: AVCaptureDevice) {
        let m = d.displayVideoZoomFactorMultiplier
        let steps: [CGFloat] = [0.5, 1, 2, 3, 5]
        let switches = d.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) * m }
        let stops = steps.filter { z in
            guard z >= d.minAvailableVideoZoomFactor * m, z <= d.maxAvailableVideoZoomFactor * m else { return false }
            return z <= 2 || switches.contains { abs($0 - z) < 0.05 }
        }
        let duration = d.exposureDuration.seconds
        let speed = duration.isFinite && duration > 0 ? max(1, Int((1 / duration).rounded())) : 0
        self.stops = stops
        let director: ZoomOwner = !settings.ai ? .off : (userZoom ? .user : .ai)
        let value = Meter(plan: plan, zoom: d.videoZoomFactor * m, minZoom: d.minAvailableVideoZoomFactor * m,
                          lenses: stops, iso: Int(max(0,d.iso)), speed: speed, bias: d.exposureTargetBias,
                          front: d.position == .front, flash: d.hasFlash, depth: photo.isDepthDataDeliveryEnabled,
                          liveSupported: photo.isLivePhotoCaptureSupported, liveActive: photo.isLivePhotoCaptureEnabled,
                          director: director, roll: roll())
        DispatchQueue.main.async { self.meter = value }
    }
}

extension Capture: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard requested, now >= nextFrame, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer), let d = input?.device else { return }
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        nextFrame = now + (hot ? 0.065 : 0.031)
        let image = Recipe.portrait(CIImage(cvPixelBuffer: buffer))
        let factor = min(1, 1080 / image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        if !d.isRampingVideoZoom && abs(lastZoom - d.videoZoomFactor) > 0.1 {
            // A change we did not ask for came from the Camera Control slider: the user is zooming.
            if let t = aiTarget, abs(t - d.videoZoomFactor) > 0.05 { userZoom = true }
            if aiTarget == nil && !userZoom && settings.ai && pending == nil { userZoom = true }
            aiTarget = nil
            lastZoom = d.videoZoomFactor
            resetGuide()
            publish(d)
        }
        if !reading && now > nextAnalysis {
            reading = true
            nextAnalysis = now + (hot ? 1.2 : (plan.moving ? 0.23 : 0.36))
            let token = generation, reader = guide, mode = settings.mode
            let iso = d.iso, seconds = Float(d.exposureDuration.seconds)
            // Effective offset of this frame from the device's own exposure: the bias we set plus
            // whatever is still settling. Lets the meter compute an absolute target.
            let offset = d.exposureTargetOffset
            let bias = min(2, max(-2, d.exposureTargetBias + (offset.isFinite ? offset : 0)))
            analysis.async {
                let result = autoreleasepool { try? reader.read(small, iso: iso, seconds: seconds, bias: bias, mode: mode) }
                self.queue.async {
                    self.reading = false
                    guard token == self.generation, self.requested else { return }
                    let age = CACurrentMediaTime() - now
                    self.update(age < 0.85 ? (result ?? Plan()) : Plan(), device: d, capturedAt: now)
                }
            }
        }
        guard !frameInFlight else { return }
        if previewRecipe?.tuning != settings.tuning || previewRecipe?.look != settings.look {
            previewRecipe = Recipe(choice: settings.look, plan: plan, tuning: settings.tuning)
        }
        guard let recipe = previewRecipe else { return }
        var source = small
        if settings.mode == .portrait, let person = plan.mask {
            source = Bokeh.preview(small, person: person, aperture: settings.aperture)
        }
        let display = recipe.render(source, final: false)
        if let frame = preview.createCGImage(display, from: display.extent) {
            frameInFlight = true
            DispatchQueue.main.async {
                self.finder.frame = frame
                self.queue.async { self.frameInFlight = false }
            }
        }
    }
}

extension Capture: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {
        DispatchQueue.main.async { self.fullscreen = true }
    }
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {
        DispatchQueue.main.async { self.fullscreen = false }
    }
}
extension Capture: AVCapturePhotoCaptureDelegate {
    // `busy` covers only the sensor: once the frames are in, the next shot can start while earlier
    // ones are processed in order on the processor queue (at most three waiting, to bound memory).
    func shoot() {
        guard ready && !busy && !importBusy && developing < 3 else { return }
        busy = true
        #if targetEnvironment(simulator)
        demoShoot()
        return
        #endif
        queue.async {
            guard self.session.isRunning, let d = self.input?.device else { self.failed(); return }
            let opts = self.settings
            let now = CACurrentMediaTime()
            let fresh = now - self.lastReading < 0.85
            let p = fresh ? self.plan : Plan()
            let seconds = Float(d.exposureDuration.seconds)
            let canPair = opts.bestShot && opts.mode == .photo && !opts.flash && fresh && (p.moving || !p.faces.isEmpty)
                && p.light?.dark == 0 && d.iso < 950 && seconds > 0 && seconds < 0.034
                && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
                && !ProcessInfo.processInfo.isLowPowerModeEnabled
            // A Live Photo keeps its movie as captured, so the still keeps the same frame: no crop,
            // no levelling, and a single capture.
            let live = opts.live && self.photo.isLivePhotoCaptureEnabled && !self.photo.isLivePhotoCaptureSuspended
            let info = SequenceInfo(preview: p, options: opts, mirror: d.position == .front && self.photo.connection(with: .video)?.isVideoMirrored != true, iso: d.iso,
                                    seconds: seconds, allowCrop: !live && opts.ai && fresh && !p.moving && now > self.manualUntil,
                                    roll: live ? nil : self.roll(), live: live)
            // Groups blink more: with three or more people take a third frame.
            let crowd = max(p.people, p.faces.count) >= 3
            let limit = live ? 1 : (canPair ? (crowd ? 3 : 2) : 1)
            // Slow shutter on a still scene: wait (briefly) for the hands to settle after the press.
            let steady = !p.moving && limit == 1 && !opts.flash && seconds >= 1.0 / 30
            self.whenSteady(until: steady ? now + 0.45 : now) {
                guard self.session.isRunning, let d = self.input?.device else { self.failed(); return }
                self.pending = Burst(info: info, started: CACurrentMediaTime(), limit: limit, zoom: d.videoZoomFactor)
                self.requestFrame()
            }
        }
    }

    private func whenSteady(until deadline: Double, _ go: @escaping () -> Void) {
        let spin = motion.deviceMotion.map { r -> Double in
            let v = r.rotationRate
            return (v.x * v.x + v.y * v.y + v.z * v.z).squareRoot()
        } ?? 0
        if spin < 0.045 || CACurrentMediaTime() >= deadline { go(); return }
        queue.asyncAfter(deadline: .now() + 0.016) { self.whenSteady(until: deadline, go) }
    }

    private func canContinue(_ shot: Burst) -> Bool {
        guard !shot.stopped, shot.tries < shot.limit, requested, session.isRunning, !session.isInterrupted,
              CACurrentMediaTime() - shot.started < shot.window,
              let d = input?.device, abs(shot.zoom - d.videoZoomFactor) < 0.04 else { return false }
        return ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private func requestFrame() {
        guard var shot = pending else { return }
        let spec = AVCapturePhotoSettings()
        spec.maxPhotoDimensions = photo.maxPhotoDimensions
        spec.photoQualityPrioritization = shot.info.preview.moving && shot.info.preview.light?.dark == 0 ? .balanced : .quality
        if shot.info.options.flash && photo.supportedFlashModes.contains(.auto) { spec.flashMode = .auto }
        if shot.info.live && photo.isLivePhotoCaptureEnabled {
            spec.livePhotoMovieFileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        }
        if shot.info.options.mode == .portrait && photo.isDepthDataDeliveryEnabled {
            spec.isDepthDataDeliveryEnabled = true
            spec.isPortraitEffectsMatteDeliveryEnabled = photo.isPortraitEffectsMatteDeliveryEnabled
        }
        shot.ids.append(spec.uniqueID)
        shot.outstanding.insert(spec.uniqueID)
        shot.tries += 1
        pending = shot
        photo.capturePhoto(with: spec, delegate: self)
    }

    private func failed() {
        DispatchQueue.main.async { self.busy = false; self.notice = "拍摄失败，请重试" }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let bytes = photo.fileDataRepresentation() else { return }
        let id = photo.resolvedSettings.uniqueID
        queue.async {
            guard self.pending?.outstanding.contains(id) == true else { return }
            self.pending?.frames[id] = bytes
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        queue.async {
            let file = MotionFile(outputFileURL)
            guard error == nil, self.pending?.outstanding.contains(id) == true else { return }
            self.pending?.movie = file
        }
    }

    // Shutter has fired. With responsive capture the next frame can start right away.
    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        let id = resolvedSettings.uniqueID
        queue.async {
            guard self.responsive, let shot = self.pending, shot.ids.last == id, self.canContinue(shot) else { return }
            self.requestFrame()
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = resolvedSettings.uniqueID
        queue.async {
            guard var shot = self.pending, shot.outstanding.contains(id) else { return }
            shot.outstanding.remove(id)
            if error != nil { shot.stopped = true }
            self.pending = shot
            if !self.responsive && self.canContinue(shot) {
                self.requestFrame()
                return
            }
            guard shot.outstanding.isEmpty else { return }
            self.pending = nil
            let frames = shot.ids.compactMap { shot.frames[$0] }
            guard !frames.isEmpty else { self.failed(); return }
            self.finish(frames, info: shot.info, movie: shot.movie)
        }
    }

    private func finish(_ frames: [Data], info: SequenceInfo, movie: MotionFile? = nil) {
        DispatchQueue.main.async { self.busy = false; self.developing += 1 }
        processor.async {
            let chosen = autoreleasepool { self.developer.develop(frames, info: info) }
            DispatchQueue.main.async {
                self.developing = max(0, self.developing - 1)
                self.last = chosen.photo
                self.lastOriginal = chosen.original
                self.lastMovie = movie
                self.reviewID = UUID()
                self.importFailed = false
                self.pendingImport = false
                let name: String = chosen.count == 3 ? "三张优选" : "两张优选"
                var label: String = chosen.count > 1 ? name + " · 第\(chosen.number)张" : "单张拍摄"
                if !chosen.note.isEmpty { label += " · " + chosen.note }
                if info.options.live && movie == nil { label += " · 实况不可用，已拍静态照片" }
                if chosen.blink { label += " · 可能有人闭眼" }
                if let t = chosen.taste { label += " · 审美 \(Int(((t + 1) * 50).rounded()))" }
                self.lastSelection = label
                self.saved = false
                self.saveFailed = false
                let backup = info.options.original && !chosen.fallback ? chosen.original : nil
                self.save(chosen.photo, original: backup, fallback: chosen.fallback, movie: movie, id: self.reviewID, raw: chosen.original)
            }
        }
    }

    // A photo from the library: the same analysis, AI colour, crop and aesthetics review, then shown
    // for comparison. Nothing is written until 存储, and then as a new photo beside the original.
    func importPhoto(_ data: Data, style: EditStyle = .auto, crop: Bool = true, tuning: ColourTune = ColourTune()) {
        guard !importBusy else { return }
        importBusy = true
        importFailed = false
        pendingImport = false
        editStyle = style
        trimImport = crop
        var config = Options()
        config.ai = crop
        config.tuning = tuning
        importTune = tuning
        config.mode = style == .portrait ? .portrait : .photo
        config.aperture = max(3.5, options.aperture)
        let opts = config
        developing += 1
        processor.async {
            let chosen = autoreleasepool { self.developer.edit(data, options: opts, style: style) }
            DispatchQueue.main.async {
                self.developing = max(0, self.developing - 1)
                self.last = chosen.photo
                self.lastOriginal = data
                self.lastMovie = nil
                self.reviewID = UUID()
                self.importBusy = false
                self.importFailed = chosen.fallback
                var label = chosen.fallback ? "无法处理这张照片" : "导入修图"
                if !chosen.note.isEmpty { label += " · " + chosen.note }
                if let t = chosen.taste { label += " · 审美 \(Int(((t + 1) * 50).rounded()))" }
                self.lastSelection = label
                self.saved = false
                self.saveFailed = false
                self.pendingImport = !chosen.fallback
            }
        }
    }

    func saveImport() {
        guard let last, pendingImport, !importBusy else { return }
        pendingImport = false
        save(last, original: nil, fallback: false, movie: nil, id: reviewID)
    }

    func retrySave() {
        if let last, saveFailed {
            saveFailed = false
            save(last, original: nil, fallback: false, movie: lastMovie, id: reviewID, raw: lastOriginal)
        }
    }
    private func save(_ result: Data, original: Data?, fallback: Bool, movie: MotionFile?, id: UUID, raw: Data? = nil, stillOnly: Bool = false) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    guard self.reviewID == id else { return }
                    self.saveFailed = true
                    self.notice = "未获相册权限，请点左下角导出照片"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                // The still keeps the capture's content identifier (see Developer.encode), so Photos pairs
                // it with the movie into one Live Photo.
                let main = PHAssetCreationRequest.forAsset()
                main.addResource(with: .photo, data: result, options: nil)
                if let movie {
                    main.addResource(with: .pairedVideo, fileURL: movie.url, options: nil)
                }
                if let original { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: original, options: nil) }
            }, completionHandler: { ok, _ in
                if !ok, let movie {
                    // A re-encoded HEIC can lose pairing metadata. Retry the untouched native pair.
                    if let raw, raw != result {
                        self.save(raw, original: nil, fallback: true, movie: movie, id: id)
                    } else {
                        self.save(result, original: original, fallback: fallback, movie: nil, id: id, stillOnly: true)
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard self.reviewID == id else { return }
                    if ok && stillOnly {
                        self.lastMovie = nil
                        self.lastSelection += " · 配对失败，仅保存静态照片"
                    }
                    if ok && fallback {
                        self.last = result
                        self.lastSelection = stillOnly ? "原片 · 仅静态照片" : "已回退到原片"
                    }
                    self.saved = ok
                    self.saveFailed = !ok
                    if !ok { self.notice = "保存失败，请点左下角导出照片" }
                    else if stillOnly { self.notice = "实况配对失败，已保存静态照片" }
                    else if fallback { self.notice = "调色失败，已保存原片" }
                    else { self.notice = original == nil ? "已存入照片" : "成片和原片已存入照片" }
                }
            })
        }
    }
}



#if targetEnvironment(simulator)
// The Simulator has no camera. A drawn dusk landscape runs through the same analysis, framing
// and preview pipeline so the interface can be checked; CI screenshots it (screens.yml).
extension Capture {
    private static let demoScene: CIImage = {
        let w = 810, h = 1080
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return CIImage.empty() }
        c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)   // draw top-down
        let W = CGFloat(w), H = CGFloat(h), horizon = H * 0.47, shore = H * 0.62
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, 1])! }
        if let sky = CGGradient(colorsSpace: space, colors: [rgb(0.36, 0.50, 0.70), rgb(0.72, 0.66, 0.70), rgb(0.98, 0.80, 0.62)] as CFArray,
                                locations: [0, 0.6, 1]) {
            c.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: horizon), options: [])
        }
        if let sun = CGGradient(colorsSpace: space, colors: [rgb(1, 0.88, 0.7), CGColor(colorSpace: space, components: [1, 0.7, 0.5, 0])!] as CFArray,
                                locations: [0, 1]) {
            c.drawRadialGradient(sun, startCenter: CGPoint(x: W * 0.64, y: horizon - 40), startRadius: 0,
                                 endCenter: CGPoint(x: W * 0.64, y: horizon - 40), endRadius: 210, options: [])
        }
        func ridge(_ base: CGFloat, _ amp: CGFloat, _ f: CGFloat, _ color: CGColor, bottom: CGFloat) {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: bottom))
            for x in stride(from: CGFloat(0), through: W, by: 4) {
                let y = base - amp * (0.6 * sin(x * f) + 0.3 * sin(x * f * 2.7 + 1.3) + 0.1 * sin(x * f * 7.1))
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: W, y: bottom)); path.closeSubpath()
            c.addPath(path); c.setFillColor(color); c.fillPath()
        }
        ridge(horizon - 30, 70, 0.006, rgb(0.55, 0.52, 0.60), bottom: horizon + 2)
        ridge(horizon - 4, 46, 0.011, rgb(0.36, 0.34, 0.40), bottom: horizon + 2)
        // Still water: the sky and ridges mirrored and darkened.
        if let top = c.makeImage()?.cropping(to: CGRect(x: 0, y: 0, width: w, height: Int(horizon))) {
            c.saveGState()
            c.translateBy(x: 0, y: horizon * 2); c.scaleBy(x: 1, y: -1)
            c.setAlpha(0.72)
            c.draw(top, in: CGRect(x: 0, y: 0, width: W, height: horizon))
            c.restoreGState()
            c.setFillColor(CGColor(colorSpace: space, components: [0.10, 0.16, 0.24, 0.25])!)
            c.fill(CGRect(x: 0, y: horizon, width: W, height: shore - horizon + 200))
        }
        ridge(shore + 30, 22, 0.009, rgb(0.27, 0.29, 0.24), bottom: H)
        c.setStrokeColor(rgb(0.36, 0.38, 0.30)); c.setLineWidth(2)
        for i in 0..<60 {
            let x = CGFloat(i) * W / 60 + CGFloat((i * 37) % 11)
            c.move(to: CGPoint(x: x, y: H)); c.addLine(to: CGPoint(x: x + CGFloat(i % 5) - 2, y: H - 60 - CGFloat((i * 53) % 90)))
        }
        c.strokePath()
        guard let image = c.makeImage() else { return CIImage.empty() }
        return CIImage(cgImage: image)
    }()

    // Shutter in the Simulator: the drawn scene goes through the real development and save path.
    func demoShoot() {
        queue.async {
            let opts = self.settings
            let info = SequenceInfo(preview: self.plan, options: opts, mirror: false, iso: 50, seconds: 1.0 / 250,
                                    allowCrop: opts.ai, roll: 0.03, live: false)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let jpeg = self.preview.jpegRepresentation(of: Capture.demoScene, colorSpace: space, options: [:]) else {
                self.failed(); return
            }
            self.queue.asyncAfter(deadline: .now() + 0.25) { self.finish([jpeg], info: info) }
        }
    }

    // Import in the Simulator: the drawn scene stands in for a library photo.
    func demoImport() {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = preview.jpegRepresentation(of: Capture.demoScene, colorSpace: space, options: [:]) else { return }
        importPhoto(jpeg)
    }

    func startDemo() {
        DispatchQueue.main.async { self.problem = nil; self.ready = true }
        demoTick()
    }

    private func demoTick() {
        guard requested else { return }
        let frame = Capture.demoScene
        if let p = try? guide.read(frame, iso: 50, seconds: 1.0 / 250, mode: settings.mode) {
            plan = p
            let director: ZoomOwner = settings.ai ? .ai : .off
            let value = Meter(plan: p, zoom: 1, minZoom: 0.5, lenses: [0.5, 1, 2, 5], iso: 50, speed: 250,
                              bias: p.ev, front: false, flash: true, depth: false, director: director, roll: 0.004)
            DispatchQueue.main.async { self.meter = value }
        }
        if previewRecipe?.tuning != settings.tuning || previewRecipe?.look != settings.look || previewRecipe == nil {
            previewRecipe = Recipe(choice: settings.look, plan: plan, tuning: settings.tuning)
        }
        if let recipe = previewRecipe {
            let display = recipe.render(frame, final: false)
            if let image = preview.createCGImage(display, from: display.extent) {
                DispatchQueue.main.async { self.finder.frame = image }
            }
        }
        queue.asyncAfter(deadline: .now() + 0.5) { self.demoTick() }
    }
}
#endif
