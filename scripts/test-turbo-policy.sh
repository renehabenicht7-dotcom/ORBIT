#!/usr/bin/env bash
# Compile the production policy (no Apple frameworks required) and exercise representative decisions.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
source=Sources/Render/FrameGeneration.swift
{
  echo 'import Foundation'
  sed -n '/^enum FrameGeneration:/,/^}/p' "$source"
  sed -n '/^\/\/ BEGIN FRAME DELIVERY EPOCH/,/^\/\/ END FRAME DELIVERY EPOCH/p' "$source"
  sed -n '/^\/\/ BEGIN TURBO POLICY/,/^\/\/ END TURBO POLICY/p' "$source"
  cat <<'SWIFT'
func check(_ condition: @autoclosure () -> Bool, _ why: String) {
    guard condition() else { fatalError(why) }
}
var governor = TurboFrameGovernor()
check(governor.route(at: 0, pressure: .normal) == .interpolate(.fast), "default profile")
for i in 1...4 { governor.record(milliseconds: 14, at: Double(i)) }
check(governor.route(at: 5, pressure: .normal) == .interpolate(.fastest), "sustained slow batches lower the profile")
for _ in 1...60 { governor.record(milliseconds: 6, at: 20) }
check(governor.route(at: 33, pressure: .normal) == .interpolate(.fastest), "cooldown prevents oscillation")
check(governor.route(at: 34, pressure: .normal) == .interpolate(.fast), "sustained recovery restores profile")
check(governor.route(at: 35, pressure: .critical) == .passthrough("thermal protection"), "critical heat bypasses the interpolator")
check(governor.route(at: 36, pressure: .normal) == .interpolate(.fastest), "after a thermal stop, resume at lower quality")
governor = TurboFrameGovernor()
governor.recordBacklog(at: 1)
check(governor.route(at: 1, pressure: .normal) == .interpolate(.fastest), "backlog lowers quality")
var rtp = UInt32.max - 500
governor = TurboFrameGovernor()
for _ in 0...24 { governor.recordCadence(rtp: rtp, repeated: false); rtp &+= 1500 }
check(governor.route(at: 1, pressure: .normal) == .passthrough("stream already near 60 fps"), "native cadence survives RTP wrap")
governor.recordCadence(rtp: rtp, repeated: true); rtp &+= 1500
check(governor.route(at: 1, pressure: .normal) == .passthrough("stream already near 60 fps"), "an isolated interruption does not flip the route")
governor.recordCadence(rtp: rtp, repeated: false); rtp &+= 1500
governor.recordCadence(rtp: rtp, repeated: true)
check(governor.route(at: 2, pressure: .normal) == .interpolate(.fast), "a repeated 30 fps stream re-enables interpolation")
governor.recordCadence(rtp: rtp &+ 50_000, repeated: false)
check(governor.route(at: 3, pressure: .normal) == .interpolate(.fast), "a stream timestamp jump clears cadence evidence")
var delivery = FrameDeliveryEpoch()
let reservedBeforeSwitch = delivery.current
check(delivery.accepts(reservedBeforeSwitch), "same-mode frames remain valid")
delivery.invalidate()
let reservedBeforePause = delivery.current
check(!delivery.accepts(reservedBeforeSwitch) && delivery.accepts(reservedBeforePause), "switch rejects already running old frame")
delivery.invalidate()
delivery.invalidate()
check(!delivery.accepts(reservedBeforePause) && delivery.accepts(delivery.current), "suspend and resume cannot revive prior frames")
var setup = FrameDeliveryEpoch()
setup.invalidate()
let first720 = setup.current
setup.invalidate()
let pending576 = setup.current
check(!setup.accepts(first720) && setup.accepts(pending576), "obsolete asynchronous setup cannot replace the requested format")
setup.invalidate()
let second720 = setup.current
check(!setup.accepts(first720) && !setup.accepts(pending576) && setup.accepts(second720),
      "returning to the same format allows only the latest setup ticket")
setup.invalidate()
check(!setup.accepts(second720), "reset rejects a setup that was still running")
print("Turbo policy, delivery and setup: 17 checks passed")
SWIFT
} > "$temp/main.swift"
"${SWIFTC:-swiftc}" "$temp/main.swift" -o "$temp/test-turbo"
"$temp/test-turbo"
