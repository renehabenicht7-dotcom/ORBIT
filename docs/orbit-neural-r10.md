# ORBIT Neural Hub R10

R10 is an incremental patch on the native ORBIT Play branch. The existing renderer, remote/cloud launch paths, display output, R09 experiments and transport settings are not replaced.

## Build and verification

On Apple Silicon macOS with Xcode 27+, create a Python 3.11 virtual environment and install `scripts/orbit-neural-requirements.txt`. Set `ORBIT_R10_PYTHON` to that environment's Python and run `zsh scripts/make-ipa.sh`. CI does this automatically.

The three official ArtCNN v1.6.2 ONNX files (and their MIT license) are verified against committed SHA-256 pins. There is no runtime download. A restricted translation to documented Core ML MIL/ML Program uses FP16 computation and Float32 inputs/outputs. The build evaluates the saved Core ML packages on macOS and compares them with ONNX Runtime on four deterministic fixtures per model. Missing inputs, broken conversions, failed parity or absent compiled resources must fail the build, never produce a reduced R10 IPA.

## Device and candidate qualification

- Ausgewogen: ArtCNN C4F16 candidate. Feindetails: C4F16 DS candidate. Direkt: no candidate. C4F32 stays in the lab.
- In the hardware lab, run one model at a time with CPU + Neural Engine allowed. The compute plan lists preferred devices, not actual per-operation execution. Use the Instruments Core ML trace/signposts on an A18 device to measure placement and elapsed time.
- The model expects a 128×128 luma tile and emits a 256×256 tile. This is not R09's equal-size residual filter or a demonstrated 1080p pipeline.
- The optional existing local Xbox RAM capture gives offline luma crops for a visual comparison with a simple baseline. It is not a full renderer/stream benchmark, a claim of real game performance or a live test. The timer excludes a full frame's extraction, tiled scheduling, assembly and presentation.
- Live ArtCNN is deliberately locked off. Existing R09 settings, deadline rules and thermal protection are left in place. No held/late/replaced originals, resolution changes, guessed HUD masks or unvalidated artifacts can result from R10 inference. Because nothing is applied live, there is no newly qualified adaptive live ArtCNN path here.
- Before a separate live change: compare against the existing full renderer on matched GTA footage/output size and hardware, inspect HUD/minimap/text and rapid camera movement, verify actual compute placement, bound total GPU/ANE work and hold zero originals. These are acceptance criteria, not completed tests.

Upstream: https://github.com/Artoriuz/ArtCNN/releases/tag/v1.6.2
Conversion reference: https://apple.github.io/coremltools/docs-guides/source/convert-to-ml-program.html
