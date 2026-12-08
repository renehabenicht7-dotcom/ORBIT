#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{ printf 'import Foundation\n'; sed -n '\|^// BEGIN ORBIT XBOX LINK POLICY|,\|^// END ORBIT XBOX LINK POLICY|p' Sources/Streaming/StreamStats.swift; } > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
func expect(_ condition: @autoclosure () -> Bool, _ why: String) { precondition(condition(), why) }
expect(OrbitLinkRoute.classify(local: "relay", remote: "host", localAddress: "10.0.0.1", remoteAddress: "10.0.0.2") == .relay, "local relay")
expect(OrbitLinkRoute.classify(local: "host", remote: "relay", localAddress: nil, remoteAddress: nil) == .relay, "remote relay")
expect(OrbitLinkRoute.classify(local: "host", remote: "host", localAddress: "192.168.1.1", remoteAddress: "192.168.1.2") == .localHosts, "private host pair")
expect(OrbitLinkRoute.classify(local: "host", remote: "host", localAddress: "192.168.1.1", remoteAddress: "x.local") == .direct, "mDNS unresolved")
expect(OrbitLinkRoute.classify(local: nil, remote: "host", localAddress: nil, remoteAddress: nil) == .unknown, "missing endpoint")
for addr in ["172.16.0.1", "172.31.255.255", "10.0.0.1", "192.168.1.2"] { expect(OrbitLinkRoute.privateIPv4(addr), addr) }
for addr in ["172.15.0.1", "172.32.0.1", "100.64.0.1", "169.254.1.1", "127.0.0.1", "10..0.1", "10.0.0.256", "10.0.0.+1", "8.8.8.8", "fc00::1"] { expect(!OrbitLinkRoute.privateIPv4(addr), addr) }
for p in OrbitLinkProfile.allCases { expect([p.lowLatency, p.rtx, p.timingFeedback, p.maxKbps > 0].filter { $0 }.count == (p == .standard ? 0 : 1), "isolated profile") }
func sample(_ t: Double, route: OrbitLinkRoute = .localHosts, lost: Double = 0, freezes: Int = 0, rtt: Double = 6, jitter: Double = 1) -> OrbitLinkSample { .init(at: t, seconds: 1, decoded: 60, lost: lost, received: 1000, freezes: freezes, rtt: rtt, jitter: jitter, route: route) }
var m = OrbitLinkMonitor()
for t in 1...11 { m.observe(sample(Double(t))) }
expect(m.report(now: 11, active: .standard).contains("Kalibrierung"), "not enough samples")
m.observe(sample(12)); expect(m.report(now: 12, active: .standard).contains("kurzen Puffer"), "stable route advice")
expect(m.report(now: 16, active: .standard).contains("warte"), "stale report")
m.observe(sample(13, route: .relay)); expect(m.report(now: 13, active: .standard).contains("Kalibrierung"), "route reset")
for t in 14...24 { m.observe(sample(Double(t), route: .relay)) }
expect(m.report(now: 24, active: .standard).contains("Relay aktiv"), "relay advice")
m.observe(nil); expect(m.report(now: 24, active: .standard).contains("warte"), "missing sample reset")
for t in 1...12 { m.observe(sample(Double(t), lost: 40, freezes: 1)) }
expect(m.report(now: 12, active: .standard).contains("Paketrettung einzeln"), "loss advice")
m.observe(sample(13, rtt: .nan)); expect(m.report(now: 13, active: .standard).contains("warte"), "NaN rejected")
print("Xbox Link: route, five isolated profiles, calibration, loss, relay and invalid/stale data tests passed.")
SWIFT
swift "$work/main.swift"
