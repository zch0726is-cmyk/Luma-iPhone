import Foundation
import CoreGraphics

let portrait = Subject(box: CGRect(x: 0.50, y: 0.33, width: 0.22, height: 0.18), face: true, feet: true, armsDown: true)
let p = Plan.make(Reading(people: 1, subject: portrait))
precondition(p.look == .clear && p.ev > 0) // AI colour for every scene, no filters
precondition(p.poses.first?.contains("腰侧") == true)
let full = CGRect(x: 0, y: 0, width: 1, height: 1)
precondition(Plan.make(Reading(people: 2, subject: portrait)).crop == full)
precondition(Plan.make(Reading(light: 0.1)).look == .clear && Plan.make(Reading(light: 0.1)).scene == "夜景")
precondition(Plan.make(Reading(highlights: 0.4)).ev < 0)
precondition(Plan.make(Reading(labels: "lake seaside")).look == .clear && Plan.make(Reading(labels: "lake seaside")).scene == "风光")
precondition(Plan.make(Reading(labels: "food")).look == .clear && Plan.make(Reading(labels: "food")).scene == "美食")
precondition(Plan.make(Reading(highlights: 0.12, labels: "city")).look == .clear)
var stabilizer = Stabilizer()
_ = stabilizer.feed(Reading(people: 1, subject: portrait))
precondition(stabilizer.feed(Reading(light: 0.1)).scene == "人像") // one frame of a new scene is held back
precondition(stabilizer.feed(Reading(light: 0.1)).scene == "夜景")
var trimmed = 0
for i in 0...80 {
    for j in 0...80 {
        let left = CGFloat(i) / 100
        let top = CGFloat(j) / 100
        let box = CGRect(x: left, y: top, width: 0.2, height: 0.2)
        let subject = Subject(box: box, face: true)
        let plan = Plan.make(Reading(people: 1, subject: subject))
        let r = plan.crop
        precondition(full.contains(r) && r.width >= 0.88 && r.width == r.height)
        if r.width < 1 {
            trimmed += 1
            precondition(r.contains(box.insetBy(dx: -0.035, dy: -0.045)))
            let t = plan.target!, a = subject.anchor
            let after = hypot((a.x - r.minX)/r.width - t.x, (a.y - r.minY)/r.height - t.y)
            precondition(after < hypot(a.x - t.x, a.y - t.y))
        }
    }
}
precondition(trimmed > 0)
print("Director passed, \(trimmed) of 6561 cases adjusted.")

// AI framing.
let unit = Framer.unit
let lenses: [CGFloat] = [0.5, 1, 2, 5]
var framed = 0
for i in 0...40 {
    for j in 0...40 {
        let face = CGRect(x: 0.05 + CGFloat(i) * 0.02, y: 0.05 + CGFloat(j) * 0.015, width: 0.08, height: 0.08)
        for mode in Mode.allCases {
            var reading = Reading(people: 1, subject: Subject(box: face, face: true), faces: [face])
            reading.mode = mode
            guard let f = Framer.ideal(reading) else { preconditionFailure("framing") }
            precondition(abs(f.view.width - f.view.height) < 1e-6)
            let c = Framer.fit(f.view, keep: f.keep, minimum: 0.7)
            precondition(c.minX >= -1e-9 && c.minY >= -1e-9 && c.maxX <= 1 + 1e-9 && c.maxY <= 1 + 1e-9)
            precondition(c.width >= 0.7 && abs(c.width - c.height) < 1e-6)
            precondition(c.insetBy(dx: -1e-9, dy: -1e-9).contains(face.intersection(unit)), "crop keeps the face")
            let z = Framer.zoom(for: f, current: 1, range: 0.5...10, lenses: lenses)
            precondition(z >= 0.5 && z <= 10)
            // Zooming in around the centre must not push the face out.
            let half = 0.5 / z
            precondition(face.minX >= 0.5 - half - 0.035 && face.maxX <= 0.5 + half + 0.035)
            if c.width < 1 || z != 1 { framed += 1 }
        }
    }
}
precondition(framed > 0)
let small = CGRect(x: 0.46, y: 0.30, width: 0.06, height: 0.06)
var portraitReading = Reading(people: 1, subject: Subject(box: small, face: true), faces: [small])
portraitReading.mode = .portrait
let pf = Framer.ideal(portraitReading)!
precondition(pf.label == "肖像特写" && Framer.zoom(for: pf, current: 1, range: 0.5...10, lenses: lenses) > 1.8)
let halfBody = Framer.ideal(Reading(people: 1, subject: Subject(box: small, face: true), faces: [small]))!
precondition(halfBody.label == "半身" && halfBody.view.height < 1)
let crowd = [CGRect(x: 0.02, y: 0.3, width: 0.1, height: 0.1), CGRect(x: 0.85, y: 0.32, width: 0.1, height: 0.1)]
let g = Framer.ideal(Reading(people: 2, faces: crowd))!
precondition(g.label == "合影" && g.view.width > 1)
precondition(Framer.zoom(for: g, current: 1, range: 0.5...10, lenses: lenses) < 1)
let walker = Subject(box: small, face: true, keep: CGRect(x: 0.40, y: 0.30, width: 0.18, height: 0.55), feet: true)
precondition(Framer.ideal(Reading(people: 1, subject: walker, faces: [small]))?.label == "全身")
precondition(Framer.fit(CGRect(x: -0.2, y: -0.2, width: 1.4, height: 1.4), keep: small, minimum: 0.7) == unit)
print("AI framing passed, \(framed) of \(41 * 41 * Mode.allCases.count) placements zoom or crop.")

var pixels = [UInt8](repeating: 252, count: 144 * 192 * 4)
for y in 48..<144 {
    for x in 36..<108 {
        let i = (y * 144 + x) * 4
        for c in 0..<3 { pixels[i+c] = 68 }
    }
}
let region = LMRegion(x: 0.25, y: 0.25, w: 0.5, h: 0.5)
let backlight = lmMeasure(pixels, 144, 192, [region], 1, 1, 60, 0.005, 0, 0)
precondition(backlight.backlit == 1 && backlight.ev > 0 && backlight.fill > 0)
precondition(lmMeasure(pixels, 144, 192, nil, 0, 0, 60, 0.005, 0, 0).ev < 0)
var moving = backlight
moving.motion = 0.9
let fast = Plan.make(Reading(people: 1, subject: portrait, photometry: moving, faces: [portrait.box]))
precondition(fast.moving && fast.crop == full)
precondition(lmRank(backlight, 0.8, 0) > lmRank(backlight, 0.45, 0))
precondition(lmScore(backlight, 0.6, 0.9, 20, 0) > lmScore(backlight, 0.75, 0.1, 20, 0))
let darker = lmMeasure(pixels, 144, 192, [region], 1, 1, 60, 0.005, 0, -0.5)
precondition(darker.ev <= backlight.ev)
let eyed = Plan.make(Reading(people: 1, subject: portrait, eyes: 0.2, sharp: 14))
precondition(eyed.eyes == 0.2 && eyed.sharp == 14)
var lut = [Float](repeating: 0, count: 17*17*17*4)
lmCube(backlight, 1, 1, 17, &lut)
precondition(lut.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
print("Swift/C metering and color bridge passed.")


// Landscape framing.
var land = LMLight()
land.horizonConfidence = 0.9; land.horizon = 0.5; land.skyDetail = 0.6
let ground = Framer.ideal(Reading(photometry: land))!
precondition(ground.label == "风光 · 地景为主" && !ground.zoomable)
let groundCrop = Framer.fit(ground.view, keep: ground.keep, minimum: 0.7)
let placed = (0.5 - groundCrop.minY) / groundCrop.height
precondition(groundCrop.width < 1 && placed < 0.4, "horizon moves toward the upper third")
land.skyDetail = 1.6
let skyCrop = Framer.ideal(Reading(photometry: land))!
precondition(skyCrop.label == "风光 · 天空为主")
let skyPlaced = (0.5 - Framer.fit(skyCrop.view, keep: skyCrop.keep, minimum: 0.7).minY) / Framer.fit(skyCrop.view, keep: skyCrop.keep, minimum: 0.7).height
precondition(skyPlaced > 0.6, "horizon moves toward the lower third")
land.skyDetail = 0.6; land.mirror = 0.9; land.mirrorAxis = 0.52
precondition(Framer.ideal(Reading(photometry: land))?.label == "倒影对称")
land.mirror = 0; land.horizon = 0.34
precondition(Framer.ideal(Reading(photometry: land))?.view == Framer.unit, "already on the third")
land.horizonConfidence = 0.2
precondition(Framer.ideal(Reading(photometry: land)) == nil, "no confident sky line, no landscape framing")
print("Landscape framing passed.")

var layouts = 0
for h in 11...89 {
    for kind in 1...5 {
        for j in 0...10 {
            var sky = LMLight()
            sky.horizon = Float(h)/100
            sky.horizonConfidence = 0.8
            sky.skyDetail = j % 2 == 0 ? 1.55 : 0.7
            sky.scenery = Int32(kind)
            sky.detailTarget = lmLayoutTarget(sky.scenery)
            sky.detailCentre = 0.6
            let object = CGRect(x: CGFloat(j) * 0.09, y: CGFloat(h)/100 - 0.08, width: 0.09, height: 0.13)
            let f = Framer.landscape(sky, subject: object)
            let box = Framer.fit(f.view, keep: f.keep, minimum: 0.7)
            precondition(box.width >= 0.799 && box.insetBy(dx: -1e-6, dy: -1e-6).contains(object))
            precondition(f.aim != nil && f.line != nil && !f.zoomable)
            let goal = f.aim!, line = f.line!
            precondition(abs((line - box.minY)/box.height-goal) <= abs(line-goal)+0.01)
            layouts += 1
        }
    }
}
print("Scenic layout and protected subject checks passed: \(layouts)")

precondition(Mode.photo.swiped(left: false) == .video)
precondition(Mode.photo.swiped(left: true) == .portrait)
precondition(Mode.raw.swiped(left: true) == .raw)
precondition(Mode.video.swiped(left: false) == .video)
precondition(Mode.allCases.filter { $0.supportsLive } == [.photo, .portrait])
precondition(RecordingPhase.clock(3661.8) == "01:01:01")
precondition(RecordingPhase.clock(.nan) == "00:00:00")
precondition(RecordingPhase.clock(-1) == "00:00:00")
precondition(RecordingPhase.paused.canStop && RecordingPhase.running.canStop)
precondition(!RecordingPhase.starting.canStop && RecordingPhase.finishing.locked && !RecordingPhase.idle.locked)
print("Capture mode, Live Photo eligibility and movie controls passed.")
