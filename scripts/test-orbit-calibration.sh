#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{ printf 'import Foundation\n'; sed -n '\|^// BEGIN ORBIT XBOX LINK POLICY|,\|^// END ORBIT XBOX LINK POLICY|p' Sources/Streaming/StreamStats.swift; sed -n '\|^// BEGIN ORBIT LAN CALIBRATION|,\|^// END ORBIT LAN CALIBRATION|p' Sources/Streaming/StreamStats.swift; } > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
var checks = 0
func verify(_ b: @autoclosure () -> Bool, _ why: String) { checks += 1; precondition(b(),why) }
verify(OrbitDiscovery.request.count == 16,"request size")
verify(Array(OrbitDiscovery.request) == [221,0,0,10,0,0,0,0,0,0,0,6,0,0,0,2],"documented request")
func sg(_ s:String)->[UInt8] { let b=Array(s.utf8); return [UInt8(b.count/256),UInt8(b.count%256)]+b+[0] }
let payload: [UInt8] = [0,0,0,3,0,1]+sg("Test Xbox")+sg("12345678-1234-1234-1234-123456789012")+[0,0,0,0,0,2,0x30,0]
let packet = Data([0xdd,0x01,UInt8(payload.count/256),UInt8(payload.count%256),0,0]+payload)
verify(OrbitDiscovery.parse(packet) == .init(name:"Test Xbox", flags:3),"valid framing, not authenticated identity")
for i in 0..<packet.count { verify(OrbitDiscovery.parse(packet.prefix(i)) == nil,"truncation") }
var bad=packet; bad[1]=0; verify(OrbitDiscovery.parse(bad)==nil,"wrong type")
bad=packet; bad[3]=0; verify(OrbitDiscovery.parse(bad)==nil,"length mismatch")
func calSample(_ t: Double, full: Bool = true, route: OrbitLinkRoute = .localHosts) -> OrbitLinkSample { .init(at:t,seconds:1,decoded:60,lost:1,received:1000,freezes:0,rtt:6,jitter:1,route:route,fullHD:full) }
var cal = OrbitLinkMonitor()
for t in 1...19 { cal.observe(calSample(Double(t))) }
verify(cal.calibration(now:19,active:.standard)==nil,"short window")
cal.observe(calSample(20))
let rec=cal.calibration(now:20,active:.standard)!
verify(rec.valid && rec.seconds == 20 && rec.fps == 60,"valid 1080 window")
verify(cal.calibration(now:24,active:.standard)==nil,"stale")
cal.observe(calSample(21,full:false)); verify(cal.calibration(now:21,active:.standard)==nil,"not full HD")
cal.observe(calSample(22)); verify(cal.calibration(now:22,active:.standard)==nil,"resolution change resets contiguous window")
cal.observe(calSample(23,route:.relay)); verify(cal.calibration(now:23,active:.standard)==nil,"route change")
let encoded=try! JSONEncoder().encode(Array(repeating:rec,count:70))
verify(OrbitCalibrationStore.decode(encoded).count==60,"bounded history")
verify(OrbitCalibrationStore.decode(Data([0,1,2])).isEmpty,"corrupt history")
verify(OrbitCalibrationStore.summary([rec],route:.localHosts).contains("Standard"),"summary")
verify(OrbitCalibrationStore.summary([rec],route:.relay).contains("Noch keine"),"route isolation")
print("R06: \(checks) discovery and calibration checks passed.")
SWIFT
swift "$work/main.swift"
