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
  sed -n '/^\/\/ BEGIN TURBO DISPLAY GUARD/,/^\/\/ END TURBO DISPLAY GUARD/p' Sources/Render/MetalVideoRenderer.swift
  sed -n '/^\/\/ BEGIN FRAME MODEL WARMUP/,/^\/\/ END FRAME MODEL WARMUP/p' Sources/Render/FrameGenerator.swift
  sed -n '/^\/\/ BEGIN TURBO INTERPOLATION DEADLINE/,/^\/\/ END TURBO INTERPOLATION DEADLINE/p' Sources/Render/FrameGenerator.swift
  cat <<'SWIFT'
func check(_ condition: @autoclosure () -> Bool, _ why: String) {
    guard condition() else { fatalError(why) }
}
check(TurboPendingFramePriority.offer(pendingIsGenerated: false, incomingIsGenerated: true, protectsOriginals: true) == .keepOriginal, "Turbo retains queued real frame")
check(TurboPendingFramePriority.offer(pendingIsGenerated: true, incomingIsGenerated: false, protectsOriginals: true) == .replace, "the newer original gets the slot")
check(TurboPendingFramePriority.offer(pendingIsGenerated: nil, incomingIsGenerated: true, protectsOriginals: true) == .replace, "an idle slot may still show interpolation")
check(TurboPendingFramePriority.offer(pendingIsGenerated: false, incomingIsGenerated: false, protectsOriginals: true) == .replace, "always keep the latest original")
check(TurboPendingFramePriority.offer(pendingIsGenerated: false, incomingIsGenerated: true, protectsOriginals: false) == .replace, "other modes retain their prior behavior")
func report(_ guardState: inout TurboDisplayGuard, at time: Double,
            submitted: Int = 301, dropped: Int, spacing: Double, shown: Int = 150,
            unconfirmed: Int = 0, seconds: Double = 5, canTrim: Bool = false) -> TurboDisplayGuard.Transition? {
    guardState.observe(seconds: seconds, submitted: submitted,
                       dropped: dropped, shownIntervals: shown, shownMeanMs: spacing,
                       unconfirmedIntervals: unconfirmed, canTrimScale: canTrim, at: time)
}
var display = TurboDisplayGuard()
// Measured 05:01:09 window: this exact near-60-in / near-30-out pattern must trip immediately.
check(report(&display, at: 5, dropped: 152, spacing: 33.8) == .useOriginals, "live severe overwrite pattern")
check(display.protectsDisplay, "automatic display-tick route latches")
for i in [10.0, 15, 20] {
    check(report(&display, at: i, dropped: 12, spacing: 17.4, shown: 287) == nil, "minimum cooldown")
}
check(report(&display, at: 25, dropped: 12, spacing: 17.4, shown: 287) == .retryTurbo, "one retry after sustained recovery")
check(report(&display, at: 30, dropped: 147, spacing: 33.3) == .useOriginals, "same failure returns to originals")
for i in [35.0, 40, 45, 50, 55] {
    check(report(&display, at: i, dropped: 12, spacing: 17.4, shown: 287) == nil, "no bouncing after second failure")
}
display = TurboDisplayGuard()
check(report(&display, at: 5, submitted: 150, dropped: 100, spacing: 33) == nil, "do not misread native 30 fps display cadence")
check(report(&display, at: 10, dropped: 152, spacing: 33.8, unconfirmed: 150) == nil, "do not trust unconfirmed output")
check(report(&display, at: 15, dropped: 152, spacing: 33.8, seconds: 13) == nil, "ignore background gaps")
check(report(&display, at: 20, dropped: 80, spacing: 28) == nil, "moderate incident needs confirmation")
check(report(&display, at: 25, dropped: 85, spacing: 27) == .useOriginals, "sustained moderate incident")
display = TurboDisplayGuard()
check(report(&display, at: 5, submitted: 150, dropped: 74, spacing: 66.7, shown: 75) == .useOriginals, "detect a real 30-to-15 collapse")
var balanced = TurboDisplayGuard()
check(TurboDisplayGuard.nearNativeScale(sourceW: 1920, sourceH: 1080, targetW: 2096, targetH: 1179),
      "the small 1080p upscale from the reported run qualifies")
check(!TurboDisplayGuard.nearNativeScale(sourceW: 1280, sourceH: 720, targetW: 1920, targetH: 1080),
      "do not replace effective 1.5x upscaling")
check(!TurboDisplayGuard.nearNativeScale(sourceW: 1920, sourceH: 1080, targetW: 1920, targetH: 1080),
      "native size cannot gain anything from bypassing")
check(report(&balanced, at: 5, dropped: 152, spacing: 33.8, canTrim: true) == .useOriginals && !balanced.trimsScale,
      "drop interpolation first without touching scaling")
check(report(&balanced, at: 10, dropped: 151, spacing: 33.4, canTrim: true) == nil,
      "one window cannot lower scale quality")
check(report(&balanced, at: 15, dropped: 151, spacing: 33.5, canTrim: true) == .reduceNearNativeScale,
      "two bad windows with originals allow the small compromise")
for i in [20.0, 25, 30] {
    check(report(&balanced, at: i, dropped: 12, spacing: 17.4, shown: 287, canTrim: true) == nil,
          "keep the reduced workload for the cooldown")
}
check(report(&balanced, at: 35, dropped: 12, spacing: 17.4, shown: 287, canTrim: true) == .restoreScale &&
      !balanced.trimsScale && balanced.protectsDisplay, "restore scaling before frame generation")
for i in [40.0, 45, 50] {
    check(report(&balanced, at: i, dropped: 12, spacing: 17.4, shown: 287, canTrim: true) == nil,
          "test restored scaler before adding the second load")
}
check(report(&balanced, at: 55, dropped: 12, spacing: 17.4, shown: 287, canTrim: true) == .retryTurbo,
      "only one generation retry after both stages recovered")
print("Balanced preset: staged intervention, near-native limit and staged recovery: PASS")

print("Turbo display guard: real-log window, cooldown, retry, confirmation and slow source: PASS")

var deadline = TurboInterpolationDeadline()
check(deadline.slots([2, 1], now: 0, originalDue: 0.04, spacing: 0.0167) == [2, 1], "startup can configure and measure the model")
for (i, seconds) in [0.010, 0.011, 0.014].enumerated() { deadline.record(seconds: seconds, at: 1 + Double(i) * 0.01) }
check(deadline.slots([2, 1], now: 1.05, originalDue: 1.084, spacing: 0.0167) == [1], "skip a late early slot but retain a usable later one")
check(deadline.slots([1], now: 1.10, originalDue: 1.127, spacing: 0.0167).isEmpty, "skip the whole batch when it cannot make the deadline")
check(deadline.slots([1], now: 3.10, originalDue: 3.127, spacing: 0.0167) == [1], "one bounded recovery probe")
check(deadline.slots([1], now: 3.12, originalDue: 3.147, spacing: 0.0167).isEmpty, "do not retry on successive late frames")
check(deadline.slots([1], now: 5.2, originalDue: 5.219, spacing: 0.0167).isEmpty, "never probe with a nearly exhausted real frame deadline")
deadline.record(seconds: .nan, at: 5.3)
check(deadline.slots([1], now: 5.4, originalDue: 5.435, spacing: 0.0167) == [1], "non-finite sample cannot poison normal scheduling")
print("Turbo preflight: early skip, partial batch, recovery cap and initial model setup: PASS")

var warmup = FrameModelWarmup()
var warmupGovernor = TurboFrameGovernor()
check(warmup.recordSuccessfulBatch(), "the first real-picture batch is warm-up")
for i in 1...3 {
    if !warmup.recordSuccessfulBatch() { warmupGovernor.record(milliseconds: 14, at: Double(i)) }
}
check(warmupGovernor.route(at: 3, pressure: .normal) == .interpolate(.fast), "warm-up cannot count as a fourth slow sample")
if !warmup.recordSuccessfulBatch() { warmupGovernor.record(milliseconds: 14, at: 4) }
let cooldown = TurboFrameGovernor.Route.passthrough("interpolation cooling down at fixed resolution")
check(warmupGovernor.route(at: 4, pressure: .normal) == cooldown, "sustained slow batches pause instead of swapping models")
var replacement = FrameModelWarmup()
check(replacement.recordSuccessfulBatch() && !replacement.recordSuccessfulBatch(), "a replacement model gets exactly one warm-up sample")
check(warmupGovernor.route(at: 4, pressure: .critical) == .passthrough("thermal protection"), "heat protection unchanged")
print("Turbo warm-up: first model sample filtered; real performance and heat protection preserved: PASS")

var governor = TurboFrameGovernor()
check(governor.route(at: 0, pressure: .normal) == .interpolate(.fast), "fixed 720p model")
for i in 1...4 { governor.record(milliseconds: 14, at: Double(i)) }
check(governor.route(at: 5, pressure: .normal) == cooldown, "sustained slow batches pause")
check(governor.route(at: 8.999, pressure: .normal) == cooldown, "no immediate retry")
check(governor.route(at: 9, pressure: .normal) == .interpolate(.fast), "retry uses the unchanged model")
check(governor.route(at: 35, pressure: .critical) == .passthrough("thermal protection"), "critical heat bypasses the interpolator")
check(governor.route(at: 36, pressure: .normal) == cooldown, "heat must subside before retry")
check(governor.route(at: 40, pressure: .normal) == .interpolate(.fast), "thermal recovery retains resolution")
check(governor.route(at: 41, pressure: .elevated) == .passthrough("thermal protection"), "elevated temperature pauses without a smaller model")
governor = TurboFrameGovernor()
governor.recordBacklog(at: 1)
check(governor.route(at: 1, pressure: .normal) == cooldown, "backlog pauses without a lower model")
check(governor.route(at: 6, pressure: .normal) == .interpolate(.fast), "retry after queue pressure keeps 720p")
check(TurboPendingFramePriority.offer(pendingIsGenerated: false, incomingIsGenerated: false, protectsOriginals: true, pendingRepeat: false, incomingRepeat: true) == .keepOriginal, "a known repeat cannot displace a known new Xbox frame")
check(TurboPendingFramePriority.offer(pendingIsGenerated: false, incomingIsGenerated: false, protectsOriginals: true, pendingRepeat: false, incomingRepeat: nil) == .replace, "unclassified Xbox frames are not treated as repeats")
check(TurboPendingFramePriority.offer(pendingIsGenerated: false, incomingIsGenerated: false, protectsOriginals: true, pendingRepeat: true, incomingRepeat: false) == .replace, "new Xbox content supersedes a repeat")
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

# Exercise the exact scalar helper from the Metal shader on the host. This tests bounds, not GPU speed.
{
  cat <<'CPP'
#include <algorithm>
#include <cassert>
#include <cmath>

using std::clamp;
using std::min;
static float smoothstep(float low, float high, float value) {
    float x = clamp((value - low) / (high - low), 0.0f, 1.0f);
    return x * x * (3.0f - 2.0f * x);
}
CPP
  sed -n '/^\/\/ BEGIN FINE DETAIL POLICY/,/^\/\/ END FINE DETAIL POLICY/p' Sources/Render/Shaders.metal
  cat <<'CPP'
int main() {
    // At GTA's nominal strength, small existing texture gets boosted but quantization noise does not.
    assert(fine_detail_delta(0.52f, 0.50f, 0.45f, 0.55f, 0.04f) > 0.010f);
    assert(fine_detail_delta(0.48f, 0.50f, 0.45f, 0.55f, 0.04f) < -0.010f);
    assert(fine_detail_delta(0.501f, 0.500f, 0.499f, 0.502f, 0.04f) == 0.0f);
    assert(fine_detail_delta(0.52f, 0.50f, 0.45f, 0.55f, 0.00f) == 0.0f);
    // Text and bright HUD boundaries cannot sprout halos beyond the local range.
    assert(fine_detail_delta(0.90f, 0.40f, 0.10f, 0.90f, 0.20f) == 0.0f);
    assert(fine_detail_delta(0.10f, 0.60f, 0.10f, 0.90f, 0.20f) == 0.0f);
    for (int lo = 0; lo < 100; lo += 5) {
        for (int hi = lo; hi <= 100; hi += 5) {
            for (int y = lo; y <= hi; ++y) {
                for (int mean = lo; mean <= hi; mean += 3) {
                    const float l = lo / 100.0f, h = hi / 100.0f, c = y / 100.0f;
                    const float delta = fine_detail_delta(c, mean / 100.0f, l, h, 0.15f);
                    assert(std::isfinite(delta) && std::abs(delta) <= 6.0f / 255.0f + 1e-6f);
                    assert(c + delta >= l - 1e-6f && c + delta <= h + 1e-6f);
                }
            }
        }
    }
}
CPP
} >"$temp/turbo-fine-detail.cpp"
"${CXX:-c++}" -std=c++17 -O2 "$temp/turbo-fine-detail.cpp" -o "$temp/turbo-fine-detail"
"$temp/turbo-fine-detail"
echo 'Turbo fine details: boost, quantization gate, local range and maximum delta: PASS'
