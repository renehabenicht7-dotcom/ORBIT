#!/usr/bin/env bash
# Exercises the production classifier and production counter deltas with synthetic WebRTC snapshots.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sed '/^import WebRTC$/d' "$root/Sources/Streaming/StreamStats.swift" > "$tmp/Stats.swift"
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
final class RTCStatistics {
    let type = "inbound-rtp"
    let values: [String: NSObject]
    let timestamp_us: Double
    init(_ t: Double, _ frames: Int, _ dropped: Int, _ lost: Int, _ received: Int) {
        timestamp_us = t * 1_000_000
        values = ["kind": "video" as NSString, "framesDecoded": NSNumber(value: frames),
                  "bytesReceived": NSNumber(value: received * 800), "framesDropped": NSNumber(value: dropped),
                  "packetsLost": NSNumber(value: lost), "packetsReceived": NSNumber(value: received)]
    }
}
final class RTCStatisticsReport {
    let statistics: [String: RTCStatistics]
    init(_ entries: [String: RTCStatistics]) { statistics = entries }
}
func log(_ scope: String, _ message: String) {}
final class DiagnosticsRecorder {
    static var current: DiagnosticsRecorder? { nil }
    func event(_ name: String, _ fields: [String: Any]) {}
}
func sample(_ decoded: Double = 60, _ drops: Double? = 0, _ lost: Double? = 0, _ freezes: Int = 0) -> ConnectionSample {
    ConnectionSample(seconds: 1, decoded: decoded, dropped: drops, lost: lost, received: 300, freezes: freezes)
}
func live(_ samples: [ConnectionSample]) -> ConnectionDiagnosis {
    ConnectionDiagnosis(stage: .live, home: true, samples: samples)
}
let good = Array(repeating: sample(), count: 4)
precondition(live([]).finding == .insufficient)
precondition(live(Array(good.dropFirst())).finding == .insufficient)
precondition(live(good).finding == .quiet)
precondition(live(Array(repeating: sample(0), count: 5)).finding == .noVideo)
precondition(live(good + [sample(60, 4, nil)]).finding == .imageBreaks)
precondition(live(good + [sample(60, 0, 100, 1)]).finding == .lossWithBreaks)
precondition(live(good + [sample(60, 0, 100)]).finding == .quiet)
precondition(live(good).checks(for: .television).first?.id == "tv")
precondition(live(good).checks(for: .controls).first?.id == "controls")
precondition(ConnectionDiagnosis(stage: .setup, home: false, samples: []).checks(for: .picture).first?.id == "cloud")
precondition(ConnectionDiagnosis(stage: .transport, home: true, samples: []).checks(for: .picture).first?.id == "xbox")
precondition(ConnectionDiagnosis(stage: .interrupted, home: true, samples: []).finding == .interrupted)

let sampler = StatsSampler()
func report(_ t: Double, _ frames: Int, _ dropped: Int, _ lost: Int, _ received: Int, _ id: String = "v") -> RTCStatisticsReport {
    RTCStatisticsReport([id: RTCStatistics(t, frames, dropped, lost, received)])
}
precondition(sampler.sample(report(1, 200, 8, 10, 500)).connectionSample == nil)
let fresh = sampler.sample(report(2, 260, 11, 12, 800)).connectionSample!
precondition(fresh.decoded == 60 && fresh.dropped == 3 && fresh.lost == 2 && fresh.received == 300)
let corrected = sampler.sample(report(3, 320, 11, 11, 1100)).connectionSample!
precondition(corrected.lost == nil && corrected.dropped == 0)
precondition(sampler.sample(report(4, 20, 2, 2, 100, "new")).connectionSample == nil)
precondition(sampler.sample(report(8, 100, 4, 4, 800, "new")).connectionSample == nil)
precondition(sampler.sample(RTCStatisticsReport([:])).connectionSample == nil)
precondition(sampler.sample(report(9, 150, 6, 6, 900, "new")).connectionSample == nil)
print("Connection diagnosis: classifications, safe checks, deltas and discontinuities: PASS")
SWIFT
"${SWIFTC:-swiftc}" -module-cache-path "$tmp/modules" "$root/Sources/Streaming/ConnectionDiagnosis.swift" "$tmp/Stats.swift" "$tmp/main.swift" -o "$tmp/connection-diagnosis"
"$tmp/connection-diagnosis"
