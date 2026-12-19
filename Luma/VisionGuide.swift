import Vision
import CoreImage

final class VisionGuide {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var tags = ""
    private var tick = 0
    private var stabilizer = Stabilizer()
    private func screen(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    private var previous: [UInt8]?
    private var lastAnchor: CGPoint?

    func read(_ frame: CIImage, iso: Float = 0, seconds: Float = 0, still: Bool = false) throws -> Plan {
        let scale = min(1, 640 / frame.extent.height)
        let small = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = context.createCGImage(small, from: small.extent) else { throw Failure.noFrame }
        var r = Reading()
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
            let quality = VNDetectFaceCaptureQualityRequest()
            quality.inputFaceObservations = (faces.results ?? []).filter { $0.confidence > 0.5 }
            try? handler.perform([quality])
            let values: [Float] = (quality.results ?? []).compactMap { $0.faceCaptureQuality }
            if values.count == boxes.count, let lowest = values.min() {
                r.quality = 0.6 * values.reduce(Float(0), +) / Float(values.count) + 0.4 * lowest
            }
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
        let w = still ? 384 : 144, h = w * 4 / 3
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
        previous = pixels
        lastAnchor = r.subject?.anchor
        let stats = lmMeasure(pixels, Int32(w), Int32(h), regions, Int32(regions.count),
                              boxes.isEmpty ? 0 : 1, iso, seconds, motion)
        r.photometry = stats
        r.light = Double(stats.mean)
        r.highlights = Double(stats.nearWhite)
        r.warm = stats.warmth > 0.09
        return stabilizer.feed(r)
    }
}
enum Failure: Error { case noFrame, noDevice, configuration }
