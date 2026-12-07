#!/usr/bin/env bash
# Exercises the same detector, region guard and real-frame phase rule used in Metal output.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
{
  echo 'import Foundation'
  sed -n '/^struct LumaImage {/,/^extension RGBAImage {/p' Sources/Render/SpatialFillEngine.swift | sed '$d'
  grep '^typealias SpatialFillCellFeature =' Sources/Render/SpatialFillAltAnalysis.swift
  cat Sources/Render/SpatialFillHUD.swift
  cat <<'SWIFT'
func check(_ value: @autoclosure () -> Bool, _ why: String) {
    guard value() else { fatalError(why) }
}
let left = HUDBox(x0: 0.02, y0: 0.78, x1: 0.16, y1: 0.95)
let right = HUDBox(x0: 0.84, y0: 0.02, x1: 0.97, y1: 0.14)
check(TurboHUDMask.select([left, right]) == [left, right], "small edge regions survive")
check(TurboHUDMask.select([HUDBox(x0: 0.4, y0: 0.4, x1: 0.5, y1: 0.5)]).isEmpty, "center scenery stays untouched")
check(TurboHUDMask.select([HUDBox(x0: 0, y0: 0, x1: 0.5, y1: 0.8)]).isEmpty, "large menus create no mask")
check(TurboHUDMask.select(Array(repeating: left, count: 4)).isEmpty, "draw-count budget fails closed")
let wide = HUDBox(x0: 0, y0: 0, x1: 0.3, y1: 0.24)
check(TurboHUDMask.select([wide, wide]).isEmpty, "total protected area stays bounded")
check(TurboHUDMask.select([HUDBox(x0: .nan, y0: 0, x1: 0.2, y1: 0.2)]).isEmpty, "invalid rectangles fail closed")
check(TurboHUDMask.usesPrevious(at: 0.33) && !TurboHUDMask.usesPrevious(at: 0.5) && !TurboHUDMask.usesPrevious(at: 0.67), "copy from closest original; ties use current")

func scene(_ background: Float) -> LumaImage {
    var image = LumaImage(width: 128, height: 72)
    for y in 0..<72 {
        for x in 0..<128 {
            image[x, y] = (5..<18).contains(x) && (57..<67).contains(y)
                ? ((x / 2 + y / 2).isMultiple(of: 2) ? 0.0 : 1.0)
                : background
        }
    }
    return image
}
let detector = SpatialFillHUD()
for _ in 0..<14 { _ = detector.update(scene(0.25), dt: 0.125) }
check(detector.boxes.isEmpty, "motionless background does not manufacture evidence")
for i in 0..<14 { _ = detector.update(scene(i.isMultiple(of: 2) ? 0.25 : 0.75), dt: 0.125) }
let confirmed = TurboHUDMask.select(detector.boxes)
check(confirmed.contains { $0.x0 < 0.13 && $0.y1 > 0.78 }, "stationary corner pattern gets a bounded mask in moving scenery")
detector.reset()
check(detector.boxes.isEmpty && detector.update(scene(0.8), dt: 0).isEmpty, "scene reset clears all masks")
print("Turbo HUD guard: 10 checks passed")
SWIFT
} > "$temp/main.swift"
"${SWIFTC:-swiftc}" "$temp/main.swift" -o "$temp/test-turbo-hud"
"$temp/test-turbo-hud"
