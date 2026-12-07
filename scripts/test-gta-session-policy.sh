#!/usr/bin/env bash
# Exercises the same Swift value policy used by StreamSession, without requiring the Apple SDK.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
{
    echo 'import Foundation'
    for name in StreamQuality TurboGameProfile ScalingMode Upscaler EDRExpansion VideoCodecPreference; do
        sed -n "/^enum ${name}:/,/^}/p" Sources/App/Settings.swift
    done
    sed -n '/^enum FrameGeneration:/,/^}/p' Sources/Render/FrameGeneration.swift
    sed -n '/^enum SpatialFillMode:/,/^}/p' Sources/Render/SpatialFill.swift
    cat <<'SWIFT'
func check(_ value: @autoclosure () -> Bool, _ why: String) {
    guard value() else { fatalError(why) }
}
let auto = TurboGameProfile.forSession(isConsole: true, enabled: true)
check(auto == .gtaVISeriesS, "a console session in Auto resolves the GTA profile")
check(TurboGameProfile.forSession(isConsole: false, enabled: true) == nil, "cloud remains independent")
check(TurboGameProfile.forSession(isConsole: true, enabled: false) == nil, "expert rollback restores plain session")
let p = auto!
check(p.streamQuality == .p1080 && p.requestedSize.width == 1920 && p.requestedSize.height == 1080, "starts at 1080p")
check(p.interpolation == .turbo, "adaptive interpolation")
check(p.scaling == .fit && p.spatialFill == .off, "preserve image proportions")
check(p.upscaler == .metalFX && p.edr == .off, "no temporal upscaling or highlight expansion")
check(p.codec == .h264Main && p.sharpness == 2, "compatibility and moderate sharpening")
print("GTA TV session policy: 8 checks passed")
SWIFT
} > "$temp/main.swift"
"${SWIFTC:-swiftc}" "$temp/main.swift" -o "$temp/test-gta-policy"
"$temp/test-gta-policy"
