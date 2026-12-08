#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^\/\/ BEGIN ORBIT ADAPTIVE BUDGET/,/^\/\/ END ORBIT ADAPTIVE BUDGET/p' Sources/Render/MetalVideoRenderer.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'

var count = 0
func check(_ value: @autoclosure () -> Bool, _ why: String) { count += 1; precondition(value(), why) }
func w(_ t: Double, _ g: Double = 9, _ p: Double = 11.8) -> OrbitBudgetSample { .init(at:t,gpuMs:g,p95Ms:p) }
check(OrbitPerformanceMode.defaultMode == .sustained,"requested default")
check(OrbitPerformanceMode.sustained.keepsGPUAwake,"max keeps GPU warm")
check(!OrbitPerformanceMode.automatic.keepsGPUAwake,"auto avoids extra warmup")
check(OrbitPerformanceMode(rawValue:"unknown") == nil,"invalid preference")
var auto = OrbitAdaptiveBudget()
for i in 1...4 { check(!auto.evaluate(now:Double(i),sample:w(Double(i)),pressure:false),"auto rejects marginal headroom") }
var max = OrbitAdaptiveBudget()
check(!max.evaluate(now:1,sample:w(1),pressure:false,mode:.sustained),"mode change invalidates old window")
check(!max.evaluate(now:2,sample:w(2),pressure:false,mode:.sustained),"first fresh window")
for i in 0..<90 { check(!max.evaluate(now:2+Double(i)/60,sample:w(2),pressure:false,mode:.sustained),"same window cannot reopen") }
check(max.evaluate(now:4,sample:w(4),pressure:false,mode:.sustained),"second fresh window")
check(max.evaluate(now:5,sample:w(5,11,13.8),pressure:false,mode:.sustained),"max continues within limit")
check(!max.evaluate(now:5.1,sample:w(5,11,13.8),pressure:false,mode:.sustained,warm:true),"fair thermal limit applies immediately")
check(!max.evaluate(now:6,sample:w(6,7,9),pressure:false,mode:.automatic),"switch preserves cooldown")
check(!max.evaluate(now:21,sample:w(21,7,9),pressure:false,mode:.automatic),"first stable after cooldown")
check(max.evaluate(now:23,sample:w(23,7,9),pressure:false,mode:.automatic),"auto resumes")
check(!max.evaluate(now:23.1,sample:w(23,7,9),pressure:true,mode:.sustained),"thermal or original protection overrides max")
check(!max.evaluate(now:24,sample:w(24,7,9),pressure:false,mode:.sustained),"pressure cooldown")
check(!max.evaluate(now:39,sample:w(39,7,9),pressure:false,mode:.sustained),"first recovery window")
check(max.evaluate(now:41,sample:w(41,7,9),pressure:false,mode:.sustained),"recovered")
check(!max.evaluate(now:42,sample:w(42,11.5,13),pressure:false,mode:.sustained),"GPU hard limit")
check(!max.evaluate(now:48,sample:w(42,7,9),pressure:false,mode:.sustained),"stale metrics rejected")
check(!max.evaluate(now:49,sample:w(49,.nan,9),pressure:false,mode:.sustained),"invalid metrics rejected")
print("ORBIT R09 performance policy: \(count) checks passed")
SWIFT
swift "$work/main.swift"
