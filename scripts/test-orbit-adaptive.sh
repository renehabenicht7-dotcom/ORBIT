#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^\/\/ BEGIN ORBIT ADAPTIVE BUDGET/,/^\/\/ END ORBIT ADAPTIVE BUDGET/p' Sources/Render/MetalVideoRenderer.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
func sample(_ t: Double, _ g: Double = 7, _ p: Double = 9) -> OrbitBudgetSample { .init(at: t, gpuMs: g, p95Ms: p) }
var b = OrbitAdaptiveBudget()
precondition(!b.evaluate(now: 0, sample: nil, pressure: false))
precondition(!b.evaluate(now: 2, sample: sample(2), pressure: false))
for i in 0..<120 { precondition(!b.evaluate(now: 2 + Double(i)/60, sample: sample(2), pressure: false)) }
precondition(b.evaluate(now: 4, sample: sample(4), pressure: false))
precondition(!b.evaluate(now: 6, sample: sample(6, 8, 14), pressure: false))
precondition(!b.evaluate(now: 8, sample: sample(8), pressure: false))
precondition(!b.evaluate(now: 20, sample: sample(20), pressure: false))
precondition(!b.evaluate(now: 22, sample: sample(22), pressure: false))
precondition(b.evaluate(now: 24, sample: sample(24), pressure: false))
precondition(!b.evaluate(now: 24.01, sample: sample(24), pressure: true))
precondition(!b.evaluate(now: 25, sample: sample(24), pressure: false))
precondition(!b.evaluate(now: 40, sample: sample(40), pressure: false))
precondition(b.evaluate(now: 42, sample: sample(42), pressure: false))
precondition(!b.evaluate(now: 48, sample: sample(42), pressure: false))
precondition(!b.evaluate(now: 49, sample: sample(49, .nan, 8), pressure: false))
precondition(!b.evaluate(now: 50, sample: sample(51), pressure: false))
print("ORBIT adaptive policy: 135 assertions passed")
SWIFT
swift "$work/main.swift"
python3 scripts/orbit-export-cleanvision.py scripts/orbit-cleanvision-v1.json "$work/check.mlmodel"
cmp scripts/orbit-cleanvision-v1.mlmodel "$work/check.mlmodel"
python3 - <<'PYTHON'
import pathlib,re,base64
s=pathlib.Path('Sources/UI/RootView.swift').read_text()
a=re.search(r'private static let encodedModel = "([A-Za-z0-9+/=]+)"',s)
assert a and base64.b64decode(a.group(1))==pathlib.Path('scripts/orbit-cleanvision-v1.mlmodel').read_bytes()
print('Core ML model file, embedded bytes and deterministic exporter match.')
PYTHON
