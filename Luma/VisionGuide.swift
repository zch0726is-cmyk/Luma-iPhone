import Foundation
import Vision
import CoreImage

final class VisionGuide {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var tags = ""
    // The portable horizon detector reuses a large scratch grid across calls.
    private static let meterLock = NSLock()
    private var tick = 0
    private var stabilizer = Stabilizer()
    private func screen(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    private var previous: [UInt8]?
    private var lastAnchor: CGPoint?

    // bias: EV offset the live frame was exposed with relative to the device's auto exposure.
    func read(_ frame: CIImage, iso: Float = 0, seconds: Float = 0, bias: Float = 0, still: Bool = false,
              mode: Mode = .photo) throws -> Plan {
        // Stills are analysed larger so eye landmarks and edge detail are measurable on small faces.
        let scale = min(1, (still ? 1600 : 640) / max(frame.extent.width, frame.extent.height))
        let small = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = context.createCGImage(small, from: small.extent) else { throw Failure.noFrame }
        var r = Reading()
        r.mode = mode
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let faces = VNDetectFaceRectanglesRequest()
        let body = VNDetectHumanBodyPoseRequest()
        let classify = VNClassifyImageRequest()
        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        try handler.perform([faces])
        try? handler.perform([body])
        let boxes = (faces.results ?? []).filter { $0.confidence > 0.5 }.map { screen($0.boundingBox) }.sorted { $0.width > $1.width }
        r.faces = boxes
        if still && !boxes.isEmpty {
            let confident = (faces.results ?? []).filter { $0.confidence > 0.5 }
            let quality = VNDetectFaceCaptureQualityRequest()
            quality.inputFaceObservations = confident
            try? handler.perform([quality])
            let values: [Float] = (quality.results ?? []).compactMap { $0.faceCaptureQuality }
            if values.count == boxes.count, let lowest = values.min() {
                r.quality = 0.6 * values.reduce(Float(0), +) / Float(values.count) + 0.4 * lowest
            }
            let marks = VNDetectFaceLandmarksRequest()
            marks.inputFaceObservations = confident
            try? handler.perform([marks])
            r.eyes = eyeOpenness(marks.results ?? [], width: CGFloat(image.width), height: CGFloat(image.height))
        }
        let poses = (body.results ?? []).filter { $0.confidence > 0.25 }
        r.people = max(boxes.count, poses.count)
        if tick % 5 == 0 || (r.people == 0 && tags.isEmpty) {
            try? handler.perform([classify])
            tags = (classify.results ?? []).prefix(12).filter { $0.confidence > 0.15 }.map { $0.identifier }.joined(separator: " ").lowercased()
        }
        tick += 1
        r.labels = tags
        if let first = boxes.first {
            let face = boxes.filter { $0.width >= first.width * 0.73 }.min {
                abs($0.midX - 0.5) < abs($1.midX - 0.5)
            } ?? first
            r.subject = Subject(box: face, face: true)
        }
        if r.people == 1, let pose = poses.first, let points = try? pose.recognizedPoints(.all) {
            func point(_ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                guard let p = points[name], p.confidence > 0.35 else { return nil }
                return CGPoint(x: p.location.x, y: 1 - p.location.y)
            }
            let joints = points.keys.compactMap { point($0) }
            if joints.count >= 4 {
                let box = joints.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: CGSize(width: 0.001, height: 0.001))) }
                var s = r.subject ?? Subject(box: box, face: false)
                s.keep = box
                s.feet = point(.leftAnkle) != nil && point(.rightAnkle) != nil
                if let a = point(.leftShoulder), let b = point(.rightShoulder) {
                    s.tilted = abs(a.y - b.y) > max(0.05, abs(a.x - b.x) * 0.28)
                }
                if let a = point(.leftWrist), let b = point(.rightWrist), let hip = point(.root) {
                    s.armsDown = min(a.y, b.y) > hip.y
                }
                r.subject = s
            }
        } else if r.people == 0 {
            try? handler.perform([saliency])
            if let rect = saliency.results?.first?.salientObjects?.first?.boundingBox, rect.width * rect.height > 0.014 {
                r.subject = Subject(box: screen(rect), face: false)
            }
        }
        let factor = (still ? 512.0 : 192.0) / Double(max(image.width, image.height))
        let w = max(24, Int((Double(image.width) * factor).rounded()))
        let h = max(24, Int((Double(image.height) * factor).rounded()))
        var pixels = [UInt8](repeating: 0, count: w*h*4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                        bytesPerRow: w*4, space: space,
                        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            bitmap.interpolationQuality = .high
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
            return true
        }
        guard drawn else { throw Failure.noFrame }
        // Median of the central face region limits the influence of hair and background.
        r.faceLevels = boxes.prefix(8).map { box in
            let area = box.insetBy(dx: box.width * 0.24, dy: box.height * 0.23)
            let x0 = max(0, Int(area.minX * CGFloat(w))), x1 = min(w, Int(ceil(area.maxX * CGFloat(w))))
            let y0 = max(0, Int(area.minY * CGFloat(h))), y1 = min(h, Int(ceil(area.maxY * CGFloat(h))))
            guard x1 > x0, y1 > y0 else { return 0.5 }
            var levels: [Int] = []
            for j in y0..<y1 {
                for i in x0..<x1 {
                    let k = (j*w+i)*4
                    let luma = 54*Int(pixels[k]) + 183*Int(pixels[k+1]) + 19*Int(pixels[k+2])
                    levels.append(luma >> 8)
                }
            }
            levels.sort()
            return Float(levels[levels.count/2])/255
        }
        let areas = boxes.isEmpty ? [r.subject?.box].compactMap { $0 } : boxes
        let regions = areas.prefix(8).map {
            LMRegion(x: Float($0.minX), y: Float($0.minY), w: Float($0.width), h: Float($0.height))
        }
        var motion: Float = 0
        if !still, let old = previous, old.count == pixels.count {
            motion = lmMotion(pixels, old, Int32(w*h))
            if let a = lastAnchor, let b = r.subject?.anchor {
                motion = max(motion, min(1, Float(hypot(a.x-b.x, a.y-b.y)) * 9))
            }
        }
        if still {
            r.sharp = sharpness(image, boxes: areas)
            r.aesthetic = VisionGuide.aesthetic(handler)
        }
        if !still && mode == .portrait && r.people > 0 {
            let person = VNGeneratePersonSegmentationRequest()
            person.qualityLevel = .balanced
            person.outputPixelFormat = kCVPixelFormatType_OneComponent8
            if (try? handler.perform([person])) != nil, let buffer = person.results?.first?.pixelBuffer {
                let mask = CIImage(cvPixelBuffer: buffer)
                r.mask = context.createCGImage(mask, from: mask.extent)
            }
        }
        previous = pixels
        lastAnchor = r.subject?.anchor
        Self.meterLock.lock()
        var stats = lmMeasure(pixels, Int32(w), Int32(h), regions, Int32(regions.count),
                              boxes.isEmpty ? 0 : 1, iso, seconds, motion, still ? 0 : bias)
        Self.meterLock.unlock()
        // On-device scene labels cover what pixel statistics cannot tell apart reliably:
        // warm light versus warm objects, and haze (see Tests/bench/README.md).
        if ["sunset", "sunrise", "dusk", "twilight"].contains(where: { tags.contains($0) }) { stats.golden = max(stats.golden, 1) }
        if ["fog", "haze", "mist", "smog"].contains(where: { tags.contains($0) }) { stats.haze = 1 }
        if tags.contains("snow") { stats.snow = max(stats.snow, 0.8) }
        // The five-way network is a specialist. Require outdoor evidence; prefer a specific
        // Vision label to colour statistics. In particular, a white wall isn't snow.
        let words = Set(tags.split { !$0.isLetter }.map(String.init))
        func has(_ values: [String]) -> Bool { !words.isDisjoint(with: values) }
        let outdoors = has(["outdoor","outdoors","landscape","sky","nature","scenery","valley","coast","field","horizon","sun","cloud","clouds"])
        if r.people > 0 || has(["food","dish","meal","indoor","indoors","interior","room","document","screen"]) {
            stats.scenery = 0
            if r.people == 0 { stats.horizonConfidence = 0; stats.mirror = 0 }
        } else if has(["sunset","sunrise","dusk","twilight"]) { stats.scenery = 1 }
        else if has(["snow","snowy","glacier","iceberg"]) { stats.scenery = 2 }
        else if has(["lake","ocean","river","coastline","waterfall","beach","sea","seashore"]) { stats.scenery = 4 }
        else if has(["forest","woods","woodland","meadow","grassland"]) { stats.scenery = 3 }
        else if has(["mountain","mountains","canyon","desert","cliff","ridge"]) { stats.scenery = 5 }
        else if !outdoors || has(["building","city","street","architecture"]) { stats.scenery = 0 }
        if stats.scenery > 0 {
            stats.detailTarget = lmLayoutTarget(stats.scenery)
            if stats.scenery == 1 { stats.golden = max(0.86, stats.golden) }
            if stats.scenery == 2 { stats.snow = max(0.76, stats.snow) }
        }
        r.photometry = stats
        r.light = Double(stats.mean)
        r.highlights = Double(stats.nearWhite)
        r.warm = stats.warmth > 0.09
        return stabilizer.feed(r)
    }

    // Apple's on-device aesthetics model (Vision, iOS 18+): blur, exposure, colour balance,
    // composition and subject in one score from -1 to 1. Utility shots count as neutral at best.
    static func aesthetic(_ handler: VNImageRequestHandler) -> Float? {
        let taste = VNCalculateImageAestheticsScoresRequest()
        guard (try? handler.perform([taste])) != nil, let o = taste.results?.first else { return nil }
        return o.isUtility ? min(o.overallScore, 0) : o.overallScore
    }
    static func aesthetic(_ image: CGImage) -> Float? {
        aesthetic(VNImageRequestHandler(cgImage: image, options: [:]))
    }

    // Eye contour height over width in pixels: about 0.3 open, under 0.12 closed.
    // Returns the lowest openness among faces large enough to judge, so one blink counts.
    private func eyeOpenness(_ faces: [VNFaceObservation], width: CGFloat, height: CGFloat) -> Float? {
        var lowest: Float?
        for face in faces {
            let box = face.boundingBox
            guard box.width * width >= 56, let marks = face.landmarks else { continue }
            if let yaw = face.yaw?.doubleValue, abs(yaw) > 0.6 { continue }
            var sum: CGFloat = 0, count: CGFloat = 0
            for eye in [marks.leftEye, marks.rightEye].compactMap({ $0 }) {
                let points = eye.normalizedPoints
                guard points.count >= 6 else { continue }
                let xs = points.map { $0.x }, ys = points.map { $0.y }
                guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { continue }
                let w = (x1 - x0) * box.width * width, h = (y1 - y0) * box.height * height
                guard w >= 8 else { continue }
                sum += h / w
                count += 1
            }
            guard count > 0 else { continue }
            let open = Float(min(1, max(0, (sum / count - 0.12) / 0.14)))
            lowest = min(lowest ?? 1, open)
        }
        return lowest
    }

    // Full-resolution edge crispness of the faces (or the subject). The softest face decides.
    private func sharpness(_ image: CGImage, boxes: [CGRect]) -> Float? {
        let size = CGSize(width: image.width, height: image.height)
        let bounds = CGRect(origin: .zero, size: size)
        var values: [Float] = []
        for box in boxes.prefix(3) {
            let r = box.insetBy(dx: -box.width * 0.08, dy: -box.height * 0.08)
            let rect = CGRect(x: r.minX * size.width, y: r.minY * size.height,
                              width: r.width * size.width, height: r.height * size.height).integral.intersection(bounds)
            guard rect.width >= 24, rect.height >= 24, let crop = image.cropping(to: rect) else { continue }
            let factor = min(1, 288 / rect.width)
            let w = max(8, Int(rect.width * factor)), h = max(8, Int(rect.height * factor))
            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let bitmap = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: space,
                            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                bitmap.interpolationQuality = .medium
                bitmap.draw(crop, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
                return true
            }
            guard drawn else { continue }
            let value = lmSharp(pixels, Int32(w), Int32(h))
            if value >= 0 { values.append(value) }
        }
        return values.min()
    }
}
enum Failure: Error { case noFrame, noDevice, configuration }
