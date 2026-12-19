import AVFoundation
import Combine
import CoreImage
import UIKit
import Photos

struct Options {
    var bestShot = true
    var look = Look.auto
    var crop = true
    var grain = true
    var original = false
    var flash = false
}

struct Meter {
    var plan = Plan()
    var zoom: CGFloat = 1
    var lenses: [CGFloat] = [1]
    var iso = 0
    var speed = 0
    var bias: Float = 0
    var front = false
    var flash = false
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
    @Published var problem: String?
    @Published var notice: String?
    @Published var options = Options() {
        didSet { let value = options; queue.async { self.settings = value } }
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
        var id: Int64 = -1
        var frames = [Data]()
        var tries = 0
    }
    private var pending: Burst?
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
                if self.session.isRunning { self.session.stopRunning() }
                self.resetGuide()
                return
            }
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { _ in self.queue.async { self.start() } }
            } else { self.start() }
        }
    }

    private func start() {
        guard requested else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            report("请在系统设置中允许「映光」使用相机")
            return
        }
        do {
            if input == nil { try configure(front: false) }
            if !session.isRunning { session.startRunning() }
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
        let types: [AVCaptureDevice.DeviceType] = front ? [.builtInWideAngleCamera, .builtInTrueDepthCamera] :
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
                c.isVideoMirrored = front && output === video
            }
        }
        if session.supportsControls {
            session.setControlsDelegate(self, queue: queue)
            for control in session.controls { session.removeControl(control) }
            let slider = AVCaptureSystemZoomSlider(device: d)
            if session.canAddControl(slider) { session.addControl(slider) }
        }
        resetGuide()
        setZoom(1)
        if (try? d.lockForConfiguration()) != nil {
            defer { d.unlockForConfiguration() }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        }
        publish(d)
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

    func zoom(_ value: CGFloat) { queue.async { if self.pending == nil { self.setZoom(value) } } }
    private func setZoom(_ value: CGFloat) {
        guard let d = input?.device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        d.videoZoomFactor = min(d.maxAvailableVideoZoomFactor, max(d.minAvailableVideoZoomFactor, value / d.displayVideoZoomFactorMultiplier))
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
        if now > nextEV && !d.isAdjustingExposure && abs(d.exposureTargetBias - p.ev) > 0.10 && (try? d.lockForConfiguration()) != nil {
            let limited = d.exposureTargetBias + min(0.28, max(-0.28, p.ev - d.exposureTargetBias))
            let ev = min(d.maxExposureTargetBias, max(d.minExposureTargetBias, limited))
            d.setExposureTargetBias(ev, completionHandler: nil)
            d.unlockForConfiguration()
            nextEV = now + 0.65
        }
        publish(d)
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
        let value = Meter(plan: plan, zoom: d.videoZoomFactor * m, lenses: stops, iso: Int(max(0,d.iso)),
                          speed: speed, bias: d.exposureTargetBias, front: d.position == .front, flash: d.hasFlash)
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
        if abs(lastZoom - d.videoZoomFactor) > 0.1 {
            lastZoom = d.videoZoomFactor
            resetGuide()
            publish(d)
        }
        if !reading && now > nextAnalysis {
            reading = true
            nextAnalysis = now + (hot ? 1.2 : (plan.moving ? 0.23 : 0.36))
            let token = generation, reader = guide
            let iso = d.iso, seconds = Float(d.exposureDuration.seconds)
            analysis.async {
                let result = autoreleasepool { try? reader.read(small, iso: iso, seconds: seconds) }
                self.queue.async {
                    self.reading = false
                    guard token == self.generation, self.requested else { return }
                    let age = CACurrentMediaTime() - now
                    self.update(age < 0.85 ? (result ?? Plan()) : Plan(), device: d, capturedAt: now)
                }
            }
        }
        guard !frameInFlight else { return }
        if previewRecipe?.look != settings.look {
            previewRecipe = Recipe(choice: settings.look, plan: plan)
        }
        guard let recipe = previewRecipe else { return }
        let display = recipe.render(small, final: false)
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
    func shoot() {
        guard ready && !busy else { return }
        busy = true
        queue.async {
            guard self.session.isRunning, let d = self.input?.device else { self.failed(); return }
            let opts = self.settings
            let now = CACurrentMediaTime()
            let fresh = now - self.lastReading < 0.85
            let p = fresh ? self.plan : Plan()
            let seconds = Float(d.exposureDuration.seconds)
            let canPair = opts.bestShot && !opts.flash && fresh && (p.moving || !p.faces.isEmpty)
                && p.light?.dark == 0 && d.iso < 950 && seconds > 0 && seconds < 0.034
                && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
                && !ProcessInfo.processInfo.isLowPowerModeEnabled
            let info = SequenceInfo(preview: p, options: opts, mirror: d.position == .front, iso: d.iso,
                                    seconds: seconds, allowCrop: opts.crop && fresh && !p.moving && now > self.manualUntil)
            self.pending = Burst(info: info, started: now, limit: canPair ? 2 : 1, zoom: d.videoZoomFactor)
            self.requestFrame()
        }
    }

    private func requestFrame() {
        guard var shot = pending else { return }
        let spec = AVCapturePhotoSettings()
        spec.maxPhotoDimensions = photo.maxPhotoDimensions
        spec.photoQualityPrioritization = shot.info.preview.moving && shot.info.preview.light?.dark == 0 ? .balanced : .quality
        if shot.info.options.flash && photo.supportedFlashModes.contains(.auto) { spec.flashMode = .auto }
        shot.id = spec.uniqueID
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
            guard self.pending?.id == id else { return }
            self.pending?.frames.append(bytes)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = resolvedSettings.uniqueID
        queue.async {
            guard let shot = self.pending, shot.id == id else { return }
            if error == nil, shot.tries < shot.limit, self.requested, self.session.isRunning,
               !self.session.isInterrupted, CACurrentMediaTime() - shot.started < 0.85,
               let d = self.input?.device, abs(shot.zoom - d.videoZoomFactor) < 0.04,
               ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue {
                self.requestFrame()
                return
            }
            self.pending = nil
            guard !shot.frames.isEmpty else { self.failed(); return }
            self.processor.async {
                let chosen = autoreleasepool { self.developer.develop(shot.frames, info: shot.info) }
                DispatchQueue.main.async {
                    self.last = chosen.photo
                    self.lastSelection = chosen.count == 2 ? "两张优选 · 第\(chosen.number)张" : "单张拍摄"
                    self.saved = false
                    let backup = shot.info.options.original && !chosen.fallback ? chosen.original : nil
                    self.save(chosen.photo, original: backup, fallback: chosen.fallback)
                }
            }
        }
    }
    func retrySave() {
        if let last, !busy && !saved { busy = true; save(last, original: nil, fallback: false) }
    }
    private func save(_ result: Data, original: Data?, fallback: Bool) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.busy = false
                    self.notice = "未获相册权限，请点左下角导出照片"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let files: [Data?] = [result, original]
                for bytes in files.compactMap({ $0 }) {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: nil)
                }
            }, completionHandler: { ok, _ in
                DispatchQueue.main.async {
                    self.busy = false
                    self.saved = ok
                    if !ok { self.notice = "保存失败，请点左下角导出照片" }
                    else if fallback { self.notice = "调色失败，已保存原片" }
                    else { self.notice = original == nil ? "已存入照片" : "成片和原片已存入照片" }
                }
            })
        }
    }
}

