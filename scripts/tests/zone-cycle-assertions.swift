import Foundation
import CoreGraphics

var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
    checks += 1
}

func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
    CGRect(x: 1000 * x, y: 1000 * y, width: 1000 * width, height: 1000 * height)
}

// Issue #118: Full, centered 80% and centered 50%, listed in this order
let concentric = [rect(0, 0, 1, 1), rect(0.1, 0.1, 0.8, 0.8), rect(0.25, 0.25, 0.5, 0.5)]
let center = CGPoint(x: 500, y: 500)

// Zones under the pointer
expect(zoneIndicesContaining(center, frames: concentric) == [2, 1, 0],
       "stacked zones are ordered smallest first")
expect(zoneIndicesContaining(CGPoint(x: 150, y: 500), frames: concentric) == [1, 0],
       "only zones that contain the pointer are returned")
expect(zoneIndicesContaining(CGPoint(x: 50, y: 500), frames: concentric) == [0],
       "a point covered by one zone returns just that zone")
expect(zoneIndicesContaining(CGPoint(x: 2000, y: 2000), frames: concentric).isEmpty,
       "a point outside every zone returns nothing")
expect(zoneIndicesContaining(CGPoint(x: 0, y: 500), frames: concentric).isEmpty,
       "the zone edge is outside, like the existing hover check")
expect(zoneIndicesContaining(center, frames: [rect(0, 0, 0.5, 0.5).offsetBy(dx: 250, dy: 250), rect(0.25, 0.25, 0.5, 0.5)]) == [0, 1],
       "equal areas keep the layout order")

// A real layout: Mosaic, with the percentages as the app saves them
struct NamedZone {
    let name: String
    let frame: CGRect
}
let tallHeight = 0.9712962962962963, halfHeight = 0.48564814814814816
let mosaic = [
    NamedZone(name: "Bottom Right", frame: rect(0.5, 0, 0.5, halfHeight)),
    NamedZone(name: "Center 80%", frame: rect(0.1, 0.09712962962962964, 0.8, 0.7770370370370371)),
    NamedZone(name: "Left Half", frame: rect(0, 0, 0.5, tallHeight)),
    NamedZone(name: "Top Left", frame: rect(0, halfHeight, 0.5, halfHeight)),
    NamedZone(name: "Bottom Left", frame: rect(0, 0, 0.5, halfHeight)),
    NamedZone(name: "Full", frame: rect(0, 0, 1, tallHeight)),
    NamedZone(name: "Top Right", frame: rect(0.5, halfHeight, 0.5, halfHeight)),
    NamedZone(name: "Left 2/3", frame: rect(0, 0, 0.6666666666666666, tallHeight)),
    NamedZone(name: "Center 50%", frame: rect(0.25, 0.24282407407407408, 0.5, halfHeight)),
    NamedZone(name: "Right 2/3", frame: rect(0.3333333333333333, 0, 0.6666666666666666, tallHeight)),
    NamedZone(name: "Right Half", frame: rect(0.5, 0, 0.5, tallHeight))
]
// Tied centers make the strategy's pick depend on the list order, which changes whenever a layout is saved
let mosaicOrders: [[NamedZone]] = [
    mosaic,
    mosaic.reversed(),
    Array(mosaic[4...] + mosaic[..<4]),
    mosaic.sorted { $0.name == "Full" && $1.name != "Full" },
    mosaic.sorted { $0.name == "Center 50%" && $1.name != "Center 50%" }
]

func stackNames(at point: CGPoint, in zones: [NamedZone], preferring preferredName: String? = nil) -> [String] {
    let preferredIndex = preferredName.flatMap { name in zones.firstIndex { $0.name == name } }
    return concentricZoneStack(at: point, frames: zones.map(\.frame), preferring: preferredIndex).map { zones[$0].name }
}

// Concentric zones: only zones that share a center are cycled, never the ones that merely overlap,
// and only while the pointer is on the number circle those zones draw at their shared center
let stack3 = ["Center 50%", "Center 80%", "Full"]
for zones in mosaicOrders {
    expect(stackNames(at: CGPoint(x: 500, y: 480), in: zones) == stack3,
           "Center 50% -> Center 80% -> Full at the shared center, in any list order")
    expect(stackNames(at: CGPoint(x: 520, y: 500), in: zones) == stack3,
           "anywhere on the circle, even where Top Right and Right Half also lie under the pointer")
    expect(stackNames(at: CGPoint(x: 520, y: 500), in: zones, preferring: "Top Right") == stack3,
           "a preferred zone without concentric partners is ignored")
    expect(stackNames(at: CGPoint(x: 545, y: 486), in: zones) == stack3,
           "a point just inside the circle radius is on the circle")
    expect(stackNames(at: CGPoint(x: 560, y: 486), in: zones).isEmpty,
           "a point outside the circle radius is not on the circle")
    expect(stackNames(at: CGPoint(x: 600, y: 540), in: zones).isEmpty,
           "inside the zones but off the circle nothing cycles")
    expect(stackNames(at: CGPoint(x: 150, y: 480), in: zones).isEmpty,
           "in the 80% ring away from the circle nothing cycles")
    expect(stackNames(at: CGPoint(x: 50, y: 480), in: zones).isEmpty,
           "nothing cycles where no zones share a center")
    expect(stackNames(at: CGPoint(x: 950, y: 800), in: zones).isEmpty,
           "a zone that only has Full around it is not a stack")
}
expect(stackNames(at: CGPoint(x: 2000, y: 2000), in: mosaic).isEmpty, "a pointer outside every zone has no stack")

// On the circle but inside only some of the concentric zones: a small zone around the center
let offsetCircle = [rect(0.4, 0.4, 0.2, 0.2), rect(0.1, 0.1, 0.8, 0.8)]   // both centered on 500, 500
expect(concentricZoneStack(at: CGPoint(x: 500, y: 500), frames: offsetCircle, preferring: nil) == [0, 1],
       "the whole stack is cycled at the center")
expect(concentricZoneStack(at: CGPoint(x: 560, y: 500), frames: offsetCircle, preferring: nil).isEmpty,
       "just outside the circle nothing cycles, although the pointer is still inside both zones")

// Centers that are close but not identical still count as shared
let wide = rect(0.25, 0.25, 0.5, 0.5)
let nudgedFive = rect(0.2, 0.2, 0.6, 0.6).offsetBy(dx: 5, dy: 5)
let nudgedSixty = rect(0.1, 0.1, 0.8, 0.8).offsetBy(dx: 60, dy: 0)
expect(concentricZoneStack(at: center, frames: [nudgedFive, wide], preferring: nil) == [1, 0],
       "a center a few points off still shares the center")
expect(concentricZoneStack(at: center, frames: [wide, nudgedSixty], preferring: nil).isEmpty,
       "a center far off does not share the center")
expect(concentricZoneStack(at: center, frames: [wide, wide], preferring: nil) == [0, 1],
       "identical frames share a center and keep the layout order")

// Two stacks under the same pointer: the preferred zone's stack wins, then the bigger one, then the innermost
let firstStackSmall = CGRect(x: 200, y: 200, width: 100, height: 100)   // center 250, 250
let firstStackLarge = CGRect(x: 100, y: 100, width: 300, height: 300)   // center 250, 250
let firstStackHuge = CGRect(x: 50, y: 50, width: 400, height: 400)      // center 250, 250
let secondStackSmall = CGRect(x: 230, y: 230, width: 80, height: 80)    // center 270, 270
let secondStackLarge = CGRect(x: 150, y: 150, width: 240, height: 240)  // center 270, 270
let twoStacks = [firstStackSmall, firstStackLarge, secondStackSmall, secondStackLarge]
let insideAll = CGPoint(x: 255, y: 255)
expect(concentricZoneStack(at: insideAll, frames: twoStacks, preferring: nil) == [2, 3],
       "equal-sized stacks: the one with the innermost zone wins")
expect(concentricZoneStack(at: insideAll, frames: twoStacks, preferring: 0) == [0, 1],
       "the stack of the preferred zone wins")
expect(concentricZoneStack(at: insideAll, frames: twoStacks, preferring: 3) == [2, 3],
       "the preferred zone can pick the other stack")
expect(concentricZoneStack(at: insideAll, frames: twoStacks + [firstStackHuge], preferring: nil) == [0, 1, 4],
       "without a preference the stack with more zones wins")
expect(concentricZoneStack(at: insideAll, frames: twoStacks + [firstStackHuge], preferring: 2) == [2, 3],
       "a preference beats the stack size")
expect(concentricZoneStack(at: insideAll, frames: [firstStackSmall], preferring: nil).isEmpty, "a single zone is no stack")
expect(concentricZoneStack(at: insideAll, frames: [], preferring: nil).isEmpty, "no zones, no stack")

// Stepping through the stack
let stack = [2, 1, 0]
expect(nextZoneInCycle(stack: stack, current: 2, step: 1) == 1, "forward moves to the next larger zone")
expect(nextZoneInCycle(stack: stack, current: 0, step: 1) == 2, "forward wraps around to the smallest zone")
expect(nextZoneInCycle(stack: stack, current: 2, step: -1) == 0, "backward wraps around to the largest zone")
expect(nextZoneInCycle(stack: stack, current: 1, step: -1) == 2, "backward moves to the next smaller zone")
expect(nextZoneInCycle(stack: stack, current: nil, step: 1) == 2, "forward without a current zone starts at the smallest")
expect(nextZoneInCycle(stack: stack, current: nil, step: -1) == 0, "backward without a current zone starts at the largest")
expect(nextZoneInCycle(stack: stack, current: 7, step: 1) == 2, "a current zone outside the stack counts as none")
expect(nextZoneInCycle(stack: [], current: nil, step: 1) == nil, "an empty stack has nothing to select")
expect(nextZoneInCycle(stack: [4], current: 4, step: 1) == 4, "a single zone stays selected")

// Cycle state
resetZoneCycle()
expect(cycledZoneIndex == nil, "a reset cycle has no selection")
expect(validCycledZoneIndex(in: [2, 1, 0]) == nil, "no selection means the strategy decides")
cycledZoneIndex = 1
expect(validCycledZoneIndex(in: [2, 1, 0]) == 1, "a selection under the pointer is kept")
expect(validCycledZoneIndex(in: [0]) == nil, "a selection the pointer left is dropped")
expect(cycledZoneIndex == nil, "dropping an invalid selection clears it")
cycledZoneIndex = 2
resetZoneCycle()
expect(cycledZoneIndex == nil, "reset clears the selection")

// Dwell: resting over a stack starts cycling by itself
let rest = CGPoint(x: 500, y: 500)
var cycler = ZoneDwellCycler()
expect(cycler.update(now: 0, pointer: rest, stackCount: 3) == .none, "the first sample only starts the dwell")
expect(cycler.update(now: 0.29, pointer: rest, stackCount: 3) == .none, "nothing happens before the start delay")
expect(cycler.update(now: 0.31, pointer: rest, stackCount: 3) == .step, "the first step comes after the start delay")
expect(cycler.update(now: 1.0, pointer: rest, stackCount: 3) == .none, "nothing happens between steps")
expect(cycler.update(now: 1.15, pointer: rest, stackCount: 3) == .step, "later steps follow the step interval")
expect(cycler.update(now: 2.0, pointer: rest, stackCount: 3) == .step, "cycling keeps going while the pointer rests")

// Small movement is jitter, anchored to where the pointer came to rest
expect(cycler.update(now: 2.1, pointer: CGPoint(x: 505, y: 503), stackCount: 3) == .none, "jitter within the tolerance is ignored")
expect(cycler.update(now: 2.85, pointer: CGPoint(x: 505, y: 503), stackCount: 3) == .step, "jitter does not restart the cycle")
expect(cycler.update(now: 2.9, pointer: CGPoint(x: 509, y: 500), stackCount: 3) == .reset, "drifting beyond the tolerance from the rest point is movement")

// Movement drops the selection and restarts the dwell
let elsewhere = CGPoint(x: 300, y: 300)
expect(cycler.update(now: 3.0, pointer: elsewhere, stackCount: 3) == .none, "after a reset the dwell starts over")
expect(cycler.update(now: 3.25, pointer: elsewhere, stackCount: 3) == .none, "the start delay applies again")
expect(cycler.update(now: 3.31, pointer: elsewhere, stackCount: 3) == .step, "cycling resumes after the start delay")

// Moving before anything was cycled has nothing to reset
var freshCycler = ZoneDwellCycler()
expect(freshCycler.update(now: 0, pointer: rest, stackCount: 3) == .none, "fresh cycler starts the dwell")
expect(freshCycler.update(now: 0.1, pointer: elsewhere, stackCount: 3) == .none, "moving before the first step does not reset")

// A single zone has nothing to cycle
var singleZoneCycler = ZoneDwellCycler()
expect(singleZoneCycler.update(now: 0, pointer: rest, stackCount: 1) == .none, "a single zone starts no dwell step")
expect(singleZoneCycler.update(now: 5, pointer: rest, stackCount: 1) == .none, "a single zone never steps")
expect(singleZoneCycler.update(now: 5.2, pointer: rest, stackCount: 3) == .none, "the dwell counts from when the stack appeared")
expect(singleZoneCycler.update(now: 5.35, pointer: rest, stackCount: 3) == .step, "then the start delay applies")

// Explicit reset forgets the rest point
cycler.reset()
expect(cycler.update(now: 10, pointer: elsewhere, stackCount: 3) == .none, "after reset the next sample starts a dwell")

print("OK: \(checks) checks passed")
