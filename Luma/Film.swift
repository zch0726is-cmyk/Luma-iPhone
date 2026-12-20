import CoreImage
import ImageIO
import UIKit
import Vision

struct ColourTune: Equatable {
    var mix: Double = 1
    var warmth: Double = 0
    var tint: Double = 0
}

struct Recipe {
    let tuning: ColourTune
    let look: Look
    let crop: CGRect
    let grain: Bool
    let boxes: [CGRect]
    let faceMix: [CGFloat]
    let size: Int
    let baseCube: Data?
    let localCube: Data?
    // Landscape "graduated ND": darken a bright sky above a confident sky line, in EV (negative).
    let sky: (line: CGFloat, ev: Float)?

    static func context() -> CIContext {
        CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    }

    init(choice: Look, plan: Plan, trim: CGRect? = nil, grain: Bool = false, final: Bool = false, tuning: ColourTune = ColourTune()) {
        self.tuning = tuning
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
        self.grain = grain && style != 4 && stats.dark == 0 && stats.strength > 0.46
        func table(_ amount: Float) -> Data {
            var floats = [Float](repeating: 0, count: 4*dimension*dimension*dimension)
            lmCube(stats, style, amount, Int32(dimension), &floats)
            return floats.withUnsafeBytes { Data($0) }
        }
        // A bright sky over a clear sky line gets what landscape photographers use a graduated
        // neutral-density filter for: up to -0.45 EV above the line, feathered, ground untouched.
        if choice != .clear, let m = plan.light, m.dark == 0, plan.faces.isEmpty, m.horizonConfidence > 0.55,
           m.horizon > 0.08, m.horizon < 0.8, m.snow < 0.5 {
            let bright = min(1, max(0, (m.nearWhite - 0.02) / 0.12))
            sky = bright > 0.05 ? (CGFloat(m.horizon), -0.45 * bright) : nil
        } else { sky = nil }
        let baseline = stats.fill
        let amounts: [Float] = selected.indices.map { index in
            guard plan.faceLevels.indices.contains(index) else { return baseline }
            let y = plan.faceLevels[index]
            let backlight = max(0, min(1, (stats.mean - y) * 4))
            let ceiling: Float = stats.dark != 0 ? 0.08 : 0.16
            let lift = min(ceiling, max(0, 0.44 - y) * (0.32 + 0.30 * backlight))
            return min(0.20, lift + baseline * 0.20 * max(0, min(1, (0.50 - y) * 8)))
        }
        let peak = amounts.max() ?? 0
        stats.fill = peak
        faceMix = amounts.map { CGFloat($0 / max(peak, 0.001)) }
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

    // Rotate about the centre and keep the largest upright rectangle of the same aspect.
    static func level(_ image: CIImage, angle: CGFloat) -> CIImage {
        let e = image.extent
        let c = abs(cos(angle)), s = abs(sin(angle))
        let k = min(e.width / (e.width * c + e.height * s), e.height / (e.width * s + e.height * c))
        let turn = CGAffineTransform(translationX: e.midX, y: e.midY).rotated(by: angle).translatedBy(x: -e.midX, y: -e.midY)
        let w = floor(e.width * k / 3) * 3, h = w * e.height / e.width
        let rect = CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h).integral
        return image.clampedToExtent().transformed(by: turn).cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    func render(_ source: CIImage, final: Bool) -> CIImage {
        var image = source
        let e = image.extent
        if let sky {
            let line = (1 - sky.line) * e.height + e.minY
            if let mask = CIFilter(name: "CISmoothLinearGradient", parameters: [
                "inputPoint0": CIVector(x: e.midX, y: line - e.height * 0.03),
                "inputPoint1": CIVector(x: e.midX, y: line + e.height * 0.16),
                "inputColor0": CIColor.black, "inputColor1": CIColor.white
            ])?.outputImage?.cropped(to: e) {
                let luma = CIVector(x: 0.4252, y: 1.4304, z: 0.1444, w: 0)
                let bright = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": luma, "inputGVector": luma, "inputBVector": luma,
                    "inputBiasVector": CIVector(x: -0.64, y: -0.64, z: -0.64, w: 0)
                ]).applyingFilter("CIColorClamp")
                let highlightMask = mask.applyingFilter("CIMultiplyCompositing",
                    parameters: [kCIInputBackgroundImageKey: bright])
                let darker = image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": sky.ev])
                image = darker.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: highlightMask
                ]).cropped(to: e)
            }
        }
        let rect = CGRect(x: crop.minX * e.width, y: (1 - crop.maxY) * e.height,
                          width: crop.width * e.width, height: crop.height * e.height).integral.intersection(e)
        let base = image.cropped(to: rect)
        guard let baseCube else { return base }
        var output = mapped(base, baseCube)
        if let localCube {
            var mask: CIImage?
            for (box, weight) in zip(boxes, faceMix) where weight > 0.01 {
                let center = CIVector(x: box.midX * e.width, y: (1-box.midY) * e.height)
                let radius = max(box.width * e.width, box.height * e.height)
                guard radius > 2, let spot = CIFilter(name: "CIRadialGradient", parameters: [
                    "inputCenter": center, "inputRadius0": 0.27*radius, "inputRadius1": 0.95*radius,
                    "inputColor0": CIColor(red: weight, green: weight, blue: weight), "inputColor1": CIColor.black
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
        if look == .auto {
            if tuning.mix < 1 {
                let neutral = source.cropped(to: rect)
                output = neutral.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: output, kCIInputTimeKey: tuning.mix
                ]).cropped(to: rect)
            }
            if tuning.warmth != 0 || tuning.tint != 0 {
                let w = CGFloat(tuning.warmth) * 0.09
                let t = CGFloat(tuning.tint) * 0.055
                output = output.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1+w+t, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1-t*0.55, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 1-w+t, w: 0)
                ]).applyingFilter("CIColorClamp")
            }
        }
        if final && grain, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            // Film-like grain: one luminance channel centred on zero (lighter and darker, about ±1.5%),
            // softened slightly so it clumps instead of reading as dust, then added.
            let v = CIVector(x: 0.03, y: 0, z: 0, w: 0)
            let layer = noise.cropped(to: rect).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v, "inputGVector": v, "inputBVector": v,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: -0.015, y: -0.015, z: -0.015, w: 0)
            ]).clampedToExtent().applyingGaussianBlur(sigma: 0.7).cropped(to: rect)
            output = layer.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: output])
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
    // Device roll at the press, radians, clockwise positive. nil when the phone faces up or down.
    let roll: Double?
    let live: Bool
}

// Portrait background blur. Masks are white where the picture should blur.
enum Bokeh {
    static func radius(_ aperture: Float, width: CGFloat) -> CGFloat {
        width * 0.016 * CGFloat(2.8 / max(1.4, min(16, aperture)))
    }

    private static func fitted(_ mask: CIImage, to e: CGRect) -> CIImage {
        let m = mask.extent
        guard m.width > 0, m.height > 0 else { return mask }
        return mask.transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY))
            .transformed(by: CGAffineTransform(scaleX: e.width / m.width, y: e.height / m.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
    }
    private static func scaled(_ image: CIImage, by a: CGFloat, plus b: CGFloat) -> CIImage {
        let v = CIVector(x: a, y: 0, z: 0, w: 0)
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": v, "inputGVector": CIVector(x: 0, y: a, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: a, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: b, y: b, z: b, w: 1)
        ]).applyingFilter("CIColorClamp")
    }
    private static func blur(_ image: CIImage, mask: CIImage, aperture: Float) -> CIImage {
        let e = image.extent
        let soft = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(e.width * 0.0025)).cropped(to: e)
        return image.clampedToExtent().applyingFilter("CIMaskedVariableBlur", parameters: [
            "inputMask": soft.clampedToExtent(), "inputRadius": radius(aperture, width: e.width)
        ]).cropped(to: e)
    }

    // Viewfinder: the latest Vision person mask over a Gaussian blur. It lags fast movement slightly.
    static func preview(_ image: CIImage, person: CGImage, aperture: Float) -> CIImage {
        let e = image.extent
        let mask = fitted(CIImage(cgImage: person), to: e)
        let sigma = Double(radius(aperture, width: e.width) * 0.45)
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: e)
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: blurred, kCIInputMaskImageKey: mask
        ]).cropped(to: e)
    }

    // Still: the camera's portrait matte and depth when present, otherwise Vision segmentation.
    // Depth grades the blur so the background gets softer with distance.
    static func still(_ image: CIImage, bytes: Data, oriented: CGRect, prepare: (CIImage) -> CIImage,
                      plan: Plan?, aperture: Float, context: CIContext) -> (CIImage, String) {
        let e = image.extent
        func aux(_ key: CIImageOption) -> CIImage? {
            guard let a = CIImage(data: bytes, options: [key: true, .applyOrientationProperty: true]) else { return nil }
            return prepare(fitted(a, to: oriented))
        }
        let matte = aux(.auxiliaryPortraitEffectsMatte)
        let disparity = aux(.auxiliaryDisparity)
        var depth: CIImage?
        let focus = plan?.faces.first ?? plan?.subject?.box
        if let d = disparity, let f = focus {
            let rect = CGRect(x: f.minX * e.width, y: (1 - f.maxY) * e.height, width: f.width * e.width,
                              height: f.height * e.height).insetBy(dx: f.width * e.width * 0.2, dy: f.height * e.height * 0.2)
                .intersection(e)
            if rect.width >= 2, rect.height >= 2 {
                let average = d.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
                var px = [Float](repeating: 0, count: 4)
                context.render(average, toBitmap: &px, rowBytes: 16, bounds: average.extent, format: .RGBAf, colorSpace: nil)
                let near = px[0]
                if near.isFinite && near > 0.01 {
                    let a = 1 / (0.45 * near)
                    depth = scaled(d, by: CGFloat(-a), plus: CGFloat(a * near))
                }
            }
        }
        var mask: CIImage?
        var note = ""
        if let m = matte {
            let outside = scaled(m, by: -1, plus: 1)
            if let depth {
                mask = outside.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: scaled(depth, by: 0.6, plus: 0.4)
                ])
                note = "人像 · 景深与人像蒙版"
            } else { mask = outside; note = "人像 · 人像蒙版" }
        } else if let depth {
            mask = depth
            note = "人像 · 景深"
        } else if let plan, plan.people > 0, let cg = context.createCGImage(image, from: e) {
            let person = VNGeneratePersonSegmentationRequest()
            person.qualityLevel = .accurate
            person.outputPixelFormat = kCVPixelFormatType_OneComponent8
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            if (try? handler.perform([person])) != nil, let buffer = person.results?.first?.pixelBuffer {
                mask = scaled(fitted(CIImage(cvPixelBuffer: buffer), to: e), by: -1, plus: 1)
                note = "人像 · 智能分割"
            }
        }
        guard let mask else { return (image, "未取得景深，保留背景") }
        return (blur(image, mask: mask.cropped(to: e), aperture: aperture), note)
    }
}

struct Developed {
    let photo: Data
    let original: Data
    let number: Int
    let count: Int
    let fallback: Bool
    let blink: Bool
    let note: String
    var taste: Float? = nil
}

final class Developer {
    private let context = Recipe.context()
    private let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
    private struct Candidate {
        let number: Int
        let bytes: Data
        let image: CIImage
        let plan: Plan?
        let oriented: CGRect
        let angle: CGFloat
    }
    // JPEG that keeps the capture's metadata (EXIF, GPS, and Apple's maker note, which holds the
    // Live Photo content identifier that pairs the still with its movie). Orientation becomes up.
    static func encode(_ image: CIImage, like source: Data, context: CIContext) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithData(source as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary,
                        kCGImagePropertyMakerAppleDictionary, kCGImagePropertyIPTCDictionary] {
                if let v = p[key] { props[key] = v }
            }
            if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                props[kCGImagePropertyTIFFDictionary] = tiff
            }
        }
        if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = cg.width
            exif[kCGImagePropertyExifPixelYDimension] = cg.height
            props[kCGImagePropertyExifDictionary] = exif
        }
        props[kCGImagePropertyOrientation] = 1
        props[kCGImageDestinationLossyCompressionQuality] = 0.96
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // Second opinion on a crop from Apple's aesthetics model: the proposed framing stays unless a
    // lighter crop or the full frame scores clearly higher.
    private func reviewCrop(_ image: CIImage, trim: CGRect, base: Float?) -> (CGRect, String, Float?) {
        guard trim != unit else { return (trim, "", base) }
        let half = CGRect(x: trim.minX * 0.5, y: trim.minY * 0.5,
                          width: trim.width + (1 - trim.width) * 0.5, height: trim.height + (1 - trim.height) * 0.5)
        let options = [trim, half, unit]
        let scores = options.map { Developer.taste(image, crop: $0, context: context) }
        guard let shown = scores[0] else { return (trim, "", base) }
        var pick = 0
        for i in 1..<options.count {
            if let s = scores[i], s > (scores[pick] ?? -9) + (pick == 0 ? 0.04 : 0) { pick = i }
        }
        let note = pick == 0 ? "" : (pick == 1 ? "审美复核：放宽裁切" : "审美复核：保留完整画面")
        return (options[pick], note, scores[pick] ?? shown)
    }

    // Retouch a photo from the library: no viewfinder to agree with and no gravity reading, so the
    // AI crop comes from the photo alone (and the aesthetics review), and nothing is levelled.
    func edit(_ bytes: Data, options: Options, style: EditStyle = .auto) -> Developed {
        guard let input = CIImage(data: bytes, options: [.applyOrientationProperty: true]) else {
            return Developed(photo: bytes, original: bytes, number: 1, count: 1, fallback: true, blink: false, note: "")
        }
        let upright = input.transformed(by: CGAffineTransform(translationX: -input.extent.minX, y: -input.extent.minY))
        let exif = input.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 0
        let duration = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue ?? 0
        guard let plan = try? VisionGuide().read(upright, iso: iso, seconds: duration, bias: 0,
                                                still: true, mode: options.mode) else {
            return Developed(photo: bytes, original: bytes, number: 1, count: 1, fallback: true, blink: false, note: "")
        }
        var trim = unit, review = "", taste = plan.aesthetic
        if options.ai {
            (trim, review, taste) = reviewCrop(upright, trim: plan.aiCrop, base: plan.aesthetic)
        }
        let recipe = Recipe(choice: options.look, plan: plan, trim: trim, grain: options.grain, final: true, tuning: options.tuning)
        var prepared = upright
        var treatment = ""
        if iso >= 800 {
            prepared = prepared.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": min(0.035, iso / 90000), "inputSharpness": 0.32
            ]).cropped(to: upright.extent)
            treatment = "暗部降噪"
        }
        if style == .portrait {
            let result = Bokeh.still(prepared, bytes: bytes, oriented: upright.extent, prepare: { $0 },
                                     plan: plan, aperture: options.aperture, context: context)
            prepared = result.0
            treatment = result.1
        } else if style == .landscape {
            prepared = prepared.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                "inputRadius": min(18, upright.extent.width / 240), "inputIntensity": iso >= 800 ? 0.08 : 0.18
            ]).cropped(to: upright.extent)
            treatment = "风光层次"
        }
        let photo = recipe.render(prepared, final: true)
        let out = Developer.encode(photo, like: bytes, context: context)
        // The framing label already names the scene for landscapes ("风光 · 天空为主").
        let framed = trim != unit ? (plan.framing?.label ?? "AI 裁切") : nil
        var parts = framed.map { $0.hasPrefix(plan.scene) ? [] : [plan.scene] } ?? [plan.scene]
        if options.look == .auto {
            parts.append(options.tuning.mix == 0 ? "手动色彩" : "AI 调色 \(Int((options.tuning.mix*100).rounded()))%")
        }
        if !treatment.isEmpty { parts.append(treatment) }
        if recipe.localCube != nil { parts.append("分区补光") }
        if recipe.sky != nil { parts.append("渐变灰镜") }
        if let framed { parts.append(framed) }
        if !review.isEmpty { parts.append(review) }
        return Developed(photo: out ?? bytes, original: bytes, number: 1, count: 1, fallback: out == nil,
                         blink: (plan.eyes ?? 1) < 0.3, note: parts.joined(separator: " · "), taste: taste)
    }

    private static func taste(_ image: CIImage, crop: CGRect, context: CIContext) -> Float? {
        let e = image.extent
        let rect = CGRect(x: crop.minX * e.width, y: (1 - crop.maxY) * e.height,
                          width: crop.width * e.width, height: crop.height * e.height).integral.intersection(e)
        guard rect.width > 32, rect.height > 32 else { return nil }
        let factor = min(1, 768 / max(rect.width, rect.height))
        let small = image.cropped(to: rect).transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        guard let cg = context.createCGImage(small, from: small.extent) else { return nil }
        return VisionGuide.aesthetic(cg)
    }

    private static func prepare(_ image: CIImage, mirror: Bool, angle: CGFloat) -> CIImage {
        var x = mirror ? image.oriented(.upMirrored) : image
        x = Recipe.portrait(x)
        return angle == 0 ? x : Recipe.level(x, angle: angle)
    }
    private func matches(_ a: Plan, _ b: Plan) -> Bool {
        guard a.people == b.people, a.faces.count == b.faces.count else { return false }
        if a.faces.isEmpty {
            if let f = a.framing, let g = b.framing, !f.zoomable, !g.zoomable,
               let x = f.line, let y = g.line, f.label == g.label, abs(x-y) < 0.06 {
                return true
            }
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
        let taste = plans.allSatisfy { $0.aesthetic != nil }
        func score(_ c: Candidate) -> Float {
            guard let p = c.plan, let light = p.light else { return -9 }
            let base = lmScore(light, quality ? (p.quality ?? -1) : -1, eyes ? (p.eyes ?? -1) : -1,
                               sharp ? (p.sharp ?? -1) : -1, 0)
            // Apple's aesthetics score breaks ties between frames that are equally sharp and open-eyed.
            return base + (taste ? 0.3 * (p.aesthetic ?? 0) : 0)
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
        // Straighten small accidental tilts (0.35° to 8°). Larger angles are left as intended.
        var angle: CGFloat = 0
        if info.options.level, let roll = info.roll, abs(roll) > 0.006, abs(roll) < 0.14 {
            angle = CGFloat(info.mirror ? roll : -roll)
        }
        let candidates: [Candidate] = frames.enumerated().compactMap { index, bytes in
            guard let input = CIImage(data: bytes, options: [.applyOrientationProperty: true]) else { return nil }
            let upright = Developer.prepare(input, mirror: info.mirror, angle: angle)
            let exif = input.properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue
            let duration = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue
            let analysis = autoreleasepool {
                try? VisionGuide().read(upright, iso: iso ?? info.iso, seconds: duration ?? info.seconds, bias: 0,
                                        still: true, mode: info.options.mode)
            }
            return Candidate(number: index+1, bytes: bytes, image: upright, plan: analysis,
                             oriented: input.extent, angle: angle)
        }
        guard !candidates.isEmpty else {
            return Developed(photo: frames[0], original: frames[0], number: 1, count: frames.count, fallback: true,
                             blink: false, note: "")
        }
        let chosen = best(candidates, preview: info.preview)
        // AI crop: re-derived on the still and used only if it agrees with what the viewfinder showed.
        var trim = unit
        if info.allowCrop, let still = chosen.plan, matches(info.preview, still) {
            let now = still.aiCrop, shown = info.preview.aiCrop
            if abs(now.midX - shown.midX) < 0.08, abs(now.midY - shown.midY) < 0.08, abs(now.width - shown.width) < 0.12 {
                trim = now
            }
        }
        let (crop, review, taste) = reviewCrop(chosen.image, trim: trim, base: chosen.plan?.aesthetic)
        trim = crop
        var plan = chosen.plan ?? Plan()
        if chosen.plan == nil { plan.look = info.preview.look }
        var image = chosen.image
        var note = angle == 0 ? "" : String(format: "已校平 %.1f°", Double(abs(angle)) * 180 / .pi)
        if info.options.mode == .portrait {
            let mirror = info.mirror, turn = chosen.angle
            let result = Bokeh.still(image, bytes: chosen.bytes, oriented: chosen.oriented,
                                     prepare: { Developer.prepare($0, mirror: mirror, angle: turn) },
                                     plan: chosen.plan, aperture: info.options.aperture, context: context)
            image = result.0
            note = note.isEmpty ? result.1 : result.1 + " · " + note
        }
        let recipe = Recipe(choice: info.options.look, plan: plan, trim: trim,
                            grain: info.options.grain && info.options.mode == .photo, final: true, tuning: info.options.tuning)
        let photo = recipe.render(image, final: true)
        let result = Developer.encode(photo, like: chosen.bytes, context: context)
        return Developed(photo: result ?? chosen.bytes, original: chosen.bytes, number: chosen.number,
                         count: frames.count, fallback: result == nil, blink: (chosen.plan?.eyes ?? 1) < 0.3,
                         note: review.isEmpty ? note : (note.isEmpty ? review : note + " · " + review), taste: taste)
    }
}
