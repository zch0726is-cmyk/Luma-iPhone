import CoreImage
import ImageIO
import UIKit

struct Recipe {
    let look: Look
    let crop: CGRect
    let grain: Bool
    let boxes: [CGRect]
    let size: Int
    let baseCube: Data?
    let localCube: Data?

    static func context() -> CIContext {
        CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    }

    init(choice: Look, plan: Plan, trim: CGRect? = nil, grain: Bool = false, final: Bool = false) {
        let resolved = choice == .auto ? plan.look : choice
        look = choice
        crop = trim ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let selected = Array(plan.faces.prefix(8))
        boxes = selected
        let dimension = final ? 33 : 17
        size = dimension
        let style: Int32
        switch resolved {
        case .amber: style = 1
        case .tide: style = 2
        case .neon: style = 3
        case .mono: style = 4
        default: style = 0
        }
        var stats = plan.light ?? LMLight()
        if choice != .auto { stats.strength = 1 }
        self.grain = grain && style != 0 && stats.dark == 0 && stats.strength > 0.46
        func table(_ amount: Float) -> Data {
            var floats = [Float](repeating: 0, count: 4*dimension*dimension*dimension)
            lmCube(stats, style, amount, Int32(dimension), &floats)
            return floats.withUnsafeBytes { Data($0) }
        }
        baseCube = choice == .clear ? nil : table(0)
        localCube = choice != .clear && !selected.isEmpty && stats.fill > 0.012 ? table(1) : nil
    }

    private func mapped(_ image: CIImage, _ table: Data) -> CIImage {
        image.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": size, "inputCubeData": table])
    }
    // Both video and still frames arrive upright. Normalize any sensor overscan to 3:4.
    static func portrait(_ image: CIImage) -> CIImage {
        let e = image.extent
        let w = floor(min(e.width, e.height * 0.75) / 3) * 3
        let h = w * 4 / 3
        let rect = CGRect(x: floor(e.midX - w/2), y: floor(e.midY - h/2), width: w, height: h)
        return image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    func render(_ image: CIImage, final: Bool) -> CIImage {
        let e = image.extent
        let rect = CGRect(x: crop.minX * e.width, y: (1 - crop.maxY) * e.height,
                          width: crop.width * e.width, height: crop.height * e.height).integral.intersection(e)
        let base = image.cropped(to: rect)
        guard let baseCube else { return base }
        var output = mapped(base, baseCube)
        if let localCube {
            var mask: CIImage?
            for box in boxes {
                let center = CIVector(x: box.midX * e.width, y: (1-box.midY) * e.height)
                let radius = max(box.width * e.width, box.height * e.height)
                guard radius > 2, let spot = CIFilter(name: "CIRadialGradient", parameters: [
                    "inputCenter": center, "inputRadius0": 0.27*radius, "inputRadius1": 0.95*radius,
                    "inputColor0": CIColor.white, "inputColor1": CIColor.black
                ])?.outputImage?.cropped(to: rect) else { continue }
                if let prior = mask {
                    mask = spot.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: prior])
                } else { mask = spot }
            }
            if let mask {
                output = mapped(base, localCube).applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputMaskImageKey: mask, kCIInputBackgroundImageKey: output
                ])
            }
        }
        if final && grain, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let v = CIVector(x: 0.012, y: 0.012, z: 0.012, w: 0)
            let layer = noise.cropped(to: rect).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v, "inputGVector": v, "inputBVector": v,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0.036)
            ])
            output = layer.composited(over: output)
        }
        return output.cropped(to: rect)
    }
}

struct SequenceInfo {
    let preview: Plan
    let options: Options
    let mirror: Bool
    let iso: Float
    let seconds: Float
    let allowCrop: Bool
}

struct Developed {
    let photo: Data
    let original: Data
    let number: Int
    let count: Int
    let fallback: Bool
    let blink: Bool
}

final class Developer {
    private let context = Recipe.context()
    private let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
    private struct Candidate {
        let number: Int
        let bytes: Data
        let image: CIImage
        let plan: Plan?
    }
    private func matches(_ a: Plan, _ b: Plan) -> Bool {
        guard a.people == b.people, a.faces.count == b.faces.count else { return false }
        if a.faces.isEmpty {
            guard let x = a.subject?.anchor, let y = b.subject?.anchor else { return false }
            return hypot(x.x-y.x,x.y-y.y) < 0.16
        }
        var pool = b.faces
        for face in a.faces {
            func distance(_ other: CGRect) -> CGFloat { hypot(face.midX-other.midX,face.midY-other.midY) }
            guard let i = pool.indices.min(by: { distance(pool[$0]) < distance(pool[$1]) }),
                  distance(pool[i]) < max(0.10,face.width*0.72),
                  abs(pool[i].width-face.width) < face.width*0.45 else { return false }
            pool.remove(at: i)
        }
        return true
    }

    // Frames that lost someone seen in the viewfinder drop out first. The rest must show the same
    // layout as the earliest complete frame; among them, eyes open and crisp edges win.
    // A later frame has to beat the current pick clearly, so ties keep the earlier moment.
    private func best(_ list: [Candidate], preview: Plan) -> Candidate {
        let first = list[0]
        guard list.count > 1 else { return first }
        let complete = list.filter { c in
            guard let p = c.plan, p.light != nil else { return false }
            return preview.faces.isEmpty || p.faces.count >= preview.faces.count
        }
        guard let anchor = complete.first, let reference = anchor.plan else { return first }
        let pool = complete.filter { c in
            guard let p = c.plan else { return false }
            return c.number == anchor.number || matches(reference, p)
        }
        guard pool.count > 1 else { return anchor }
        let plans = pool.compactMap { $0.plan }
        let quality = plans.allSatisfy { $0.quality != nil }
        let eyes = plans.allSatisfy { $0.eyes != nil }
        let sharp = plans.allSatisfy { $0.sharp != nil }
        func score(_ c: Candidate) -> Float {
            guard let p = c.plan, let light = p.light else { return -9 }
            return lmScore(light, quality ? (p.quality ?? -1) : -1, eyes ? (p.eyes ?? -1) : -1,
                           sharp ? (p.sharp ?? -1) : -1, 0)
        }
        var winner = pool[0], top = score(pool[0])
        for c in pool.dropFirst() {
            let value = score(c)
            if value > top + 0.025 { winner = c; top = value }
        }
        return winner
    }

    func develop(_ frames: [Data], info: SequenceInfo) -> Developed {
        precondition(!frames.isEmpty)
        let candidates: [Candidate] = frames.enumerated().compactMap { index, bytes in
            guard var input = CIImage(data: bytes, options: [.applyOrientationProperty: true]) else { return nil }
            if info.mirror { input = input.oriented(.upMirrored) }
            let upright = Recipe.portrait(input)
            let exif = input.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue
            let duration = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue
            let analysis = autoreleasepool {
                try? VisionGuide().read(upright, iso: iso ?? info.iso, seconds: duration ?? info.seconds, bias: 0, still: true)
            }
            return Candidate(number: index+1, bytes: bytes, image: upright, plan: analysis)
        }
        guard !candidates.isEmpty else {
            return Developed(photo: frames[0], original: frames[0], number: 1, count: frames.count, fallback: true, blink: false)
        }
        let chosen = best(candidates, preview: info.preview)
        var trim = unit
        if info.allowCrop, let still = chosen.plan, matches(info.preview,still),
           still.people < 2, info.preview.crop.width < 1,
           abs(still.crop.midX - info.preview.crop.midX) < 0.035,
           abs(still.crop.midY - info.preview.crop.midY) < 0.035 {
            trim = still.crop
        }
        var plan = chosen.plan ?? Plan()
        if chosen.plan == nil { plan.look = info.preview.look }
        let recipe = Recipe(choice: info.options.look, plan: plan, trim: trim, grain: info.options.grain, final: true)
        let photo = recipe.render(chosen.image, final: true)
        let result = context.jpegRepresentation(of: photo, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.96
        ])
        return Developed(photo: result ?? chosen.bytes, original: chosen.bytes, number: chosen.number,
                         count: frames.count, fallback: result == nil, blink: (chosen.plan?.eyes ?? 1) < 0.3)
    }
}
