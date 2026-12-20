import Foundation
import CoreGraphics

enum Look: String, CaseIterable, Identifiable {
    case auto = "自动", clear = "原色", amber = "琥珀 400", tide = "晴海 100"
    case neon = "夜幕 800", mono = "银盐 320"
    var id: String { rawValue }
    var title: String { String(rawValue.prefix(2)) }
}

enum Mode: String, CaseIterable, Identifiable {
    case video = "视频", photo = "拍照", portrait = "人像", raw = "RAW"
    var id: String { rawValue }

    var supportsLive: Bool { self == .photo || self == .portrait }
    func swiped(left: Bool) -> Mode {
        let list = Mode.allCases
        let i = list.firstIndex(of: self) ?? 1
        return list[min(list.count - 1, max(0, i + (left ? 1 : -1)))]
    }
}

enum RecordingPhase {
    case idle, starting, running, paused, finishing
    var locked: Bool { self != .idle }
    var canStop: Bool { self == .running || self == .paused }
    static func clock(_ elapsed: Double) -> String {
        let t = elapsed.isFinite ? Int(min(359999, max(0, elapsed))) : 0
        return String(format: "%02d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
    }
}

// What the AI wants the picture to be. Coordinates are the current portrait viewfinder,
// top-left origin; a 3:4 view of the 3:4 frame is square in these units and may reach past 0...1.
struct Framing {
    var view: CGRect
    var keep: CGRect
    var label: String
    var line: CGFloat? = nil
    var aim: CGFloat? = nil
    var zoomable = true   // landscapes are re-framed by the crop only, never zoomed into
}

enum Framer {
    static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    private static func side(_ x: CGFloat) -> CGFloat {
        abs(x - 0.5) < 0.12 ? 0.5 : (x < 0.5 ? 1.0 / 3 : 2.0 / 3)
    }
    private static func place(_ anchor: CGPoint, at t: CGPoint, size: CGFloat) -> CGRect {
        let s = min(1.9, max(0.22, size))
        return CGRect(x: anchor.x - t.x * s, y: anchor.y - t.y * s, width: s, height: s)
    }

    // Shot types follow common portrait practice: head-and-shoulders for portrait mode,
    // half-length when only the upper body is visible, full length with room under the feet,
    // a loose group with every face clear of the edges, and objects at about 60% of the frame.
    static func ideal(_ r: Reading) -> Framing? {
        let faces = r.faces
        if faces.count >= 2 {
            let u = faces.reduce(CGRect.null) { $0.union($1) }
            let fw = faces.map { $0.width }.max() ?? 0.1
            let fh = faces.map { $0.height }.max() ?? 0.1
            let keep = CGRect(x: u.minX - fw * 0.8, y: u.minY - fh * 0.6,
                              width: u.width + fw * 1.6, height: u.height + fh * 2.6)
            let size = max(keep.width, keep.height) / 0.86
            let view = place(CGPoint(x: u.midX, y: u.midY), at: CGPoint(x: 0.5, y: 0.40), size: size)
            return Framing(view: view, keep: keep, label: "合影")
        }
        // A sky boundary is not evidence of a landscape when a person occupies the frame.
        if faces.isEmpty, r.people == 0, let m = r.photometry {
            let compact = r.subject.flatMap { $0.box.width * $0.box.height < 0.24 ? $0.box : nil }
            let strongReflection = m.mirror > 0.65 && m.mirrorAxis > 0.25 && m.mirrorAxis < 0.75
            if strongReflection || (m.horizonConfidence > 0.52 && m.horizon > 0.1 && m.horizon < 0.9) {
                return landscape(m, subject: compact)
            }
            // Forests and close ridges often lack a clean horizon. Don't chase one salient rock.
            if m.scenery != 0 {
                return Framing(view: unit, keep: unit, label: "风光 · 保留全景", zoomable: false)
            }
        }
        guard let s = r.subject else { return nil }
        if s.face {
            let face = s.box
            let body = (s.keep ?? face).union(face)
            let x = side(face.midX)
            if r.mode == .portrait {
                let keep = face.insetBy(dx: -face.width * 0.45, dy: -face.height * 0.35)
                let view = place(CGPoint(x: face.midX, y: face.midY), at: CGPoint(x: x, y: 0.36), size: face.height / 0.21)
                return Framing(view: view, keep: keep, label: "肖像特写")
            }
            if s.feet && body.height > face.height * 2.6 {
                let top = face.minY - face.height * 0.35, bottom = body.maxY + face.height * 0.25
                let size = min(1.9, max(0.22, (bottom - top) / 0.84))
                let view = CGRect(x: body.midX - side(body.midX) * size, y: top - size * 0.07, width: size, height: size)
                let keep = CGRect(x: body.minX - 0.02, y: top, width: body.width + 0.04, height: bottom - top)
                return Framing(view: view, keep: keep, label: "全身")
            }
            let keep = body.insetBy(dx: -face.width * 0.3, dy: -face.height * 0.3)
            let view = place(CGPoint(x: face.midX, y: face.midY), at: CGPoint(x: x, y: 0.30), size: face.height / 0.13)
            return Framing(view: view, keep: keep, label: "半身")
        }
        let b = s.box
        let keep = b.insetBy(dx: -b.width * 0.06, dy: -b.height * 0.06)
        let view = place(CGPoint(x: b.midX, y: b.midY), at: CGPoint(x: side(b.midX), y: 0.5),
                         size: max(b.width, b.height) / 0.62)
        return Framing(view: view, keep: keep, label: "主体")
    }

    static func landscape(_ m: LMLight, subject: CGRect?) -> Framing {
        let mirror = m.mirror > 0.5 && m.mirrorAxis > 0.25 && m.mirrorAxis < 0.75
        let line = CGFloat(mirror ? m.mirrorAxis : m.horizon)
        let skyFirst = m.skyDetail > 1.2 || (m.golden > 0.6 && m.skyDetail > 0.9) || (m.scenery == 1 && m.skyDetail > 0.65)
        let t: CGFloat = mirror ? 0.5 : (skyFirst ? 2.0 / 3 : 1.0 / 3)
        let label = mirror ? "倒影对称" : (skyFirst ? "风光 · 天空为主" : "风光 · 地景为主")
        var keep = CGRect(x: 0.15, y: line - 0.04, width: 0.7, height: 0.08)
        if let b = subject { keep = keep.union(b.insetBy(dx: -b.width * 0.1, dy: -b.height * 0.1)) }
        // Compare the full photo to feasible crops. Preserve the subject and the texture
        // distribution typical of the reference photos even when the skyline is off-centre.
        func cost(_ box: CGRect) -> CGFloat {
            let alignment = abs((line - box.minY) / box.height - t)
            let lost = (1 - box.width) * (mirror ? 0.24 : 0.19)
            let centre = (CGFloat(m.detailCentre) - box.minY) / box.height
            let layout = m.scenery == 0 ? 0 : abs(centre - CGFloat(m.detailTarget)) * 0.31
            var subjectCost: CGFloat = 0
            if let subject {
                let goal = side(subject.midX)
                subjectCost = 0.20 * abs((subject.midX - box.minX) / box.width - goal)
            }
            return alignment + lost + layout + subjectCost
        }
        var view = unit
        var best = cost(unit) - 0.018
        if abs(line - t) >= 0.06 {
            for step in 3...10 {
                let size = 1 - CGFloat(step) * 0.02
                let mid = subject.map { $0.midX - side($0.midX) * size } ?? (1-size)/2
                let y = min(1-size, max(0, line-t*size))
                let box = fit(CGRect(x: mid, y: y, width: size, height: size), keep: keep, minimum: 0.8)
                let value = cost(box)
                if value < best { view = box; best = value }
            }
        }
        return Framing(view: view, keep: keep, label: label, line: line, aim: t, zoomable: false)
    }

    // The crop that gets as close to the view as the frame allows. Keeps every side at least
    // `minimum`, keeps the protected area inside, and does not bother with trims under 5%.
    static func fit(_ v: CGRect, keep: CGRect, minimum: CGFloat) -> CGRect {
        let k = keep.intersection(unit)
        let need = k.isNull ? 0 : max(k.width, k.height) + 0.02
        let s = min(1, max(minimum, v.width, need))
        if s > 0.95 { return unit }
        var x = v.midX - s / 2, y = v.midY - s / 2
        if !k.isNull {
            x = max(min(x, k.minX - 0.01), k.maxX + 0.01 - s)
            y = max(min(y, k.minY - 0.01), k.maxY + 0.01 - s)
        }
        x = min(max(0, x), 1 - s)
        y = min(max(0, y), 1 - s)
        return CGRect(x: x, y: y, width: s, height: s)
    }

    // Zoom (display units) that best realises the view. The zoom is centred, so it is held back
    // whenever going further would push the protected area out of the frame.
    static func zoom(for f: Framing, current: CGFloat, range: ClosedRange<CGFloat>, lenses: [CGFloat]) -> CGFloat {
        var target = current / max(0.05, f.view.height)
        let k = f.keep
        let reach = max(abs(k.minX - 0.5), abs(k.maxX - 0.5), abs(k.minY - 0.5), abs(k.maxY - 0.5))
        var limit = range.upperBound
        if reach > 0.02 { limit = min(limit, max(current, current * 0.5 / (reach + 0.03))) }
        target = min(limit, max(range.lowerBound, target))
        // Prefer a native lens when it is close: optical quality beats an exact match.
        if let lens = lenses.min(by: { abs($0 / target - 1) < abs($1 / target - 1) }),
           abs(lens / target - 1) < 0.12, lens >= range.lowerBound, lens <= limit { target = lens }
        return target
    }
}

struct Subject {
    // Coordinates use the portrait viewfinder's top-left origin. All values in 0...1.
    var box: CGRect
    var face: Bool
    var keep: CGRect? = nil
    var feet = false
    var armsDown = false
    var tilted = false
    var anchor: CGPoint {
        CGPoint(x: box.midX, y: box.minY + box.height * (face ? 0.42 : 0.5))
    }
}

struct Reading {
    var light = 0.5
    var highlights = 0.0
    var warm = false
    var labels = ""
    var people = 0
    var subject: Subject?
    var photometry: LMLight?
    var faces: [CGRect] = []
    var faceLevels: [Float] = []
    var quality: Float?
    // Stills only. Lowest eye openness among faces (0 closed, 1 open) and subject sharpness.
    var eyes: Float?
    var sharp: Float?
    var aesthetic: Float?   // Apple's on-device aesthetics score, -1...1 (stills only)
    var mode = Mode.photo
    // Live portrait preview: person mask from Vision, same geometry as the frame.
    var mask: CGImage?
}

struct Plan {
    var light: LMLight?
    var faces: [CGRect] = []
    var faceLevels: [Float] = []
    var quality: Float?
    var eyes: Float?
    var sharp: Float?
    var aesthetic: Float?   // Apple's on-device aesthetics score, -1...1 (stills only)
    var people = 0
    var moving: Bool { (light?.motion ?? 0) > 0.54 }
    var advice: String {
        guard let m = light else { return "分析中" }
        if moving { return "动态抓拍" }
        if m.backlit != 0 && !faces.isEmpty { return "逆光补亮" }
        if m.dark != 0 { return "暗光保细节" }
        if m.clipped > 0.022 { return "保护高光" }
        return faces.count > 1 ? "多人测光" : (faces.isEmpty ? "均衡测光" : "人脸测光")
    }
    var scene = "取景"
    var look = Look.clear
    var ev: Float = 0
    var subject: Subject?
    var target: CGPoint?
    var direction = "让主体进入画面"
    var poses = ["留一点环境，交代故事发生的地方"]
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var framing: Framing?
    var mask: CGImage?
    // The crop used when AI framing is on: the AI view, limited to what the frame holds.
    var aiCrop: CGRect {
        guard let f = framing, !moving else { return crop }
        return Framer.fit(f.view, keep: f.keep, minimum: 0.7)
    }

    static func make(_ r: Reading) -> Plan {
        var p = Plan()
        p.framing = Framer.ideal(r)
        p.mask = r.mask
        p.light = r.photometry
        p.faces = r.faces
        p.faceLevels = r.faceLevels
        p.quality = r.quality
        p.eyes = r.eyes
        p.sharp = r.sharp
        p.aesthetic = r.aesthetic
        p.people = r.people
        let dark = r.photometry.map { $0.dark != 0 } ?? (r.light < 0.23)
        let sky = ["sea", "lake", "sky", "beach", "mountain", "water", "landscape", "forest", "plant", "flower"].contains { r.labels.contains($0) }
        let food = ["food", "dish", "fruit", "cake", "meal", "coffee"].contains { r.labels.contains($0) }
        let city = ["building", "architecture", "street", "city"].contains { r.labels.contains($0) }
        let human = r.people > 0
        if human {
            p.scene = r.people > 1 ? "合影" : (dark ? "夜间人像" : "人像")
        } else if dark { p.scene = "夜景" }
        else if food { p.scene = "美食" }
        else if sky { p.scene = "风光" }
        else if city { p.scene = "街景" }
        else { p.scene = r.warm ? "暖光" : "日常" }

        // AI colour: no scene filters. Every picture gets the measured correction (white balance,
        // levels, contrast, vibrance from Light.h), which leaves good pictures nearly untouched.
        p.look = .clear
        if !human && !dark, let m = r.photometry {
            if m.snow > 0.5 { p.scene = "雪景" }
            else if m.golden > 0.6 && (sky || m.horizonConfidence > 0.5) { p.scene = "日落" }
            else if m.haze > 0.5 { p.scene = "雾景" }
            else if m.mirror > 0.5 && m.horizonConfidence > 0.3 { p.scene = "倒影" }
            else if !food && m.horizonConfidence > 0.5 && m.sky > 0.08 { p.scene = "风光" }
        }
        if !human && !dark && !food, let m = r.photometry, m.scenery > 0, m.haze < 0.5, p.scene != "倒影" {
            switch m.scenery {
            case 1: p.scene = "晨昏"
            case 2: p.scene = "雪景"
            case 3: p.scene = "林野"
            case 4: p.scene = "水岸"
            case 5: p.scene = "山野"
            default: break
            }
        }
        p.ev = r.photometry?.ev ?? (r.highlights > 0.14 ? -0.45 : (dark ? -0.25 : (human && r.light < 0.57 ? 0.25 : 0)))
        p.subject = r.subject
        if !human, let frame = p.framing, !frame.zoomable {
            if let line = frame.line, let aim = frame.aim {
                let gap = aim - line
                p.direction = abs(gap) < 0.055 ? "构图就位，保持水平" : (gap > 0 ? "镜头稍向上抬，多留天空" : "镜头稍向下压，多留前景")
                if frame.label == "倒影对称" {
                    p.direction = abs(gap) < 0.055 ? "倒影对称，保持水平" : (gap > 0 ? "稍向上抬，让水线居中" : "稍向下压，让水线居中")
                }
            } else { p.direction = "保留全景，轻点选择焦点" }
            switch r.photometry?.scenery {
            case 1: p.poses = ["让太阳避开画面正中", "用远处轮廓衬托晚霞"]
            case 2: p.poses = ["保留雪面纹理，避开反光", "用深色前景衬托白雪"]
            case 3: p.poses = ["让林间小径从角落延伸", "避开边缘零碎的树枝"]
            case 4: p.poses = ["让岸线从角落延伸入画", "有倒影时把水线放在中央"]
            default: p.poses = ["给山峰上方留些空间", "试着降低机位，带一点前景"]
            }
            return p
        }
        if r.people > 1 {
            let bounds = r.faces.reduce(CGRect.null) { $0.union($1) }
            if !bounds.isNull && (bounds.minX < 0.06 || bounds.maxX > 0.94) {
                p.direction = "边缘的人往中间靠一点"
            } else if !bounds.isNull && bounds.minY < 0.055 {
                p.direction = "镜头稍向上移，给头顶留白"
            } else { p.direction = "保持队形，大家一起看镜头" }
            p.poses = ["前后错开半个肩宽，脸都露出来", "互相看一眼，再一起看镜头", "肩膀向内转，手臂自然放松"]
            return p
        }
        if human {
            p.poses = ["身体侧转一点，脸朝光亮的一侧", "肩膀放松，下巴微收，看向远处", "一只手轻扶衣领，目光回到镜头"]
            if let s = r.subject {
                if s.feet { p.poses.insert("重心放在后脚，前脚自然点地", at: 0) }
                if s.armsDown { p.poses.insert("一只手轻搭腰侧，另一只手放松", at: 0) }
                if s.tilted { p.poses.insert("放松较高的肩膀，头稍微回正", at: 0) }
                if s.box.height > 0.34 { p.poses = ["下巴微收，眼睛看向镜头上方", "脸微侧，让亮光落在一侧脸颊"] }
            }
        } else if food {
            p.poses = ["从斜上方拍，保留食物的层次", "让光从侧面照进来，避开手机的影子"]
        } else if dark {
            p.poses = ["双手夹紧手机，等画面稳定再拍", "让发光的招牌避开画面正中"]
        } else if city {
            p.poses = ["对齐建筑的竖边，留些天空", "用街道的线条把视线引向主体"]
        } else {
            p.poses = ["让地平线靠近上方或下方的三分线", "试着降低机位，带一点前景"]
        }
        guard let s = r.subject else {
            p.direction = human ? "让脸部朝向镜头" : "轻点画面选择对焦位置"
            return p
        }
        let a = s.anchor
        let x: CGFloat = abs(a.x - 0.5) < 0.09 ? 0.5 : (a.x < 0.5 ? 1.0/3 : 2.0/3)
        let y: CGFloat = s.face ? (s.feet ? 0.2 : 0.34) : (human ? 0.5 : (a.y < 0.42 ? 0.34 : (a.y > 0.58 ? 0.66 : 0.5)))
        let t = CGPoint(x: x, y: y)
        p.target = t
        let dx = t.x - a.x, dy = t.y - a.y
        if s.box.minY < 0.035 && s.face { p.direction = "镜头稍向上，给头顶留白" }
        else if abs(dx) > 0.065 {
            if human { p.direction = dx > 0 ? "人物往画面右侧挪一点" : "人物往画面左侧挪一点" }
            else { p.direction = dx > 0 ? "镜头稍向左移" : "镜头稍向右移" }
        } else if abs(dy) > 0.075 { p.direction = dy > 0 ? "镜头稍向上移" : "镜头稍向下移" }
        else { p.direction = "构图就位，保持这个位置" }

        // Find the smallest same-aspect trim that improves alignment and protects the subject.
        if p.moving || (human && !s.face) || max(abs(dx), abs(dy)) < 0.023 { return p }
        let keep = (s.keep ?? s.box).union(s.box).insetBy(dx: -0.035, dy: -0.045)
        let error = hypot(dx, dy)
        var best = error
        for step in 1...6 {
            let d = CGFloat(step) * 0.02, size = 1 - d
            let ox = min(d, max(0, a.x - size * x))
            let oy = min(d, max(0, a.y - size * y))
            let region = CGRect(x: ox, y: oy, width: size, height: size)
            let cost = hypot((a.x - ox)/size - x, (a.y - oy)/size - y) + d * 0.14
            if region.contains(keep) && cost + 0.002 < best {
                best = cost
                p.crop = region
            }
        }
        return p
    }
}

// Suppress transient detections and flickering exposure recommendations.
struct Stabilizer {
    var live = Plan()
    private var pending = ""
    private var count = 0
    mutating func feed(_ reading: Reading) -> Plan {
        let next = Plan.make(reading)
        let key = next.scene + next.look.rawValue
        if pending != key { pending = key; count = 0 }
        count += 1
        let old = live
        live = next
        if old.light != nil {
            live.ev = old.ev + (next.ev - old.ev) * (abs(next.ev - old.ev) > 0.4 ? 0.68 : 0.35)
        }
        // Smooth small chromatic fluctuations but do not carry a cast into a new scene.
        if let previous = old.light, var meter = live.light, next.scene == old.scene,
           abs(meter.mean-previous.mean) < 0.08, meter.motion < 0.38 {
            meter.learnedWarm = 0.62*previous.learnedWarm + 0.38*meter.learnedWarm
            meter.learnedGreen = 0.62*previous.learnedGreen + 0.38*meter.learnedGreen
            meter.learnedEV = 0.5*previous.learnedEV + 0.5*meter.learnedEV
            live.light = meter
        }
        // Ease the AI framing so zoom and crop do not chase every detection jitter.
        if let was = old.framing, var now = live.framing, was.label == now.label {
            let k: CGFloat = 0.4
            let v = now.view, w = was.view
            now.view = CGRect(x: w.minX + (v.minX - w.minX) * k, y: w.minY + (v.minY - w.minY) * k,
                              width: w.width + (v.width - w.width) * k, height: w.height + (v.height - w.height) * k)
            live.framing = now
        }
        if count < 2 && old.scene != "取景" {
            live.scene = old.scene
            live.look = old.look
            live.crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return live
    }
}
