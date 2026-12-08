#!/bin/zsh
# Builds an unsigned iGreenLight .ipa for sideloading: scripts/make-ipa.sh [output-dir]
# Nothing is signed, so no Apple account or team is involved; whoever installs it signs it with their own Apple ID
# (AltStore, SideStore, Sideloadly and similar tools do that). The result is <output-dir>/iGreenLight-<version>-unsigned.ipa.
set -e
set -o pipefail
ROOT=${0:A:h:h}
OUT=${1:-$ROOT/build/ipa}
DERIVED=$ROOT/build
cd "$ROOT"
# The IPA is valid only when all three pinned, numerically verified ArtCNN models are packaged.
# The build host may cache ONNX bytes. Every cached file is still SHA-256 verified.
NEURAL=$(mktemp -d)
STAGE=""
trap 'rm -rf -- "$NEURAL"; if [[ -n "$STAGE" ]]; then rm -rf -- "$STAGE"; fi' EXIT
PY="${ORBIT_R10_PYTHON:-python3}"
cache_args=()
if [[ -n "${ORBIT_R10_ONNX_CACHE:-}" ]]; then cache_args=(--cache "$ORBIT_R10_ONNX_CACHE"); fi
"$PY" scripts/orbit_neural_prepare_r10.py "$NEURAL/onnx" "${cache_args[@]}"
"$PY" scripts/orbit-neural-coreml.py --assets "$NEURAL/onnx" --output "$NEURAL/converted"
mkdir -p "$NEURAL/OrbitNeural"
for name in ArtCNN_C4F16 ArtCNN_C4F16_DS ArtCNN_C4F32; do
  xcrun coremlcompiler compile "$NEURAL/converted/$name.mlpackage" "$NEURAL/OrbitNeural"
  test -d "$NEURAL/OrbitNeural/$name.mlmodelc"
done
cp "$NEURAL/converted/manifest.json" "$NEURAL/converted/LICENSE-ArtCNN.txt" "$NEURAL/OrbitNeural/"
LOG=$(xcodebuild build -project iGreenLight.xcodeproj -scheme iGreenLight-iOS -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" 2>&1) || true
echo "$LOG" | grep -E "\.swift:[0-9]+:[0-9]+: error:|error: |\*\* BUILD" || true
echo "$LOG" | grep -q "BUILD SUCCEEDED" || { echo "build failed"; exit 1; }
APP="$DERIVED/Build/Products/Release-iphoneos/iGreenLight.app"
[ -d "$APP" ] || { echo "no app at $APP"; exit 1; }
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")
STAGE=$(mktemp -d)
mkdir -p "$STAGE/Payload" "$OUT"
cp -R "$APP" "$STAGE/Payload/"
cp -R "$NEURAL/OrbitNeural" "$STAGE/Payload/iGreenLight.app/"
# Nothing from a signing identity may ride along.
rm -rf "$STAGE/Payload/iGreenLight.app/_CodeSignature" "$STAGE/Payload/iGreenLight.app/embedded.mobileprovision"
IPA="$OUT/iGreenLight-$VERSION-unsigned.ipa"
rm -f "$IPA"
(cd "$STAGE" && zip -qry "$IPA" Payload)
rm -rf "$STAGE"
echo "$IPA"
