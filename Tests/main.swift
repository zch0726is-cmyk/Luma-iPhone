import Foundation
import CoreGraphics

let portrait = Subject(box: CGRect(x: 0.50, y: 0.33, width: 0.22, height: 0.18), face: true, feet: true, armsDown: true)
let p = Plan.make(Reading(people: 1, subject: portrait))
precondition(p.look == .amber && p.ev > 0)
precondition(p.poses.first?.contains("腰侧") == true)
let full = CGRect(x: 0, y: 0, width: 1, height: 1)
precondition(Plan.make(Reading(people: 2, subject: portrait)).crop == full)
precondition(Plan.make(Reading(light: 0.1)).look == .neon)
precondition(Plan.make(Reading(highlights: 0.4)).ev < 0)
precondition(Plan.make(Reading(labels: "lake seaside")).look == .tide)
precondition(Plan.make(Reading(labels: "food")).look == .amber)
precondition(Plan.make(Reading(highlights: 0.12, labels: "city")).look == .clear)
var stabilizer = Stabilizer()
_ = stabilizer.feed(Reading(people: 1, subject: portrait))
precondition(stabilizer.feed(Reading(light: 0.1)).look == .amber)
precondition(stabilizer.feed(Reading(light: 0.1)).look == .neon)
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
