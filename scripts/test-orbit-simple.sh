#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{ printf 'import Foundation\n'; sed -n '/^enum OrbitPictureProfile: String, CaseIterable {$/,/^}$/p' Sources/Render/MetalVideoRenderer.swift; sed -n '/^\/\/ BEGIN ORBIT SIMPLE PRESETS$/,/^\/\/ END ORBIT SIMPLE PRESETS$/p' Sources/Render/MetalVideoRenderer.swift; } > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'

var checks = 0
func expect(_ value: @autoclosure () -> Bool) { checks += 1; precondition(value()) }
expect(OrbitGamePreset.allCases.count == 3)
for p in OrbitGamePreset.allCases {
    expect(OrbitGamePreset.matching(picture:p.picture,bypass:p.bypass) == p)
    expect(p.picture == .balanced || p.picture == .details)
}
for p in OrbitPictureProfile.allCases {
    for bypass in [false,true] {
        let match = OrbitGamePreset.matching(picture:p,bypass:bypass)
        if let match { expect(match.picture == p && match.bypass == bypass) }
        else { expect(p != .balanced && (p != .details || bypass)) }
    }
}
expect(OrbitGamePreset.direct.bypass)
expect(!OrbitGamePreset.balanced.bypass)
expect(!OrbitGamePreset.details.bypass)
expect(OrbitGamePreset(rawValue:"invalid") == nil)
print("Simple preset policy: \(checks) checks passed.")
SWIFT
swift "$work/main.swift"
