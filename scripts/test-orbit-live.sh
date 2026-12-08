#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^\/\/ BEGIN ORBIT LIVE ADMISSION/,/^\/\/ END ORBIT LIVE ADMISSION/p' Sources/Render/MetalVideoRenderer.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
var p = OrbitLiveAdmission()
for i in 0..<90 { precondition(p.observe(.warming, now: Double(i)/60).strength == 0) }
for i in 0..<29 { precondition(p.observe(.hit, now: 2+Double(i)/60).strength == 0) }
let first = p.observe(.hit, now: 2.5)
precondition(p.active && first.strength > 0 && first.strength < 0.1)
for i in 0..<11 { precondition(p.observe(.hit, now: 2.6+Double(i)/60).strength <= 0.35) }
precondition(p.observe(.hit, now: 3).strength == 0.35)
precondition(p.observe(.miss, now: 3.1).strength == 0)
let stopped = p.observe(.miss, now: 3.2)
precondition(!p.active && stopped.pauseUntil == 18.2)
for i in 0..<60 { precondition(p.observe(.hit, now: 4+Double(i)/60).strength == 0) }
for i in 0..<29 { precondition(p.observe(.miss, now: 19+Double(i)/60).strength == 0) }
precondition(p.observe(.miss, now: 19.5).pauseUntil == 34.5)
for i in 0..<30 { precondition(p.observe(.hit, now: 20+Double(i)/60).strength == 0) }
for i in 0..<28 { precondition(p.observe(.hit, now: 35+Double(i)/60).strength == 0) }
precondition(p.observe(.miss, now: 35.5).strength == 0)
precondition(p.observe(.miss, now: 35.6).strength == 0)
precondition(p.active)
precondition(p.observe(.unsupported, now: 36).strength == 0 && !p.active)
precondition(p.observe(.hit, now: .nan).strength == 0)
print("ORBIT live admission: warmup, 28/30 gate, fade, misses, cooldown and unsupported checks passed")
SWIFT
swift "$work/main.swift"
python3 scripts/orbit-export-cleanvision-live.py scripts/orbit-cleanvision-v1.json "$work/check.mlmodel"
cmp scripts/orbit-cleanvision-live.mlmodel "$work/check.mlmodel"
python3 - <<'PYTHON'
import pathlib,re,base64
s=pathlib.Path('Sources/Render/MetalVideoRenderer.swift').read_text()
a=re.search(r'private static let encodedModel = "([A-Za-z0-9+/=]+)"',s)
assert a and base64.b64decode(a.group(1))==pathlib.Path('scripts/orbit-cleanvision-live.mlmodel').read_bytes()
print('Live model bytes and exporter match.')
PYTHON
