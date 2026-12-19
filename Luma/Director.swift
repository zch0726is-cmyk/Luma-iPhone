import Foundation
import CoreGraphics

enum Look: String, CaseIterable, Identifiable {
    case auto = "自动", clear = "原色", amber = "琥珀 400", tide = "晴海 100"
    case neon = "夜幕 800", mono = "银盐 320"
    var id: String { rawValue }
    var title: String { String(rawValue.prefix(2)) }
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
    var quality: Float?
    // Stills only. Lowest eye openness among faces (0 closed, 1 open) and subject sharpness.
    var eyes: Float?
    var sharp: Float?
}

struct Plan {
    var light: LMLight?
    var faces: [CGRect] = []
    var quality: Float?
    var eyes: Float?
    var sharp: Float?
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

    static func make(_ r: Reading) -> Plan {
        var p = Plan()
        p.light = r.photometry
        p.faces = r.faces
        p.quality = r.quality
        p.eyes = r.eyes
        p.sharp = r.sharp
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

        if dark && human { p.look = .amber }
        else if dark { p.look = .neon }
        else if human || food || r.warm { p.look = .amber }
        else if sky { p.look = .tide }
        else if city && r.highlights > 0.09 { p.look = .clear }
        p.ev = r.photometry?.ev ?? (r.highlights > 0.14 ? -0.45 : (dark ? -0.25 : (human && r.light < 0.57 ? 0.25 : 0)))
        p.subject = r.subject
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
        if count < 2 && old.scene != "取景" {
            live.scene = old.scene
            live.look = old.look
            live.crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return live
    }
}
