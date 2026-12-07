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
  sed -n '/^\/\/ BEGIN FRAME CALLBACK WAIT/,/^\/\/ END FRAME CALLBACK WAIT/p' "$source"
  sed -n '/^\/\/ BEGIN FRAME WORK WATCHDOG/,/^\/\/ END FRAME WORK WATCHDOG/p' "$source"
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
let delivered = FrameCallbackWait()
let first = delivered.submit()
let second = delivered.submit()
first(nil)
first("duplicate must be ignored")
check(delivered.wait(until: .now()) == .timedOut, "duplicate cannot finish a different pending ticket")
second(nil)
check(delivered.wait(until: .now()) == .complete, "both genuine callbacks complete the batch")
let rejected = FrameCallbackWait()
let rejectedFinish = rejected.submit()
rejectedFinish("framework error")
check(rejected.wait(until: .now()) == .failed("framework error"), "callback error is forwarded")
let late = FrameCallbackWait()
let lateFinish = late.submit()
check(late.wait(until: .now() + .milliseconds(10)) == .timedOut, "missing callback has a bounded wait")
let fresh = FrameCallbackWait()
let freshFinish = fresh.submit()
lateFinish(nil)
check(fresh.wait(until: .now()) == .timedOut, "late callback cannot affect the next batch")
freshFinish(nil)
let absent = FrameCallbackWait()
_ = absent.submit()
check(absent.wait(until: .now()) == .timedOut, "never delivered callback does not block the caller")
var watchdog = FrameWorkWatchdog()
check(!watchdog.stalled(at: 100), "idle is not a stall")
watchdog.queued(at: 100)
watchdog.queued(at: 100.125)
check(!watchdog.stalled(at: 100.125), "normal backlog is still allowed")
watchdog.finished(at: 100.125)
check(!watchdog.stalled(at: 100.25), "completing work resets the progress deadline")
watchdog.discardPending()
check(!watchdog.stalled(at: 101), "lifecycle discards work from the previous epoch")

// Block a serial worker and follow the exact watchdog/epoch decisions on the decoder side.
let worker = DispatchQueue(label: "framegen-blocked-test")
let blocked = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
worker.async { blocked.signal(); unblock.wait() }
check(blocked.wait(timeout: .now() + .seconds(1)) == .success, "worker is held during decoder decisions")
var frameEpoch = FrameDeliveryEpoch()
let slowTicket = frameEpoch.current
watchdog.queued(at: 200)
watchdog.queued(at: 200.125)
check(watchdog.tripIfStalled(at: 200.25), "decoder trips while the worker is still blocked")
frameEpoch.invalidate()
watchdog.discardPending()
check(watchdog.bypass, "another original frame must take the direct route")
check(!frameEpoch.accepts(slowTicket), "blocked worker cannot later publish old frames")
watchdog.finished(at: 201)
check(watchdog.bypass && !watchdog.tripIfStalled(at: 202), "late completion cannot re-enable the stalled worker")
unblock.signal()
worker.sync {}
print("Turbo policy, delivery, setup, callback waits and stall bypass: 32 checks passed")
SWIFT
} > "$temp/main.swift"
"${SWIFTC:-swiftc}" "$temp/main.swift" -o "$temp/test-turbo"
"$temp/test-turbo"
