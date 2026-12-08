#!/usr/bin/env bash
# Runs just the production telemetry types, without an Apple SDK or device.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
source="$root/Sources/Render/MetalVideoRenderer.swift"
{
  printf 'import Foundation\n'
  awk '/^struct IntervalStats:/{emit=1} /^\/\/\/ What happened to/{emit=0} emit' "$source"
  awk '/^final class TurboDiagnosticsMeter:/{emit=1} /^\/\/\/ Smooth frame pacing:/{emit=0} emit' "$source"
  cat <<'SWIFT'
func expect(_ text: String, _ fragment: String, _ line: Int = #line) {
    precondition(text.contains(fragment), "line \(line): missing \(fragment) in \(text)")
}

let meter = TurboDiagnosticsMeter()
expect(meter.summary(at: 100), "waiting for")
meter.decoded(at: 100, repeated: nil)
meter.decoded(at: 100.017, repeated: false)
meter.decoded(at: 100.034, repeated: true)
meter.decoded(at: 100.051, repeated: false)
expect(meter.summary(at: 104.999), "sampling first")
// These callback arrivals deliberately do not match presentation order.
meter.staged(at: 100.065, arrived: 100.051, queued: 100.055, started: 100.060, drawableWait: 0.003)
meter.completedGPU(submitted: 100.065, start: 100.067, end: 100.074)
meter.completedGPU(submitted: 100.051, start: 0, end: 100.074)
meter.queueDrop(at: 100.070, repeated: false)
meter.queueDrop(at: 100.071, repeated: true)
meter.queueDrop(at: 100.072, repeated: nil)
meter.missedDrawable(at: 100.070)
meter.presented(at: 100.090, arrived: 100.051, generated: false, repeated: false, submitted: 100.065, target: 100.083)
meter.presented(at: 100.057, arrived: 100.017, generated: false)
meter.presented(at: 100.074, arrived: 100.034, generated: true)
meter.presented(at: 0, arrived: 100.034, generated: true)
let result = meter.summary(at: 105)
expect(result, "Decoded 0.8 fps")
expect(result, "Unique est. 0.4 fps (1 repeats, 1 unclassified)")
expect(result, "Presented 0.6 fps (2 real / 1 generated)")
expect(result, "Cadence p95 17.0 ms")
expect(result, "App pipeline delay p95 40.0 ms")
expect(result, "Known new shown: 1; Pending drops (new/repeat/unknown): 1/1/1")
expect(result, "Missing drawable after dequeue: 1")
expect(result, "decoded→queued 4.0 ms, queued→render 5.0 ms, render→submit 5.0 ms, drawable wait 3.0 ms")
expect(result, "submit→GPU 2.0 ms, GPU work 7.0 ms, submit→shown 25.0 ms, requested target→shown 7.0 ms")
expect(meter.summary(at: 106), result)
// A callback that arrives too late to change the prior window stays out of the next one.
meter.presented(at: 104.9, arrived: 104.85, generated: false)
meter.decoded(at: 106.01, repeated: nil)
meter.presented(at: 0, arrived: 106.01, generated: false)
let missing = meter.summary(at: 110)
expect(missing, "Unique est. n/a")
expect(missing, "Presented n/a fps (0 real / 0 generated)")
expect(missing, "Cadence p95 n/a")
expect(missing, "App pipeline delay p95 n/a")

let dense = TurboDiagnosticsMeter()
dense.decoded(at: 200, repeated: nil)
for idx in 0..<1500 {
    let time = 200 + Double(idx + 1) / 300
    dense.presented(at: time, arrived: time - 0.001, generated: false)
}
expect(dense.summary(at: 205), "1500 real / 0 generated")
print("Turbo telemetry: classification, confirmed presentations, order, p95, rollover, sample cap: PASS")
SWIFT
} >"$tmp/main.swift"
"${SWIFTC:-swiftc}" -module-cache-path "$tmp/modules" "$tmp/main.swift" -o "$tmp/turbo-telemetry"
"$tmp/turbo-telemetry"
