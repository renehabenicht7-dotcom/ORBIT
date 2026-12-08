import Foundation
import Metal
import MetalKit
// The iOS Simulator SDK has no MetalFX; there the renderer falls back to bilinear.
#if canImport(MetalFX)
import MetalFX
#endif
import CoreVideo
import WebRTC
import simd
import CoreMedia
import QuartzCore
#if os(iOS)
import UIKit
#if !targetEnvironment(simulator)
import CoreML
import Accelerate
#endif
#endif

// BEGIN TURBO SCALE PROFILES
enum TurboScaleTestProfile: String, CaseIterable {
    case automatic, reference, adaptive, bilinear

    var label: String {
        switch self {
        case .automatic: return "Ausgewogen"
        case .reference: return "Referenz"
        case .adaptive: return "Leicht bei kleiner Skalierung"
        case .bilinear: return "Bilinear (Vergleich)"
        }
    }

    /// The reference leaves the existing effective scaler alone.
    func skipsMetalFX(sourceW: Int, sourceH: Int, targetW: Int, targetH: Int) -> Bool {
        guard self != .reference, self != .automatic, sourceW > 0, sourceH > 0, targetW > 0, targetH > 0 else { return false }
        if self == .bilinear { return true }
        return max(Double(targetW) / Double(sourceW), Double(targetH) / Double(sourceH)) < 1.25
    }
}
// END TURBO SCALE PROFILES
// BEGIN ORBIT ADAPTIVE BUDGET (also compiled in standalone policy tests)
// BEGIN ORBIT PERFORMANCE MODE
/// A workload policy, not a CPU/GPU frequency or OS-level performance override.
enum OrbitPerformanceMode: String, CaseIterable, Hashable {
    case automatic, sustained
    static let key = "orbit.performance.mode.v1"
    static let defaultMode: Self = .sustained
    var label: String { self == .sustained ? "Maximale Dauerleistung" : "Automatisch" }
    var keepsGPUAwake: Bool { self == .sustained }
    func limits(warm: Bool) -> (stopGPU: Double, stopP95: Double, resumeGPU: Double, resumeP95: Double) {
        // Experimental starting thresholds, not A18 benchmark results.
        // Even maximum mode leaves headroom in the 16.67 ms display interval.
        if self == .sustained && !warm { return (11.5, 14.0, 9.5, 12.0) }
        return (10.5, 13.5, 8.5, 11.5)
    }
}
// END ORBIT PERFORMANCE MODE

struct OrbitBudgetSample {
    let at: Double
    let gpuMs: Double
    let p95Ms: Double
}

/// One renderer owns the policy; no background tasks, CPU/GPU clock controls, or resolution changes.
struct OrbitAdaptiveBudget {
    private(set) var allowed = false
    private(set) var reason = "Kalibrierung"
    private var lastSample: Double?
    private var healthyWindows = 0
    private var cooldownUntil = 0.0
    private var lastMode: OrbitPerformanceMode = .automatic

    mutating func evaluate(now: Double, sample: OrbitBudgetSample?, pressure: Bool,
                           mode: OrbitPerformanceMode = .automatic, warm: Bool = false) -> Bool {
        if mode != lastMode {
            lastMode = mode; allowed = false; healthyWindows = 0
            lastSample = sample?.at
            // Preserve a previous thermal or overload cooldown across mode changes.
            reason = "Leistungsprofil neu kalibrieren"
        }
        let limits = mode.limits(warm: warm)
        if pressure {
            allowed = false; healthyWindows = 0
            cooldownUntil = now + 15
            // A window collected before or during pressure cannot reopen the filter.
            lastSample = sample?.at
            reason = "Temperatur / Stromsparmodus"
            return false
        }
        guard let sample, now.isFinite, sample.at.isFinite, sample.gpuMs.isFinite,
              sample.p95Ms.isFinite, sample.gpuMs > 0, sample.p95Ms > 0,
              now >= sample.at, now - sample.at <= 5 else {
            allowed = false; healthyWindows = 0; reason = "Messwerte fehlen / veraltet"
            return false
        }
        // Apply tighter warm-state thresholds immediately, even for an already seen window.
        if sample.gpuMs >= limits.stopGPU || sample.p95Ms >= limits.stopP95 {
            if sample.at != lastSample || allowed { cooldownUntil = now + 15 }
            lastSample = sample.at
            allowed = false; healthyWindows = 0
            reason = "GPU-Zeitbudget"
            return false
        }
        guard sample.at != lastSample else { return allowed }
        lastSample = sample.at
        if allowed { return true }
        guard now >= cooldownUntil else { reason = "Abkühlphase"; return false }
        if sample.gpuMs <= limits.resumeGPU && sample.p95Ms <= limits.resumeP95 {
            healthyWindows += 1
            if healthyWindows >= 2 { allowed = true; reason = "Aktiv" }
            else { reason = "Kalibrierung" }
        } else { healthyWindows = 0; reason = "Warte auf Leistungsreserve" }
        return allowed
    }
}
// END ORBIT ADAPTIVE BUDGET

// BEGIN ORBIT SIMPLE PRESETS
/// Stable, user-facing profiles; experiments never become the default implicitly.
enum OrbitGamePreset: String, CaseIterable, Hashable {
    case balanced, direct, details
    static let key = "orbit.game.preset.v1"
    static var saved: Self { Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .balanced }
    var label: String {
        switch self {
        case .balanced: return "Ausgewogen"
        case .direct: return "Direkt"
        case .details: return "Feindetails"
        }
    }
    var picture: OrbitPictureProfile { self == .details ? .details : .balanced }
    var bypass: Bool { self == .direct }
    static func matching(picture: OrbitPictureProfile, bypass: Bool) -> Self? {
        allCases.first { $0.picture == picture && $0.bypass == bypass }
    }
}
// END ORBIT SIMPLE PRESETS

// BEGIN ORBIT LIVE ADMISSION
/// Observe original-frame coverage without using stale results or deliberately delaying presentation.
struct OrbitLiveAdmission {
    enum Outcome { case warming, paused, hit, miss, unsupported }
    struct Decision { let strength: Float; let pauseUntil: Double? }
    private(set) var active = false
    private(set) var hits = 0
    private(set) var count = 0
    private(set) var lastWindowHits = 0
    private(set) var lastWindowCount = 0
    private(set) var applied = 0
    private var consecutiveMisses = 0
    private var consecutiveHits = 0
    private var pauseUntil = 0.0

    mutating func observe(_ result: Outcome, now: Double) -> Decision {
        let none = Decision(strength: 0, pauseUntil: nil)
        guard now.isFinite, now >= pauseUntil else { return none }
        switch result {
        case .warming, .paused: return none
        case .unsupported:
            active = false; hits = 0; count = 0; consecutiveHits = 0; consecutiveMisses = 0
            return none
        case .hit, .miss: break
        }
        let hit = result == .hit
        count += 1
        if hit { hits += 1; consecutiveHits = min(12, consecutiveHits + 1); consecutiveMisses = 0 }
        else { consecutiveHits = 0; consecutiveMisses += 1 }
        if active, consecutiveMisses >= 2 { return backOff(now: now) }
        if count == 30 {
            lastWindowHits = hits; lastWindowCount = count
            let qualified = hits >= 28
            hits = 0; count = 0
            guard qualified else { return backOff(now: now) }
            if !active { consecutiveHits = hit ? 1 : 0 }
            active = true
        }
        guard active && hit else { return none }
        // Bounded fade after qualification or a single miss; no previous-frame correction is reused.
        applied += 1
        return Decision(strength: 0.35 * Float(consecutiveHits) / 12, pauseUntil: nil)
    }

    private mutating func backOff(now: Double) -> Decision {
        active = false; consecutiveHits = 0; consecutiveMisses = 0
        hits = 0; count = 0; pauseUntil = now + 15
        return Decision(strength: 0, pauseUntil: pauseUntil)
    }
}
// END ORBIT LIVE ADMISSION



// R02: per-session picture experiments. Never changes the negotiated stream resolution.
enum OrbitPictureProfile: String, CaseIterable {
    case balanced, reference, details, neuralSoft, neural, cleanVision
    var label: String {
        switch self {
        case .balanced: "Ausgewogen"
        case .reference: "Referenz"
        case .details: "Feindetails"
        case .neuralSoft: "ML Sanft"
        case .neural: "ML Details"
        case .cleanVision: "CleanVision Live (Test)"
        }
    }
    var usesML: Bool { self == .neuralSoft || self == .neural || self == .cleanVision }
    static var availableProfiles: [Self] {
        #if os(iOS) && !targetEnvironment(simulator)
        return allCases
        #else
        return allCases.filter { $0 != .cleanVision }
        #endif
    }
}


/// Receives decoded frames from libwebrtc, converts YUV→RGB on the GPU and upscales with MetalFX Spatial.
///
/// Pipeline: CVPixelBuffer (NV12 from VideoToolbox) → CVMetalTexture planes → RGB texture at
/// source size → MTLFXSpatialScaler to the on-screen content size → present pass (fit/zoom/stretch).
///
/// Who draws. Unpaced with `drawOnArrival` (the default), a frame is drawn the moment the decoder hands it
/// over: `renderFrame` wakes a render queue of its own, which takes a drawable straight from the view's
/// `CAMetalLayer`. The MTKView's display tick (main thread) then only does what needs the main thread
/// (the EDR switch, the display's headroom), notices layout and settings changes, and counts for the pacing
/// numbers. With `drawOnArrival` off, or with frame pacing on, the tick draws, as it always did.
/// A render queue rather than drawing on the decoder thread, because `nextDrawable()` can block until the
/// display gives a drawable back and that must not hold up the decoder; rather than the main thread, because
/// the hop there waits behind whatever the UI is doing; and rather than `CAMetalDisplayLink`, which is one
/// more tick to wait for: the wait this path exists to remove.
///
/// Two locks: `lock` guards what the threads hand each other (the waiting frame, the pacer, the settings,
/// the status strings); `renderLock` is held for one whole pass by whichever thread draws and guards the
/// textures, the scaler and the rest of the GPU state.
final class MetalVideoRenderer: NSObject, RTCVideoRenderer, MTKViewDelegate {
    /// Format of the RGB picture between the passes (source-size RGB and the MetalFX output). Ten bits: the
    /// 219 levels of limited-range 8-bit video, expanded to full range, don't land on 8-bit codes, and
    /// rounding them there (and once more after upscaling) is what bands; a 10-bit stream needs its 876.
    /// Same memory and bandwidth as BGRA8, unlike a float format, which matters on an iPhone. Only the SDR
    /// drawable is 8-bit, written once, by the present pass.
    static let intermediateFormat: MTLPixelFormat = .rgb10a2Unorm

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?
    private var nv12Pipeline: MTLRenderPipelineState!
    private var orbitLivePipeline: MTLRenderPipelineState?
    #if os(iOS) && !targetEnvironment(simulator)
    private let orbitLive: OrbitLiveWorker
    // renderLock owns admission and the status, worker owns its mailbox and model.
    private var orbitLiveAdmission = OrbitLiveAdmission()
    private var orbitLiveLastReport: Double = 0
    private var orbitLiveWasEnabled = false
    #endif
    private var i420Pipeline: MTLRenderPipelineState!
    private var presentPipeline: MTLRenderPipelineState!
    private var presentPipelineEDR: MTLRenderPipelineState!
    /// `present_spatial_fill_fragment`: the present pass with the Spatial Fill lookup.
    private var spatialFillPipeline: MTLRenderPipelineState!
    private var spatialFillPipelineEDR: MTLRenderPipelineState!
    private var downsamplePipeline: MTLRenderPipelineState!
    private var analysisPipeline: MTLRenderPipelineState!
    private var altDownscalePipeline: MTLRenderPipelineState!
    private var cellFeaturesPipeline: MTLComputePipelineState!
    private var ambientPipeline: MTLRenderPipelineState!
    /// `present_generated_fragment`: the present pass with the bars a network painted.
    private var generatedPipeline: MTLRenderPipelineState!
    private var generatedPipelineEDR: MTLRenderPipelineState!
    private var generatedBars: GeneratedBarsRenderer!

    /// A decoded frame with what is known about it when it arrives.
    private struct Arrived {
        let frame: RTCVideoFrame
        let rtp: UInt32
        let at: CFTimeInterval
        /// Made by `FrameGenerator`, not sent by the console.
        var generated = false
        var isRepeat: Bool?
        var queuedAt: CFTimeInterval?
        /// When the display should show it, when `FrameGenerator` has given it a place in its rhythm.
        var presentAt: CFTimeInterval?
    }

    /// Everything that can be set from outside, read as one snapshot per pass.
    private struct Config: Equatable {
        var scaling: ScalingMode = .fit
        var spatialFill: SpatialFillMode = .off
        var spatialFillStyle: SpatialFillStyle = .balanced
        var spatialFillHUD = true
        var upscaler: Upscaler = .metalFX
        var maxUpscaler: Upscaler = .videoToolbox
        var deband = true
        var debandBoost: Float = 1
        var sharpness = 3
        var sharpenScale: Float = 1
        var fineDetails = false
        var orbitPictureProfile: OrbitPictureProfile = .balanced
        var orbitPerformanceMode: OrbitPerformanceMode = .automatic
        var edr: EDRExpansion = .off
        var ambient = true
        var pictureAnchorY = 0.5
        var chromaUpsampling = true
        var drawOnArrival = true
        var scaleTestProfile: TurboScaleTestProfile = .automatic
        var scaleTestEpoch: UInt64 = 0
        var effectiveUpscaler: Upscaler { upscaler.capped(by: maxUpscaler) }
    }

    /// What decides how the last frame is laid out on the drawable: a change means it has to be drawn again.
    private struct LayoutKey: Equatable {
        var config: Config
        var width: Int, height: Int
        var edrDrawable: Bool
    }

    // MARK: Shared between threads (guarded by `lock`)
    private let lock = NSLock()
    private var config = Config()
    /// The newest frame nobody has drawn yet (unpaced).
    private var pending: Arrived?
    /// The setting, and whether the pacer is in use (not while frames are generated).
    private var wantsPacing = false
    /// Frames come from the frame generator, each with its time: always drawn as they come.
    private var timedFrames = false
    private var requestedFrameGeneration: FrameGeneration = .off
    private var turboDisplayGuard = TurboDisplayGuard()
    private var paced = false
    private var pacer = FramePacer<Arrived>()
    /// When the display last showed a frame, and how long one of its refreshes is at its fastest.
    private var lastShownAt: CFTimeInterval = 0
    private var refreshPeriod = 0.0
    /// How far the last frame with a time of its own was moved to sit inside a refresh.
    private var snapOffset = 0.0
    private var pacerDroppedSeen = 0
    private var lastArrival: CFTimeInterval?
    private var wantsTurboDiagnostics = false
    /// The layer the render queue draws to; refreshed by every display tick.
    private weak var layer: CAMetalLayer?
    /// Headroom the display can show right now, as the main thread last saw it.
    private var headroom: Float = 1
    /// The render queue has a pass scheduled or running, so there is no need to wake it again.
    private var renderScheduled = false
    /// The last frame has to be drawn again (layout or settings changed).
    private var redrawRequested = false
    /// A new frame was drawn on arrival since the last display tick.
    private var drawnSinceTick = false
    /// A drawable presented from the render queue that the display hasn't shown yet, and when it was handed
    /// over. While one waits nothing more is presented: a second one would be shown a refresh later, and on
    /// a display no faster than the stream that queue never drains, so every later frame would be a refresh
    /// or two late. The waiting frame stays in `pending`, where a newer one replaces it.
    private var presentsInFlight = 0
    private var presentInFlightSince: CFTimeInterval = 0
    /// A drawable the display never reports (the window is covered) must not hold the next one back for ever.
    private static let presentTimeout: CFTimeInterval = 0.05
    /// Layout the display tick last saw while drawing on arrival.
    private var tickKey: LayoutKey?
    /// No drawing off the main thread while the app is in the background (iOS doesn't allow GPU work there).
    private var suspended = false
    private var status = "-"
    private var rendered = 0
    // renderLock owns the ML budget hysteresis.
    private var orbitAdaptiveBudget = OrbitAdaptiveBudget()
    private var presentedCallback: ((UInt32, CFTimeInterval, CFTimeInterval) -> Void)?
    private var captureRequest: CaptureRequest?
    // Smart Spatial Fill: the tracker runs on `analysisQueue` from a small luma copy of each frame; the present
    // pass uses the latest mapping it produced (at most a frame or two old; the table moves slowly anyway).
    private var smartMapping: (mapping: SpatialFillMapping, expansion: Double, mode: SpatialFillMode)?
    private var smartStatus = "-"
    /// Generated bars: the HUD the same detector found, as the tile pass masks it, for the layout it was made for.
    private var generatedHUD: (mask: GeneratedBarsHUDMask, layout: GeneratedBarsLayout, status: String)?

    private func read<T>(_ key: KeyPath<Config, T>) -> T { lock.lock(); defer { lock.unlock() }; return config[keyPath: key] }
    private func write<T>(_ key: WritableKeyPath<Config, T>, _ value: T) { lock.lock(); config[keyPath: key] = value; lock.unlock() }

    // MARK: Settings (any thread; a change redraws the last frame at the next display tick)
    var scaling: ScalingMode { get { read(\.scaling) } set { write(\.scaling, newValue) } }
    /// Experimental: when the drawable is wider than the picture, fill it with the warp instead of `scaling`.
    var spatialFill: SpatialFillMode { get { read(\.spatialFill) } set { write(\.spatialFill, newValue) } }
    /// Smart Spatial Fill: the style preset, and whether the HUD is kept at its true shape.
    var spatialFillStyle: SpatialFillStyle { get { read(\.spatialFillStyle) } set { write(\.spatialFillStyle, newValue) } }
    var spatialFillHUD: Bool { get { read(\.spatialFillHUD) } set { write(\.spatialFillHUD, newValue) } }
    var upscaler: Upscaler { get { read(\.upscaler) } set { write(\.upscaler, newValue) } }
    private let scaleComparison = ScaleComparisonTiming()
    var scaleTestProfile: TurboScaleTestProfile { read(\.scaleTestProfile) }
    var scaleTestReport: String { scaleComparison.summary }
    func selectScaleTestProfile(_ profile: TurboScaleTestProfile) {
        lock.lock()
        if config.scaleTestEpoch > 0 && config.scaleTestProfile == profile { lock.unlock(); return }
        config.scaleTestProfile = profile
        config.scaleTestEpoch &+= 1
        let epoch = config.scaleTestEpoch
        lock.unlock()
        scaleComparison.begin(epoch: epoch)
        log("ScaleTest", "Profile: \(profile.rawValue); new measurement window")
    }

    /// A ceiling on the upscaler (off < metalFX < videoToolbox): what runs is the lower of `upscaler` and this.
    var maxUpscaler: Upscaler { get { read(\.maxUpscaler) } set { write(\.maxUpscaler, newValue) } }
    /// Smooth 8-bit banding in flat gradients (present pass).
    var deband: Bool { get { read(\.deband) } set { write(\.deband, newValue) } }
    /// Multiplier (1…2) on the deband threshold, for a stream so starved of bits that its steps are coarser.
    var debandBoost: Float { get { read(\.debandBoost) } set { write(\.debandBoost, newValue) } }
    /// Contrast-adaptive sharpening of the picture in the present pass: 0 off … 10 strongest.
    var sharpness: Int { get { read(\.sharpness) } set { write(\.sharpness, newValue) } }
    var fineDetails: Bool { get { read(\.fineDetails) } set { write(\.fineDetails, newValue) } }
    var orbitPerformanceMode: OrbitPerformanceMode {
        get { read(\.orbitPerformanceMode) }
        set { write(\.orbitPerformanceMode, newValue) }
    }
    func setOrbitPictureProfile(_ profile: OrbitPictureProfile) {
        lock.lock()
        config.orbitPictureProfile = profile
        config.fineDetails = profile == .details || profile.usesML
        lock.unlock()
    }
    /// Multiplier (0…1) on `sharpness`, to back the sharpening off without touching the setting.
    var sharpenScale: Float { get { read(\.sharpenScale) } set { write(\.sharpenScale, newValue) } }
    /// SDR→EDR highlight expansion. `.off` keeps the 8-bit SDR drawable.
    var edr: EDRExpansion { get { read(\.edr) } set { write(\.edr, newValue) } }
    /// Fill the letterbox bars (Fit mode) with a glow in the colours of the picture's edge instead of black.
    var ambient: Bool { get { read(\.ambient) } set { write(\.ambient, newValue) } }
    /// Where a picture shorter than the view sits vertically: 0.5 centred, 0 at the top (a tall window with the
    /// on-screen gamepad below the picture).
    var pictureAnchorY: Double { get { read(\.pictureAnchorY) } set { write(\.pictureAnchorY, newValue) } }
    /// Luma-guided chroma upsampling in the YUV→RGB pass (see `nv12_fragment`). Off: one bilinear tap.
    var chromaUpsampling: Bool { get { read(\.chromaUpsampling) } set { write(\.chromaUpsampling, newValue) } }
    /// Unpaced only: draw each frame as soon as the decoder delivers it instead of at the next display tick.
    /// Off is the old polling path, kept selectable so the two can be compared on the same stream.
    var drawOnArrival: Bool { get { read(\.drawOnArrival) } set { write(\.drawOnArrival, newValue) } }
    /// Release frames on an even cadence from a short queue instead of showing each at the first tick after it
    /// arrives (`FramePacer`; adds about half a stream frame of latency). Off: exactly the unpaced path.
    var framePacing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return wantsPacing }
        set { lock.lock(); wantsPacing = newValue; lock.unlock(); updatePacing() }
    }
    /// The pacer is for frames as the decoder gives them. The frame generator's come timed already, each with
    /// the moment to show it: they are drawn as they come and handed to the display for that moment. Waiting
    /// for a tick and a second queue first, some were done too late for their refresh.
    private func updatePacing() {
        let generating = frameGenerator.mode != .off
        lock.lock(); defer { lock.unlock() }
        timedFrames = generating
        let now = wantsPacing && !generating
        guard now != paced else { return }
        paced = now
        // Whatever waited in the other path is at most a frame or two old; the next one is 16 ms away.
        pacer.reset(); pacerDroppedSeen = 0
        pending = nil
    }
    /// Experimental: show a game that runs below 60 fps at up to 60, with generated frames in between (`FrameGenerator`).
    var frameGeneration: FrameGeneration {
        get { lock.lock(); defer { lock.unlock() }; return requestedFrameGeneration }
        set {
            lock.lock()
            if requestedFrameGeneration != newValue {
                if turboDisplayGuard.protectsDisplay || pending?.generated == true { pending = nil }
                requestedFrameGeneration = newValue
                turboDisplayGuard = TurboDisplayGuard()
            }
            let effective: FrameGeneration = turboDisplayGuard.protectsDisplay ? .off : newValue
            lock.unlock()
            frameGenerator.mode = effective
            updatePacing()
        }
    }

    /// Main display tick only. Do not hold the renderer lock while changing the generator:
    /// its output callback needs that lock too.
    private func protectTurboPresentation(_ window: PacingWindow, at now: CFTimeInterval) {
        #if os(iOS) && !targetEnvironment(simulator)
        lock.lock()
        guard requestedFrameGeneration == .turbo, !suspended,
              let transition = turboDisplayGuard.observe(
                seconds: window.seconds, submitted: window.realSubmitted, dropped: window.realDropped,
                shownIntervals: window.shown.count, shownMeanMs: window.shown.mean,
                unconfirmedIntervals: window.shownFromDrawTime,
                canTrimScale: false, at: now
              ) else { lock.unlock(); return }
        switch transition {
        case .useOriginals, .retryTurbo:
            if pending?.generated == true { pending = nil }
            else { pending?.presentAt = nil }
            let protection = turboDisplayGuard.protectsDisplay
            lock.unlock()
            frameGenerator.mode = protection ? .off : .turbo
            updatePacing()
            log("Turbo", protection
                ? "Display protection: original frames on display tick"
                : "Display stable: one retry of frame generation")
        case .reduceNearNativeScale, .restoreScale:
            lock.unlock()
            // This session does not allow automatic scaler changes.
        }
        #endif
    }
    /// Keep the GPU busy between generated frames, which makes each one two to three times faster.
    var frameGenerationKeepsGPUAwake: Bool { get { frameGenerator.keepGPUAwake } set { frameGenerator.keepGPUAwake = newValue } }
    /// Called (on any thread) once per new frame that reached the screen: its 90 kHz RTP timestamp, when it
    /// arrived from the decoder and when the display showed it (the time it was drawn when the system reports
    /// none), both on the `CACurrentMediaTime()` clock.
    var onFramePresented: ((_ rtpTimestamp: UInt32, _ arrivedAt: CFTimeInterval, _ presentedAt: CFTimeInterval) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return presentedCallback }
        set { lock.lock(); presentedCallback = newValue; lock.unlock() }
    }

    // MARK: Read-outs (any thread)
    /// Human-readable description of the upscaling chain that ran for the last frame (for the stats overlay).
    var upscaleStatus: String { lock.lock(); defer { lock.unlock() }; return status }
    /// Smart Spatial Fill's state for the stats overlay: analysis time, HUD boxes, cuts.
    var spatialFillStatus: String {
        if read(\.spatialFill).isGenerated {
            lock.lock(); let hud = config.spatialFillHUD ? generatedHUD?.status : "HUD not masked"; lock.unlock()
            return generatedBars.status + (hud.map { ", " + $0 } ?? "")
        }
        lock.lock(); defer { lock.unlock() }; return smartStatus
    }
    /// Frame generation's state for the stats overlay: whether it is generating, how, and what it costs.
    var frameGenerationStatus: String {
        lock.lock(); let protected = turboDisplayGuard.protectsDisplay; lock.unlock()
        return protected ? "passthrough (Ausgabeschutz)" : frameGenerator.status
    }
    /// The game's own frame rate and the one shown, for the counter over the picture.
    let frameCounter = FrameCounter()
    /// Decoder thread only.
    private var repeatWatch = RepeatWatch()
    var timingSummary: String { timing.current }
    /// Average GPU time per frame (ms) over the last reporting window of `FrameTiming`; nil until one has closed.
    var recentGPUMs: Double? { timing.recentGPU }
    /// Average time from the start of a frame's pass until the GPU was done with it (ms), same window. Unlike
    /// the GPU time this includes the VideoToolbox ML scaler, which works outside the command buffer's own clock.
    var recentRenderMs: Double? { timing.recentTotal }
    /// Frame pacing of the last few seconds: arrival jitter, intervals on screen, drops and repeats.
    var pacingSummary: String { pacing.current }
    private let turboDiagnostics = TurboDiagnosticsMeter()
    /// Opt-in to luma repeat classification when frame generation and the FPS counter are both off.
    var turboDiagnosticsEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return wantsTurboDiagnostics }
        set { lock.lock(); wantsTurboDiagnostics = newValue; lock.unlock() }
    }
    /// Aggregate only; safe to include in a user-requested export (no frames, endpoints or identifiers).
    var turboDiagnosticsSummary: String { turboDiagnostics.summary(at: CACurrentMediaTime()) }
    /// Seconds since the decoder last delivered a frame; nil before the first.
    var secondsSinceLastFrame: Double? {
        lock.lock(); defer { lock.unlock() }
        return lastArrival.map { CACurrentMediaTime() - $0 }
    }
    var framesRendered: Int { lock.lock(); defer { lock.unlock() }; return rendered }
    /// Reported on the main queue when the decoded frame size changes.
    var onFrameSize: ((_ width: Int, _ height: Int) -> Void)?

    // MARK: GPU state (guarded by `renderLock`)
    private let renderLock = NSLock()
    private let renderQueue = DispatchQueue(label: "app.igreenlight.render", qos: .userInteractive)
    private var rgbTexture: MTLTexture?
    private var upscaledTexture: MTLTexture?
    #if canImport(MetalFX)
    private var scaler: MTLFXSpatialScaler?
    #endif
    private var scalerKey: (Int, Int, Int, Int) = (0, 0, 0, 0)
    private var i420Textures: [MTLTexture] = []
    /// Quarter-size copy of the frame with a full mip chain; source for `ambientTexture`.
    private var ambientMips: MTLTexture?
    /// 32 px wide, temporally smoothed copy of the frame that the bars are drawn from, with mips for the
    /// wider blur further from the picture. Float so the running average converges instead of sticking a
    /// few 8-bit steps short.
    private var ambientTexture: MTLTexture?
    private var ambientPrimed = false
    private var ambientUpdatedAt: CFTimeInterval = 0
    private var frameSeed: Float = 0
    private var frameCount = 0
    private var metalFXActive = false
    private var lastUpscaler: Upscaler = .off
    private var lastSize = (0, 0)
    private var lastLayoutKey: LayoutKey?
    private var loggedFormat = false
    private var loggedSiting: String? = "?"
    /// `VTSuperResolution` on macOS 26+, nil otherwise (stored untyped because of availability).
    private let vtsrBox: AnyObject? = {
        if #available(macOS 26.0, iOS 26.0, *) { return VTSuperResolution() }
        return nil
    }()
    @available(macOS 26.0, iOS 26.0, *)
    private var vtsr: VTSuperResolution? { vtsrBox as? VTSuperResolution }
    private var vtStatus: String {
        if #available(macOS 26.0, iOS 26.0, *) { return vtsr?.lastStatus ?? "-" }
        #if os(macOS)
        return "needs macOS 26"
        #else
        return "needs iOS 26"
        #endif
    }

    /// Which colour space the layer was last tagged for (nil: not yet, so the first draw sets it). Main thread.
    private var colorTaggedEDR: Bool?
    private var loggedFirstFrame = false
    private var loggedFirstDraw = false
    private let pacing = PacingMeter()
    private let timing = FrameTiming()
    /// Between the decoder and `submit` while frame generation is on. Set once, in `init`.
    private var frameGenerator: FrameGenerator!

    struct SetupError: LocalizedError {
        let errorDescription: String?
    }

    /// Throws when Metal or the app's shaders can't be set up, so the stream can say so instead of crashing.
    init(_: Void = ()) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SetupError(errorDescription: "Metal isn't available on this device, so the stream can't be drawn.")
        }
        self.device = device
        commandQueue = queue
        #if os(iOS) && !targetEnvironment(simulator)
        orbitLive = OrbitLiveWorker(device: device)
        #endif
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        // Diagnostic only: a separate native Metal 4 allocation probe. No work is
        // submitted to a second queue and no unverified backend owns live frames.
        #if os(iOS) && !targetEnvironment(simulator)
        if #available(iOS 26.0, *), device.supportsFamily(.metal4) {
            let queue4 = device.makeMTL4CommandQueue()
            let allocator4 = device.makeCommandAllocator()
            let buffer4 = device.makeCommandBuffer()
            if queue4 != nil && allocator4 != nil && buffer4 != nil {
                log("Metal4", "Native queue/allocator/buffer creation OK; live video uses existing Metal renderer")
            } else {
                log("Metal4", "Native allocation failed; live video unchanged")
            }
        } else {
            log("Metal4", "Unavailable on this OS/GPU; live video unchanged")
        }
        #endif
        let lib = try device.makeDefaultLibrary(bundle: .main)
        func pipeline(_ frag: String, _ fmt: MTLPixelFormat, blend: Bool = false) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
            d.fragmentFunction = lib.makeFunction(name: frag)
            d.colorAttachments[0].pixelFormat = fmt
            if blend {
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        nv12Pipeline = try pipeline("nv12_fragment", Self.intermediateFormat)
        #if os(iOS) && !targetEnvironment(simulator)
        // Missing optional shader does not prevent normal Remote Play/Cloud from starting.
        orbitLivePipeline = try? pipeline("orbit_cleanvision_nv12_fragment", Self.intermediateFormat)
        #endif
        i420Pipeline = try pipeline("i420_fragment", Self.intermediateFormat)
        presentPipeline = try pipeline("present_fragment", .bgra8Unorm)
        presentPipelineEDR = try pipeline("present_fragment", .rgba16Float)
        spatialFillPipeline = try pipeline("present_spatial_fill_fragment", .bgra8Unorm)
        spatialFillPipelineEDR = try pipeline("present_spatial_fill_fragment", .rgba16Float)
        // The quarter-size source of the bars stays 8-bit: it is only ever read through two blurs.
        downsamplePipeline = try pipeline("downsample_fragment", .bgra8Unorm)
        ambientPipeline = try pipeline("ambient_fragment", .rgba16Float, blend: true)
        analysisPipeline = try pipeline("spatial_fill_analysis_fragment", .r8Unorm)
        altDownscalePipeline = try pipeline("spatial_fill_alt_downscale_fragment", .r16Float)
        guard let cellKernel = lib.makeFunction(name: "spatial_fill_cell_features") else {
            throw SetupError(errorDescription: "The app's shaders are incomplete (spatial_fill_cell_features).")
        }
        cellFeaturesPipeline = try device.makeComputePipelineState(function: cellKernel)
        generatedPipeline = try pipeline("present_generated_fragment", .bgra8Unorm)
        generatedPipelineEDR = try pipeline("present_generated_fragment", .rgba16Float)
        generatedBars = GeneratedBarsRenderer(device: device, commandQueue: queue, tilesPipeline: try pipeline("spatial_fill_tiles_fragment", .rgba8Unorm))
        frameGenerator = FrameGenerator(device: device) { [weak self] out in
            guard let self else { return }
            // Shown a fixed time after it is passed on: the time drawing it takes (nineteen times in twenty)
            // and a little. The display shows a frame at a refresh of its own, and which one a frame makes
            // is otherwise luck (one done just before a refresh, the next just after: a refresh too few for
            // one, one too many for the other). Asked to show each at its time, it keeps them as far apart
            // as they were passed on.
            let lead = min(0.012, max(0.003, (self.timing.p95Total ?? 6.5) / 1000 + 0.0015))
            self.submit(Arrived(frame: out.frame, rtp: out.rtp, at: out.arrivedAt, generated: out.generated, isRepeat: out.isRepeat, presentAt: out.presentAt.map { $0 + lead }), at: CACurrentMediaTime())
        }
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        #endif
    }

    #if os(iOS)
    @objc private func appDidEnterBackground() {
        lock.lock(); suspended = true; lock.unlock(); frameGenerator.suspended = true
        #if !targetEnvironment(simulator)
        orbitLive.setEnabled(false)
        #endif
    }
    // The picture on screen may be gone after a spell in the background: have the next tick draw it again.
    @objc private func appWillEnterForeground() { lock.lock(); suspended = false; tickKey = nil; lock.unlock(); frameGenerator.suspended = false }
    #endif

    func configure(_ view: MTKView) {
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        colorTaggedEDR = nil   // a new view's layer is untagged
        view.framebufferOnly = true
        // Also when frames are drawn on arrival: the tick is then the main thread's share of the work.
        view.preferredFramesPerSecond = 120
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.delegate = self
        view.autoResizeDrawable = true
        // A new view has nothing on it yet: the first tick asks for the last frame.
        lock.lock(); tickKey = nil; lock.unlock()
    }

    // MARK: RTCVideoRenderer (called on the decoder thread)
    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        if !loggedFirstFrame { loggedFirstFrame = true; log("Render", "first frame from WebRTC: \(frame.width)x\(frame.height) \(type(of: frame.buffer))") }
        let now = CACurrentMediaTime(), rtp = UInt32(bitPattern: frame.timeStamp)
        DiagnosticsRecorder.current?.recordFrame(frame)
        lock.lock()
        lastArrival = now
        let classifyForTurbo = wantsTurboDiagnostics || requestedFrameGeneration == .turbo
        #if os(iOS) && !targetEnvironment(simulator)
        let offerCleanVision = config.orbitPictureProfile == .cleanVision && !suspended
        #endif
        lock.unlock()
        // Every pixel of the frame against the one before, once, for whoever asks whether it is a new picture.
        let generating = frameGenerator.mode != .off
        #if os(iOS) && !targetEnvironment(simulator)
        if !generating, offerCleanVision,
           frame.width == 1920, frame.height == 1080,
           let pb = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer {
            orbitLive.offer(pb, rtp: rtp, arrived: now)
        }
        #endif
        var change: LumaChange?
        if generating || frameCounter.enabled || classifyForTurbo {
            change = repeatWatch.change(to: (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer)
            frameCounter.arrived(rtp: rtp, isRepeat: change?.isRepeat ?? false)
        } else {
            repeatWatch = RepeatWatch()
        }
        #if os(iOS)
        if classifyForTurbo, let change, let pb = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer {
            OrbitMotionCapture.shared.offer(owner: ObjectIdentifier(self), pixel: pb, rtp: rtp,
                                            repeatFrame: change.isRepeat, cut: change.isCut)
        }
        #endif
        turboDiagnostics.decoded(at: now, repeated: change?.isRepeat)
        // With frame generation on, the generator hands the frames to `submit`: the same ones, later some of
        // them, and its own in between.
        if !generating || !frameGenerator.push(frame, rtp: rtp, at: now, change: change) {
            submit(Arrived(frame: frame, rtp: rtp, at: now, isRepeat: change?.isRepeat), at: now)
        }
    }

    /// A frame to show, from the decoder thread or from `FrameGenerator`'s queues.
    private func submit(_ frame: Arrived, at now: CFTimeInterval) {
        var item = frame
        let rtp = item.rtp
        item.queuedAt = now
        var displaced: Arrived?
        lock.lock()
        if turboDisplayGuard.protectsDisplay {
            // A callback already in flight must not reintroduce a held synthetic frame.
            if item.generated { lock.unlock(); return }
            item.presentAt = nil
        }
        var overwritten = 0, realOverwritten = 0, wake = false
        if paced {
            pacer.enqueue(item, rtp: rtp, at: now)
        } else {
            let priority = TurboPendingFramePriority.offer(
                pendingIsGenerated: pending?.generated, incomingIsGenerated: item.generated,
                protectsOriginals: requestedFrameGeneration == .turbo,
                pendingRepeat: pending?.isRepeat, incomingRepeat: item.isRepeat
            )
            if priority == .keepOriginal {
                overwritten = 1 // Drop optional work or a known repeat, not a queued original.
                displaced = item
            } else {
                if let pending {
                    overwritten = 1
                    displaced = pending
                    if !pending.generated && pending.isRepeat != true { realOverwritten = 1 }
                }
                pending = item
            }
            wake = scheduleRenderLocked()
        }
        lock.unlock()
        if let displaced, !displaced.generated { turboDiagnostics.queueDrop(at: now, repeated: displaced.isRepeat) }
        pacing.arrived(at: now, rtp: rtp, dropped: overwritten,
                       generated: item.generated, repeated: item.isRepeat == true, realDropped: realOverwritten)
        if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
    }

    // MARK: Drawing on arrival (render queue)
    private var drawsOnArrivalLocked: Bool {
        (config.drawOnArrival || timedFrames) && !turboDisplayGuard.protectsDisplay && !paced && !suspended && layer != nil
    }

    /// With `lock` held: true when the caller has to put `drawArrivals` on the render queue.
    private func scheduleRenderLocked() -> Bool {
        guard drawsOnArrivalLocked, !renderScheduled else { return false }
        renderScheduled = true
        return true
    }

    /// Draws what is waiting, and again for as long as something new turned up meanwhile.
    private func drawArrivals() {
        // The pool: a drawable left in one that drains whenever the queue feels like it is a drawable the
        // layer can't hand out again, and it only has three.
        while autoreleasepool(invoking: drawArrival) {}
    }

    /// One pass on the render queue. False when there is nothing (more) to do.
    private func drawArrival() -> Bool {
        lock.lock()
        guard drawsOnArrivalLocked, let layer, pending != nil || redrawRequested else {
            renderScheduled = false
            lock.unlock()
            return false
        }
        // The last drawable is still on its way to the screen: `presentDone` (or the next tick, once the
        // timeout has passed) comes back for what is waiting.
        // (A frame with a time of its own doesn't wait for the one before it to be shown: that one may be
        // sitting out the last milliseconds before its refresh, and this one has to be drawn by its own.)
        if presentsInFlight >= (pending?.presentAt != nil ? 3 : 1), CACurrentMediaTime() - presentInFlightSince < Self.presentTimeout {
            renderScheduled = false
            lock.unlock()
            return false
        }
        lock.unlock()
        // The drawable first, the frame second: when the display has none free this waits, and what is then
        // drawn is the newest frame there is by the time one comes back, not the one that started the wait.
        // Nil when the layer has no size yet or the wait timed out: the frame stays where it is and the next
        // arrival, or the next tick, tries again.
        let drawableStart = CACurrentMediaTime()
        guard let drawable = layer.nextDrawable() else {
            lock.lock(); renderScheduled = false; lock.unlock()
            return false
        }
        let drawableWait = CACurrentMediaTime() - drawableStart
        lock.lock()
        guard drawsOnArrivalLocked else {   // switched to the tick meanwhile: the frame is the tick's to draw
            renderScheduled = false
            lock.unlock()
            return false
        }
        let item = pending
        pending = nil
        redrawRequested = false
        let config = self.config, headroom = self.headroom
        if CACurrentMediaTime() - presentInFlightSince >= Self.presentTimeout { presentsInFlight = 0 }   // never reported back
        presentsInFlight += 1
        presentInFlightSince = CACurrentMediaTime()
        lock.unlock()

        renderLock.lock()
        // What the present pass writes follows the drawable it got, not the setting: the main thread switches
        // the layer's format a tick after the setting changes.
        let shown = render(item, width: drawable.texture.width, height: drawable.texture.height, edrDrawable: drawable.texture.pixelFormat == .rgba16Float,
                           config: config, headroom: headroom, at: CACurrentMediaTime(), force: true,
                           drawableWait: drawableWait, presentedHook: { [weak self] in self?.presentDone() }) { drawable }
        renderLock.unlock()
        lock.lock()
        if !shown { presentsInFlight = max(0, presentsInFlight - 1) }   // nothing was presented, so nothing will report back
        if item != nil, shown { drawnSinceTick = true }
        lock.unlock()
        return true
    }

    /// The display showed the drawable the render queue presented: whatever arrived meanwhile can go now.
    private func presentDone() {
        lock.lock()
        presentsInFlight = max(0, presentsInFlight - 1)
        let wake = (pending != nil || redrawRequested) && scheduleRenderLocked()
        lock.unlock()
        if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
    }

    // MARK: MTKViewDelegate
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// The display tick, on the main thread. Draws in the polled and the paced mode; when frames are drawn on
    /// arrival it only keeps the layer's format, the headroom and the pacing numbers up to date and asks for
    /// the last frame again when the layout changed.
    func draw(in view: MTKView) {
        if !loggedFirstDraw { loggedFirstDraw = true; log("Render", "first draw, drawable \(view.drawableSize)") }
        let tickTime = CACurrentMediaTime()
        lock.lock()
        let config = self.config
        lock.unlock()

        // Switch the drawable between 8-bit SDR and float extended-linear sRGB when the EDR setting changes.
        let wantEDR = config.edr != .off
        // The SDR drawable is tagged sRGB: an untagged (nil) layer is not colour-matched, so a P3 display would
        // show the BT.709 picture in its own wider gamut, oversaturated. `colorTaggedEDR` starts nil so the tag
        // is also set on the first draw with EDR off, when the pixel format never changes. The layer is set
        // directly: MTKView's own `colorspace` (macOS only) is just an alias of the layer's.
        let metalLayer = view.layer as? CAMetalLayer
        if wantEDR != (view.colorPixelFormat == .rgba16Float) { view.colorPixelFormat = wantEDR ? .rgba16Float : .bgra8Unorm }
        if colorTaggedEDR != wantEDR, let metalLayer {
            colorTaggedEDR = wantEDR
            metalLayer.wantsExtendedDynamicRangeContent = wantEDR
            metalLayer.colorspace = CGColorSpace(name: wantEDR ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)
            log("Render", "drawable \(wantEDR ? "rgba16Float, extended linear sRGB (EDR)" : "bgra8Unorm, sRGB (SDR, colour-matched)")")
        }
        // Headroom the display can show right now (1 = none; it moves with brightness and ambient light).
        #if os(macOS)
        let headroom = Float(view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        #else
        let headroom = Float(view.window?.windowScene?.screen.currentEDRHeadroom ?? 1)
        #endif
        let width = Int(view.drawableSize.width), height = Int(view.drawableSize.height)
        let key = LayoutKey(config: config, width: width, height: height, edrDrawable: wantEDR)

        #if os(macOS)
        let fastest = view.window?.screen?.maximumFramesPerSecond ?? 0
        #else
        let fastest = view.window?.windowScene?.screen.maximumFramesPerSecond ?? 0
        #endif
        lock.lock()
        layer = metalLayer
        self.headroom = headroom
        refreshPeriod = fastest > 0 ? 1 / Double(fastest) : 0
        let isPaced = paced, onArrival = drawsOnArrivalLocked
        let traceTurbo = requestedFrameGeneration == .turbo || wantsTurboDiagnostics
        var item: Arrived?, newFrame = false, wake = false
        if onArrival {
            newFrame = drawnSinceTick
            drawnSinceTick = false
            // Redraw the last frame on resize / mode change too, so letterboxing stays correct.
            if key != tickKey { tickKey = key; redrawRequested = true }
            // A frame can also be waiting here: one that arrived before there was a layer or a free drawable.
            wake = (pending != nil || redrawRequested) && scheduleRenderLocked()
        } else {
            item = isPaced ? pacer.dequeue(at: tickTime) : pending
            pending = nil
            newFrame = item != nil
            tickKey = nil
        }
        let pacerDropped = pacer.dropped - pacerDroppedSeen
        pacerDroppedSeen = pacer.dropped
        lock.unlock()
        // The same count in every mode, so they can be compared: display ticks, and those since the last of
        // which no new frame was drawn.
        let report = pacing.tick(at: tickTime, newFrame: newFrame, dropped: pacerDropped, paced: isPaced)
        defer { if let report { protectTurboPresentation(report, at: tickTime) } }
        if let w = report {
            // Close the telemetry window even when neither overlay nor export is looking at it.
            let summary = turboDiagnostics.summary(at: tickTime)
            if traceTurbo { log("FrameTrace", summary) }
            log("Pacing", "\(w.summary); stream step \(String(format: "%.2f ±%.2f ms", w.stream.mean, w.stream.sd))"
                + (w.shownFromDrawTime > 0 ? "; \(w.shownFromDrawTime) intervals from draw times" : "")
                + (onArrival ? "; drawn on arrival" : "")
                + "; original output queue: \(w.realDropped) lost / \(w.realSubmitted) submitted")
            DiagnosticsRecorder.current?.recordPacing(w)
        }
        if onArrival {
            if wake { renderQueue.async { [weak self] in self?.drawArrivals() } }
            return
        }
        renderLock.lock()
        render(item, width: width, height: height, edrDrawable: wantEDR, config: config, headroom: headroom, at: tickTime, force: false) { view.currentDrawable }
        renderLock.unlock()
    }

    static func sharpenLobe(sharpness: Int, scale: Float) -> Float {
        // 10 = a negative lobe of 0.2 per neighbour, the most the filter takes before it rings; linear below.
        0.02 * Float(min(max(sharpness, 0), 10)) * min(max(scale, 0), 1)
    }

    static func debandThreshold(boost: Float) -> Float {
        // ≈ 1.5 steps of 8-bit: above one step of limited-range video (255/219 of a full-range step), below two.
        1.5 / 255 * min(max(boost, 1), 2)
    }

    /// One pass, with `renderLock` held: converts `item` (nil: the last frame again) and draws the picture
    /// into the drawable that `nextDrawable` gives, `width` × `height` pixels. Without a new frame it only
    /// draws when the layout changed, or always with `force`. True when a drawable was presented.
    @discardableResult
    private func render(_ item: Arrived?, width: Int, height: Int, edrDrawable: Bool, config: Config, headroom: Float,
                        at tickTime: CFTimeInterval, force: Bool, drawableWait: CFTimeInterval? = nil, presentedHook: (() -> Void)? = nil,
                        nextDrawable: () -> CAMetalDrawable?) -> Bool {
        let renderStarted = CACurrentMediaTime()
        let frame = item?.frame
        let layoutKey = LayoutKey(config: config, width: width, height: height, edrDrawable: edrDrawable)
        if frame == nil && (rgbTexture == nil || (!force && layoutKey == lastLayoutKey)) { return false }
        lastLayoutKey = layoutKey
        guard width > 0, height > 0, let cmd = commandQueue.makeCommandBuffer() else { return false }
        let upscaler = config.effectiveUpscaler
        let picture = config.orbitPictureProfile
        var mlAllowed = false
        if picture.usesML {
            let info = ProcessInfo.processInfo
            let thermal = info.thermalState
            lock.lock(); let protectingOriginals = turboDisplayGuard.protectsDisplay; lock.unlock()
            let pressure = thermal == .serious || thermal == .critical || info.isLowPowerModeEnabled || protectingOriginals
            mlAllowed = orbitAdaptiveBudget.evaluate(now: CACurrentMediaTime(), sample: timing.orbitSample,
                pressure: pressure, mode: config.orbitPerformanceMode, warm: thermal != .nominal)
        } else { orbitAdaptiveBudget = OrbitAdaptiveBudget() }
        var liveTexture: MTLTexture?
        var liveStrength: Float = 0
        var liveStatus = ""
        #if os(iOS) && !targetEnvironment(simulator)
        // Never stack frame generation and the first CleanVision live experiment. The existing
        // comparison switch can turn interpolation off without changing resolution or output.
        let liveSelected = picture == .cleanVision
        var liveEligible = false
        if liveSelected && mlAllowed {
            lock.lock(); let foreground = !suspended; lock.unlock()
            liveEligible = foreground && frameGenerator.mode == .off && upscaler != .videoToolbox && orbitLivePipeline != nil
        }
        if liveEligible || orbitLiveWasEnabled { orbitLive.setEnabled(liveEligible) }
        let wasEnabled = orbitLiveWasEnabled
        orbitLiveWasEnabled = liveEligible
        if !liveEligible {
            if wasEnabled || liveSelected { orbitLiveAdmission = OrbitLiveAdmission() }
            if liveSelected {
                liveStatus = !mlAllowed ? "CleanVision: \(orbitAdaptiveBudget.reason)" : "CleanVision: Originalbilder / MetalFX erforderlich"
            }
        } else if let item, !item.generated, item.isRepeat != true {
            let now = CACurrentMediaTime()
            let result: OrbitLiveWorker.Result
            if item.frame.width == 1920, item.frame.height == 1080,
               let pb = (item.frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer {
                result = orbitLive.take(pb, rtp: item.rtp, now: now)
            } else { result = .unsupported }
            let outcome: OrbitLiveAdmission.Outcome
            switch result {
            case .warming: outcome = .warming; liveStatus = "CleanVision: Modell wird geladen"
            case .paused: outcome = .paused; liveStatus = "CleanVision: Abkühl-/Messpause"
            case .unsupported: outcome = .unsupported; liveStatus = "CleanVision: NV12 1080p / Modell nicht verfügbar"
            case .miss: outcome = .miss; liveStatus = "CleanVision: Original (Frist verpasst)"
            case .hit(let output):
                outcome = .hit
                liveStatus = String(format: "CleanVision: Ergebnis %.1f ms", output.workMs)
            }
            let decision = orbitLiveAdmission.observe(outcome, now: now)
            if let until = decision.pauseUntil { orbitLive.backOff(until: until) }
            if decision.strength > 0, case .hit(let output) = result {
                liveTexture = output.texture; liveStrength = decision.strength
                liveStatus += " · Korrektur aktiv"
            } else if outcome == .hit { liveStatus += " · Kalibrierung" }
            if now - orbitLiveLastReport >= 5 {
                orbitLiveLastReport = now
                log("OrbitLive", "\(liveStatus); Treffer letztes Fenster \(orbitLiveAdmission.lastWindowHits)/\(orbitLiveAdmission.lastWindowCount); angewendet \(orbitLiveAdmission.applied)")
            }
        }
        #endif
        // The ML scaler's session holds a model: let go of it when it is no longer the one in use.
        if upscaler != lastUpscaler {
            if lastUpscaler == .videoToolbox, #available(macOS 26.0, iOS 26.0, *) { vtsr?.reset() }
            lastUpscaler = upscaler
        }
        let peak = edrDrawable && config.edr != .off ? max(1, min(config.edr.peak, headroom)) : 1

        // Content rect in drawable pixels (aspect from the decoded frame).
        let dw = Double(width), dh = Double(height)
        let sw = Double(frame.map { Int($0.width) } ?? rgbTexture?.width ?? 1)
        let sh = Double(frame.map { Int($0.height) } ?? rgbTexture?.height ?? 1)
        var cw = dw, ch = dh
        // Spatial Fill only does anything on a drawable wider than the picture; otherwise the Scaling setting holds.
        // Spatial Fill fills the width of a screen wider than the picture, or the height of one a little taller
        // (up to `maxVerticalExpansion`, and not with the picture held at the top for the on-screen gamepad).
        let wider = SpatialFillLUT.expansion(sourceAspect: sw / sh, screenAspect: dw / dh)
        let taller = SpatialFillLUT.verticalExpansion(sourceAspect: sw / sh, screenAspect: dw / dh)
        let vertical = wider <= 1.001 && taller > 1.001 && taller <= SpatialFillLUT.maxVerticalExpansion && config.pictureAnchorY == 0.5
        let expansion = vertical ? taller : wider
        let fills = config.spatialFill != .off && expansion > 1.001
        var warp: SpatialFillMapping?
        var warpLabel = ""
        // Generated bars: the picture as Fit has it, whatever the Scaling setting, and a network paints the bars.
        let generated = fills && config.spatialFill.isGenerated
            ? GeneratedBarsLayout(expansion: expansion, sourceAspect: sw / sh, vertical: vertical, tiles: config.spatialFill == .generated2 ? 2 : 1) : nil
        let generatedResolution = config.spatialFill == .generatedFine ? GeneratedBarsRenderer.fineResolution : GeneratedBarsRenderer.resolution
        if fills, generated == nil {
            if config.spatialFill.isSmart {
                let name = config.spatialFill == .smartAlt ? "smart (alt analysis)" : "smart"
                lock.lock(); let latest = smartMapping; let st = smartStatus; lock.unlock()
                let axis = vertical ? " vertical" : ""
                if let latest, abs(latest.expansion - expansion) < 1e-3, latest.mode == config.spatialFill, latest.mapping.vertical == vertical {
                    warp = latest.mapping
                    warpLabel = String(format: "spatial fill %@%@ ×%.2f, %@", name, axis, expansion, st)
                } else {
                    // Until the first analysis of this layout and mode: the fixed curve.
                    warp = SpatialFillMapping(lut: PanoramicWarp(expansion: expansion).lut, vertical: vertical)
                    warpLabel = String(format: "spatial fill %@%@ ×%.2f (starting)", name, axis, expansion)
                }
            } else {
                let pano = PanoramicWarp(expansion: expansion)
                warp = SpatialFillMapping(lut: pano.lut, vertical: vertical)
                // With HUD protection: the same curve from the tracker, and its HUD table while a HUD is on screen.
                if config.spatialFillHUD {
                    lock.lock(); let latest = smartMapping; lock.unlock()
                    if let latest, abs(latest.expansion - expansion) < 1e-3, latest.mode == .panoramic, latest.mapping.vertical == vertical {
                        warp = latest.mapping
                    }
                }
                warpLabel = String(format: "spatial fill%@ ×%.2f (centre ×%.2f, edge ×%.2f)", vertical ? " vertical" : "", pano.expansion, pano.centreStretch, pano.edgeStretch)
            }
        }
        if warp != nil {
            // Upscale to the picture's undistorted size across the filled axis: the warp then reads it at about
            // one texel per pixel in the middle and magnifies it towards the edges it fills.
            if vertical { cw = dw; ch = sh * dw / sw } else { ch = dh; cw = sw * dh / sh }
        } else {
            switch generated != nil ? .fit : config.scaling {
            case .stretch: break
            case .fit: let s = min(dw / sw, dh / sh); cw = sw * s; ch = sh * s
            case .zoom: let s = max(dw / sw, dh / sh); cw = sw * s; ch = sh * s
            }
        }
        let outW = Int(cw.rounded()), outH = Int(ch.rounded())

        let encodeStart = CACurrentMediaTime()
        var vtActive = false
        if let f = frame {
            vtActive = convert(f, cmd, targetWidth: outW, targetHeight: outH, upscaler: upscaler, chromaUpsampling: config.chromaUpsampling,
                               orbitCorrection: liveTexture, orbitStrength: liveStrength)
            if let request = takeCaptureRequest(), let rgb = rgbTexture { capture(rgb, cmd, request, upscaled: vtActive) }
            if fills, config.spatialFill.isSmart, let rgb = rgbTexture {
                analyse(rgb, lumaPlane: lastLumaPlane, cmd, at: tickTime, expansion: expansion, vertical: vertical, mode: config.spatialFill,
                        style: config.spatialFillStyle, hud: config.spatialFillHUD)
            } else if fills, config.spatialFill == .panoramic, config.spatialFillHUD, let rgb = rgbTexture {
                // Panoramic keeps its fixed curve; the analysis only looks for the HUD. The HUD table's shape is
                // Balanced's: the Smart style setting isn't offered in this mode.
                analyse(rgb, lumaPlane: nil, cmd, at: tickTime, expansion: expansion, vertical: vertical, mode: .panoramic,
                        style: .balanced, hud: true)
            }
            lastLumaPlane = nil
            if let generated, let rgb = rgbTexture {
                // The HUD Smart mode's detector finds is left out of what the network is given.
                var mask = GeneratedBarsHUDMask.none
                if config.spatialFillHUD {
                    analyse(rgb, lumaPlane: nil, cmd, at: tickTime, expansion: expansion, vertical: vertical, mode: config.spatialFill,
                            style: config.spatialFillStyle, hud: true, bars: generated)
                    lock.lock(); if let h = generatedHUD, h.layout == generated { mask = h.mask }; lock.unlock()
                }
                generatedBars.encode(rgb, cmd, layout: generated, hud: mask, resolution: generatedResolution)
            }
        }
        guard let rgb = rgbTexture else {
            if frame != nil { cmd.commit() }
            return false
        }
        let drawableStart = CACurrentMediaTime()
        let outputDrawable = nextDrawable()
        let waitForDrawable = drawableWait ?? (CACurrentMediaTime() - drawableStart)
        guard let drawable = outputDrawable else {
            if item?.isRepeat == false, item?.generated == false {
                turboDiagnostics.missedDrawable(at: CACurrentMediaTime())
            }
            // No drawable to show it on, but the picture is converted: keep it, a redraw may want it.
            if frame != nil { cmd.commit() }
            return false
        }

        // Ambient bars: only when Fit leaves at least a pixel of bar. Updated per decoded frame (and once when just enabled).
        // Generated bars take their place once the first are ready; until then, and without the model, the glow.
        let generatedTiles = generated.flatMap { generatedBars.texture(for: $0, resolution: generatedResolution) }
        let wantAmbient = warp == nil && generatedTiles == nil && config.ambient && (config.scaling == .fit || generated != nil) && (dw - cw >= 1 || dh - ch >= 1)
        if !wantAmbient { ambientPrimed = false }
        else if frame != nil || !ambientPrimed { updateAmbient(from: rgb, cmd, at: tickTime) }
        let ambientSource = wantAmbient && ambientPrimed ? ambientTexture : nil

        var source: MTLTexture = rgb
        let skipMetalFX = config.scaleTestProfile.skipsMetalFX(sourceW: rgb.width, sourceH: rgb.height,
                                                                                 targetW: outW, targetH: outH)
        if !skipMetalFX, upscaler != .off, outW >= rgb.width, outH >= rgb.height, outW * outH > rgb.width * rgb.height, outW <= 16384, outH <= 16384 {
            if let up = upscale(rgb, to: outW, outH, cmd) { source = up; metalFXActive = true } else { metalFXActive = false }
        } else { metalFXActive = false }

        // Fall back to the original balanced filter during heat or GPU pressure,
        // without changing resolution or frame pacing.
        let detailMode: Float = picture == .cleanVision ? 0 : (picture.usesML ? (mlAllowed ? (picture == .neuralSoft ? 2 : 3) : 0) : (config.fineDetails ? 1 : 0))
        let lobe: Float = picture == .reference ? 0 : Self.sharpenLobe(sharpness: config.sharpness, scale: config.sharpenScale)
        let threshold: Float = picture != .reference && config.deband ? Self.debandThreshold(boost: config.debandBoost) : 0
        var label = ""
        if frame != nil {
            // What ran for this frame, not what was asked for: the ceiling and the fallbacks are already in.
            var parts: [String] = []
            if config.scaleTestEpoch > 0 { parts.append("test=\(config.scaleTestProfile.rawValue)") }
            if upscaler == .videoToolbox { parts.append(vtActive ? "VT ML \(vtStatus)" : "VT ML: \(vtStatus)") }
            parts.append(metalFXActive ? "MetalFX \(rgb.width)x\(rgb.height)→\(outW)x\(outH)" : "bilinear \(rgb.width)x\(rgb.height)→\(outW)x\(outH)")
            if upscaler != config.upscaler { parts.append("capped at \(upscaler.rawValue)") }
            if picture == .reference { parts.append("Orbit reference: no sharpen/deband") }
            if picture == .cleanVision { parts.append(liveStatus.isEmpty ? "CleanVision: Original" : liveStatus) }
            else if picture.usesML { parts.append(mlAllowed && lobe > 0 ? "Orbit MLP v1: \(picture.rawValue)" : "Orbit MLP fallback: \(orbitAdaptiveBudget.reason)") }
            else if lobe > 0 && config.fineDetails { parts.append("Fine details: bounded luma sharpening") }
            if lobe > 0 { parts.append("sharpen \(config.sharpness)" + (config.sharpenScale < 1 ? String(format: " ×%.2f", max(config.sharpenScale, 0)) : "")) }
            if threshold > 0 { parts.append("deband" + (config.debandBoost > 1 ? String(format: " ×%.2f", min(config.debandBoost, 2)) : "")) }
            if wantAmbient { parts.append("ambient bars") }
            if warp != nil { parts.append(warpLabel) }
            if generated != nil { parts.append("generated bars: " + generatedBars.status) }
            if edrDrawable && config.edr != .off { parts.append(String(format: "EDR ×%.1f (headroom %.1f)", peak, headroom)) }
            label = parts.joined(separator: ", ")
            frameSeed = Float((frameCount &* 37) % 1024)
        }

        // Map drawable uv -> content uv.
        // Deband radius is 16 pixels of the decoded frame, whatever the upscale; grain is ±0.5 of an 8-bit step,
        // enough to dither the smoothed gradient (and the 10-bit picture under it) back into the 8-bit drawable.
        // With the warp the picture covers the drawable and the lookup does the horizontal mapping.
        let uvMap: SIMD4<Float> = warp != nil ? SIMD4(1, 1, 0, 0)
            : SIMD4(Float(dw / cw), Float(dh / ch), Float(-(dw - cw) / 2 / cw), Float(-(dh - ch) * (ch < dh ? config.pictureAnchorY : 0.5) / ch))
        var params = PresentParams(
            uv: uvMap,
            deband: SIMD4(16 / Float(rgb.width), 16 / Float(rgb.height), threshold, 1.0 / 255),
            edr: SIMD4(peak, 0.5, frameSeed, edrDrawable ? 1 : 0),
            // 75 % of the picture's brightness at its edge, down to 1/e of that 0.3 picture heights away.
            ambient: SIMD4(ambientSource != nil ? 1 : 0, 0.75, 0.3, 1.15),
            sharpen: SIMD4(lobe, detailMode, 0, 0))
        // The same pass MTKView would describe: the drawable, cleared to black.
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        if let warp {
            enc.setRenderPipelineState(edrDrawable ? spatialFillPipelineEDR : spatialFillPipeline)
            var table = SpatialFillWarpBuffer(mapping: warp)
            enc.setFragmentBytes(&table.bytes, length: table.bytes.count, index: 1)
        } else if let generated, let generatedTiles {
            enc.setRenderPipelineState(edrDrawable ? generatedPipelineEDR : generatedPipeline)
            var values = generated.shaderValues(resolution: generatedTiles.width)
            enc.setFragmentTexture(generatedTiles, index: 2)
            enc.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 2)
        } else {
            enc.setRenderPipelineState(edrDrawable ? presentPipelineEDR : presentPipeline)
        }
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentTexture(ambientSource ?? source, index: 1)
        enc.setFragmentBytes(&params, length: MemoryLayout<PresentParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        if let presentedHook { Self.whenPresented(drawable, cmd) { _ in presentedHook() } }
        // A frame with a time of its own is shown at the first refresh from then on: on a 120 Hz display that
        // keeps frames meant to be 16.7 ms apart exactly two refreshes apart, whenever each was done drawing.
        var displayTarget: CFTimeInterval?
        if var at = item?.presentAt, at > CACurrentMediaTime(), at < CACurrentMediaTime() + 0.05 {
            // Moved to a third of the way into a refresh of the display, as its last one says they fall: a
            // time close to a refresh would make it by a hair for one frame and miss it for the next, and
            // frames meant to be two refreshes apart would come out one and three apart.
            // What the last frame was moved by is where this one starts from: the stream's times drift
            // against the display's, and a time that sat on the line between two refreshes would otherwise
            // fall to one side and the other for seconds on end. As it is, it slips once and stays.
            lock.lock(); let shownAt = lastShownAt, period = refreshPeriod, carried = snapOffset; lock.unlock()
            if period > 0.002, shownAt > 0, at - shownAt < 0.5 {
                var snapped = shownAt + (((at + carried - shownAt) / period - 0.3).rounded() + 0.3) * period
                if snapped - at > 0.75 * period { snapped -= period } else if snapped - at < -0.75 * period { snapped += period }
                lock.lock(); snapOffset = snapped - at; lock.unlock()
                if snapped > CACurrentMediaTime() { at = snapped }
            }
            displayTarget = at
        }
        let submittedAt = CACurrentMediaTime()
        if let item {
            // When this frame really reaches the glass, for the pacing numbers and whoever else wants to know
            // (who is told of the console's frames only, not of generated ones).
            let presented = item.generated ? nil : onFramePresented, rtp = item.rtp, arrivedAt = item.at
            let isGenerated = item.generated
            let repeated = item.isRepeat, targetTime = displayTarget
            Self.whenPresented(drawable, cmd) { [pacing, frameCounter, turboDiagnostics, scaleComparison, weak self] time in
                pacing.presented(at: time, drawn: tickTime)
                turboDiagnostics.presented(at: time, arrived: arrivedAt, generated: isGenerated, repeated: repeated, submitted: submittedAt, target: targetTime)
                if !isGenerated, config.scaleTestEpoch > 0, time >= submittedAt {
                    scaleComparison.presented(milliseconds: (time - submittedAt) * 1000, epoch: config.scaleTestEpoch)
                }
                if time > 0, let self { self.lock.lock(); self.lastShownAt = time; self.lock.unlock() }
                // Counted only when the display gives the time it showed the frame: none means it never did.
                #if targetEnvironment(simulator)
                frameCounter.shown(rtp: rtp, generated: isGenerated, at: CACurrentMediaTime())
                #else
                if time > 0 { frameCounter.shown(rtp: rtp, generated: isGenerated, at: time) }
                #endif
                presented?(rtp, arrivedAt, time > 0 ? time : tickTime)
            }
        }
        if let displayTarget { cmd.present(drawable, atTime: displayTarget) }
        else { cmd.present(drawable) }
        if frame != nil {
            let measuresOriginal = item?.generated == false && config.scaleTestEpoch > 0
            let uniqueOriginal = item?.isRepeat == false && item?.generated == false
            if uniqueOriginal, let item, let queuedAt = item.queuedAt {
                turboDiagnostics.staged(at: submittedAt, arrived: item.at, queued: queuedAt,
                                        started: renderStarted, drawableWait: waitForDrawable)
            }
            cmd.addCompletedHandler { [timing, scaleComparison, turboDiagnostics] cb in
                let gpu = (cb.gpuEndTime - cb.gpuStartTime) * 1000
                timing.add(gpu: gpu, total: (CACurrentMediaTime() - encodeStart) * 1000, label: label)
                if measuresOriginal { scaleComparison.gpu(milliseconds: gpu, epoch: config.scaleTestEpoch) }
                if uniqueOriginal, cb.status == .completed {
                    turboDiagnostics.completedGPU(submitted: submittedAt, start: cb.gpuStartTime, end: cb.gpuEndTime)
                }
            }
        }
        cmd.commit()
        if frame != nil {
            frameCount += 1
            lock.lock(); status = label; rendered = frameCount; lock.unlock()
        }
        return true
    }

    /// Calls `body` when the display has shown the drawable, with the time it did (0 when the system gives none).
    private static func whenPresented(_ drawable: CAMetalDrawable, _ cmd: MTLCommandBuffer, _ body: @escaping (CFTimeInterval) -> Void) {
        #if targetEnvironment(simulator)
        // The Simulator's drawables don't report being shown: the end of the GPU work stands in, without a time.
        cmd.addCompletedHandler { _ in body(0) }
        #else
        drawable.addPresentedHandler { body($0.presentedTime) }
        #endif
    }

    // MARK: Spatial Fill

    /// The bytes of `SpatialFillWarp` in Shaders.metal: a float4 (x: node count, y: 1 = HUD table in use), the
    /// 257 nodes, the 257 HUD nodes and 64 row weights, padded to the struct's 16-byte alignment.
    struct SpatialFillWarpBuffer {
        var bytes: [UInt8]
        init(lut: SpatialFillLUT) { self.init(mapping: SpatialFillMapping(lut: lut)) }
        init(mapping: SpatialFillMapping) {
            let n = SpatialFillLUT.nodeCount
            var floats = [Float](repeating: 0, count: 4 + 2 * n + SpatialFillMapping.rowCount)
            floats[0] = Float(mapping.lut.nodes.count)
            floats[1] = mapping.hudLUT != nil ? 1 : 0
            floats[2] = mapping.vertical ? 1 : 0
            for (i, v) in mapping.lut.nodes.prefix(n).enumerated() { floats[4 + i] = v }
            if let h = mapping.hudLUT { for (i, v) in h.nodes.prefix(n).enumerated() { floats[4 + n + i] = v } }
            for (i, v) in mapping.rows.prefix(SpatialFillMapping.rowCount).enumerated() { floats[4 + 2 * n + i] = v }
            let size = (floats.count * 4 + 15) / 16 * 16
            bytes = [UInt8](repeating: 0, count: size)
            floats.withUnsafeBytes { raw in bytes.withUnsafeMutableBytes { $0.copyMemory(from: raw) } }
        }
    }

    private let analysisQueue = DispatchQueue(label: "app.igreenlight.spatialfill", qos: .userInitiated)
    private var analysisTexture: MTLTexture?
    private var analysisBuffer: MTLBuffer?
    /// Analysis queued or running: a new frame is skipped instead of piling up behind it. Guarded by `lock`.
    private var analysisBusy = false
    /// Only touched on `analysisQueue`.
    private var tracker: SpatialFillTracker?
    private var trackerKey: (SpatialFillStyle, Bool, SpatialFillMode, Bool)?
    private var analysisMs: Double = 0

    /// The decoded frame's luma plane and how to expand it to 0…1 (black level, scale), from the last `convert`
    /// of an NV12-type buffer; the alternative analysis reads it. Render queue.
    private var lastLumaPlane: (texture: MTLTexture, black: Float, scale: Float)?
    private var altAnalysisTexture: MTLTexture?
    private var altLumaBuffer: MTLBuffer?, cellsBuffer: MTLBuffer?, previousMeansBuffer: MTLBuffer?

    /// Smart Spatial Fill: draws the frame's luma at 256 px wide, copies it to the CPU and hands it to the
    /// tracker on `analysisQueue`. The alternative analysis (`.smartAlt`) downscales the luma plane (or the RGB
    /// picture) with its own pass into a float image and adds the per-cell HUD features. Render queue, with
    /// `renderLock` held.
    private func analyse(_ rgb: MTLTexture, lumaPlane: (texture: MTLTexture, black: Float, scale: Float)?, _ cmd: MTLCommandBuffer,
                         at time: CFTimeInterval, expansion: Double, vertical: Bool, mode: SpatialFillMode, style: SpatialFillStyle, hud: Bool,
                         bars: GeneratedBarsLayout? = nil) {
        lock.lock()
        if analysisBusy { lock.unlock(); return }
        analysisBusy = true
        lock.unlock()
        func giveUp() { lock.lock(); analysisBusy = false; lock.unlock() }
        let (aw, ah) = LumaImage.analysisSize(sourceWidth: rgb.width, sourceHeight: rgb.height)
        if mode == .smartAlt {
            analyseAlt(rgb, lumaPlane: lumaPlane, cmd, width: aw, height: ah, at: time, expansion: expansion, vertical: vertical, style: style, hud: hud, giveUp: giveUp)
            return
        }
        if analysisTexture?.width != aw || analysisTexture?.height != ah {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: aw, height: ah, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            analysisTexture = device.makeTexture(descriptor: d)
            analysisBuffer = device.makeBuffer(length: aw * ah, options: .storageModeShared)
        }
        guard let target = analysisTexture, let buffer = analysisBuffer else { giveUp(); return }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { giveUp(); return }
        enc.setRenderPipelineState(analysisPipeline)
        enc.setFragmentTexture(rgb, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        guard let blit = cmd.makeBlitCommandEncoder() else { giveUp(); return }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: aw, height: ah, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: aw, destinationBytesPerImage: aw * ah)
        blit.endEncoding()
        cmd.addCompletedHandler { [weak self] _ in
            // Copied out at once: the next frame's analysis may write the buffer again.
            let bytes = buffer.contents().bindMemory(to: UInt8.self, capacity: aw * ah)
            let luma = LumaImage(width: aw, height: ah, pixels: (0..<(aw * ah)).map { Float(bytes[$0]) / 255 })
            self?.analysisQueue.async {
                if let bars { self?.trackHUD(luma, at: time, layout: bars) }
                else { self?.track(luma, cells: nil, at: time, expansion: expansion, vertical: vertical, mode: mode, style: style, hud: hud) }
            }
        }
    }

    private func analyseAlt(_ rgb: MTLTexture, lumaPlane: (texture: MTLTexture, black: Float, scale: Float)?, _ cmd: MTLCommandBuffer,
                            width aw: Int, height ah: Int, at time: CFTimeInterval, expansion: Double, vertical: Bool, style: SpatialFillStyle, hud: Bool,
                            giveUp: () -> Void) {
        let (cols, rows) = SpatialFillAltAnalysis.grid(width: aw, height: ah)
        if altAnalysisTexture?.width != aw || altAnalysisTexture?.height != ah {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: aw, height: ah, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            altAnalysisTexture = device.makeTexture(descriptor: d)
            altLumaBuffer = device.makeBuffer(length: aw * ah * 2, options: .storageModeShared)
            cellsBuffer = device.makeBuffer(length: cols * rows * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
            previousMeansBuffer = device.makeBuffer(length: cols * rows * 4, options: .storageModeShared)
            // No previous frame yet: negative means "no change".
            if let prev = previousMeansBuffer { prev.contents().initializeMemory(as: Float.self, repeating: -1, count: cols * rows) }
        }
        guard let target = altAnalysisTexture, let lumaBuffer = altLumaBuffer, let cells = cellsBuffer, let prev = previousMeansBuffer else { giveUp(); return }
        // The luma plane where there is one, else the RGB picture.
        let source = lumaPlane?.texture ?? rgb
        struct Params { var mode: SIMD4<Float>; var texel: SIMD4<Float> }
        var params = Params(mode: lumaPlane.map { SIMD4(0, $0.black, $0.scale, 0) } ?? SIMD4(1, 0, 1, 0),
                            texel: SIMD4(1 / Float(aw), 1 / Float(ah), 0, 0))
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { giveUp(); return }
        enc.setRenderPipelineState(altDownscalePipeline)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        guard let compute = cmd.makeComputeCommandEncoder() else { giveUp(); return }
        compute.setComputePipelineState(cellFeaturesPipeline)
        compute.setTexture(target, index: 0)
        compute.setBuffer(cells, offset: 0, index: 0)
        compute.setBuffer(prev, offset: 0, index: 1)
        compute.dispatchThreadgroups(MTLSize(width: cols, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        compute.endEncoding()
        guard let blit = cmd.makeBlitCommandEncoder() else { giveUp(); return }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: aw, height: ah, depth: 1), to: lumaBuffer, destinationOffset: 0,
                  destinationBytesPerRow: aw * 2, destinationBytesPerImage: aw * ah * 2)
        blit.endEncoding()
        cmd.addCompletedHandler { [weak self] _ in
            let half = lumaBuffer.contents().bindMemory(to: Float16.self, capacity: aw * ah)
            let luma = LumaImage(width: aw, height: ah, pixels: (0..<(aw * ah)).map { Float(half[$0]) })
            let raw = cells.contents().bindMemory(to: SIMD4<Float>.self, capacity: cols * rows)
            let features = (0..<(cols * rows)).map { SpatialFillCellFeature(raw[$0].x, raw[$0].y, raw[$0].z) }
            self?.analysisQueue.async { self?.track(luma, cells: features, at: time, expansion: expansion, vertical: vertical, mode: .smartAlt, style: style, hud: hud) }
        }
    }

    /// Analysis queue.
    private func track(_ luma: LumaImage, cells: [SpatialFillCellFeature]?, at time: CFTimeInterval, expansion: Double,
                       vertical: Bool, mode: SpatialFillMode, style: SpatialFillStyle, hud: Bool) {
        let start = CACurrentMediaTime()
        if tracker == nil || trackerKey.map({ $0.0 != style || $0.1 != hud || $0.2 != mode || $0.3 != vertical }) ?? true {
            tracker = SpatialFillTracker(params: style.params, hud: hud, fixed: mode == .panoramic)
            trackerKey = (style, hud, mode, vertical)
        }
        guard let tracker else { return }
        // Vertical fill: the picture on its side, so the tracker's columns are the picture's rows.
        var cellsIn = cells
        if vertical, let c = cells {
            let g = SpatialFillAltAnalysis.grid(width: luma.width, height: luma.height)
            cellsIn = SpatialFillAltAnalysis.transposed(c, cols: g.cols, rows: g.rows)
        }
        tracker.update(luma: vertical ? luma.transposed() : luma, at: time, expansion: expansion, cells: cellsIn)
        let ms = (CACurrentMediaTime() - start) * 1000
        analysisMs = analysisMs == 0 ? ms : analysisMs * 0.95 + ms * 0.05
        let boxes = tracker.hud?.boxes.count ?? 0
        let text = String(format: "analysis %.2f ms, HUD %@, %d cuts", analysisMs,
                          hud ? (boxes > 0 ? "\(boxes) boxes" : "none found") : "off", tracker.cuts)
        var mapping = tracker.mapping
        mapping.vertical = vertical
        lock.lock()
        smartMapping = (mapping, expansion, mode)
        smartStatus = text
        analysisBusy = false
        lock.unlock()
        // The next frame is drawn with it: the stream keeps sending frames, so no redraw of its own is needed.
    }

    /// Only touched on `analysisQueue`.
    private var barsHUD: SpatialFillHUD?
    private var barsHUDTime: CFTimeInterval?

    /// Generated bars: the HUD detector alone (no warp to track), on the picture the right way up, so its boxes
    /// are in the picture's own coordinates whichever way the bars lie. Analysis queue.
    private func trackHUD(_ luma: LumaImage, at time: CFTimeInterval, layout: GeneratedBarsLayout) {
        let detector = barsHUD ?? SpatialFillHUD()
        barsHUD = detector
        // Back after a while in another mode: what it knew is stale.
        if let last = barsHUDTime, time - last > 1 { detector.reset() }
        let dt = barsHUDTime.map { min(max(time - $0, 0), 0.25) } ?? 0
        barsHUDTime = time
        let boxes = detector.update(luma, dt: dt)
        let mask = GeneratedBarsHUDMask(boxes: boxes, layout: layout)
        let text = boxes.isEmpty ? "HUD none found" : mask.boxes.isEmpty ? "HUD \(boxes.count) boxes, too large to mask" : "HUD \(boxes.count) boxes masked"
        lock.lock()
        generatedHUD = (mask, layout, text)
        analysisBusy = false
        lock.unlock()
    }

    private struct CaptureRequest {
        let directory: URL
        let completion: (Result<URL, Error>) -> Void
    }

    /// Saves the next decoded frame, converted to RGB at the size it is decoded (before MetalFX; after the
    /// VideoToolbox ML scaler when that ran), as a PNG in `directory`: test material for the Spatial Fill
    /// harness. `completion` runs on a background queue with the file's URL.
    func captureTestFrame(into directory: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        lock.lock(); captureRequest = CaptureRequest(directory: directory, completion: completion); lock.unlock()
    }

    private func takeCaptureRequest() -> CaptureRequest? {
        lock.lock(); defer { lock.unlock() }
        let r = captureRequest
        captureRequest = nil
        return r
    }

    private func capture(_ rgb: MTLTexture, _ cmd: MTLCommandBuffer, _ request: CaptureRequest, upscaled: Bool) {
        let w = rgb.width, h = rgb.height
        guard let buffer = device.makeBuffer(length: w * h * 4, options: .storageModeShared),
              let blit = cmd.makeBlitCommandEncoder() else {
            request.completion(.failure(CocoaError(.fileWriteUnknown)))
            return
        }
        blit.copy(from: rgb, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
        blit.endEncoding()
        cmd.addCompletedHandler { _ in
            DispatchQueue.global(qos: .utility).async {
                // rgb10a2Unorm: red in bits 0–9, green 10–19, blue 20–29.
                let words = buffer.contents().bindMemory(to: UInt32.self, capacity: w * h)
                var image = RGBAImage(width: w, height: h)
                image.pixels.withUnsafeMutableBufferPointer { px in
                    for i in 0..<(w * h) {
                        let v = words[i]
                        px[i * 4] = UInt8((Double(v & 0x3ff) * 255 / 1023).rounded())
                        px[i * 4 + 1] = UInt8((Double(v >> 10 & 0x3ff) * 255 / 1023).rounded())
                        px[i * 4 + 2] = UInt8((Double(v >> 20 & 0x3ff) * 255 / 1023).rounded())
                        px[i * 4 + 3] = 255
                    }
                }
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                let url = request.directory.appendingPathComponent("frame-\(stamp)-\(w)x\(h)\(upscaled ? "-vtml" : "").png")
                do {
                    try FileManager.default.createDirectory(at: request.directory, withIntermediateDirectories: true)
                    try image.writePNG(to: url)
                    log("SpatialFill", "captured test frame \(url.lastPathComponent)")
                    request.completion(.success(url))
                } catch {
                    request.completion(.failure(error))
                }
            }
        }
    }

    /// Mirrors `PresentParams` in Shaders.metal.
    private struct PresentParams {
        var uv: SIMD4<Float>
        var deband: SIMD4<Float>
        var edr: SIMD4<Float>
        var ambient: SIMD4<Float>
        var sharpen: SIMD4<Float>
    }

    // MARK: Ambient bars
    /// rgb → quarter size (box) → mip chain → 32 px texture, blended over the previous result with a 60 ms
    /// time constant (by the clock, so 30 and 60 fps streams settle equally fast), then its own mips.
    private func updateAmbient(from rgb: MTLTexture, _ cmd: MTLCommandBuffer, at now: CFTimeInterval) {
        let mw = max(1, rgb.width / 4), mh = max(1, rgb.height / 4)
        if ambientMips?.width != mw || ambientMips?.height != mh || ambientTexture == nil {
            let md = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: mw, height: mh, mipmapped: true)
            md.usage = [.renderTarget, .shaderRead]
            md.storageMode = .private
            ambientMips = device.makeTexture(descriptor: md)
            let aw = min(32, mw), ah = max(1, Int((Double(aw) * Double(mh) / Double(mw)).rounded()))
            let ad = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: aw, height: ah, mipmapped: true)
            ad.usage = [.renderTarget, .shaderRead]
            ad.storageMode = .private
            ambientTexture = device.makeTexture(descriptor: ad)
            ambientPrimed = false
        }
        guard let mips = ambientMips, let target = ambientTexture else { return }

        let down = MTLRenderPassDescriptor()
        down.colorAttachments[0].texture = mips
        down.colorAttachments[0].loadAction = .dontCare
        down.colorAttachments[0].storeAction = .store
        guard let e1 = cmd.makeRenderCommandEncoder(descriptor: down) else { return }
        e1.setRenderPipelineState(downsamplePipeline)
        e1.setFragmentTexture(rgb, index: 0)
        e1.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e1.endEncoding()
        if mips.mipmapLevelCount > 1, let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: mips)
            blit.endEncoding()
        }

        let acc = MTLRenderPassDescriptor()
        acc.colorAttachments[0].texture = target
        // Clear, not dontCare: the blend multiplies the old contents by 0 on the first frame, and stale
        // float memory can hold NaN (NaN × 0 = NaN), which would stay in the running average for good.
        acc.colorAttachments[0].loadAction = ambientPrimed ? .load : .clear
        acc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        acc.colorAttachments[0].storeAction = .store
        guard let e2 = cmd.makeRenderCommandEncoder(descriptor: acc) else { return }
        var p = SIMD4<Float>(ambientPrimed ? Float(1 - exp(-max(0, now - ambientUpdatedAt) / 0.06)) : 1, 0, 0, 0)
        ambientUpdatedAt = now
        e2.setRenderPipelineState(ambientPipeline)
        e2.setFragmentTexture(mips, index: 0)
        e2.setFragmentBytes(&p, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        e2.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e2.endEncoding()
        if target.mipmapLevelCount > 1, let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: target)
            blit.endEncoding()
        }
        ambientPrimed = true
    }

    // MARK: YUV -> RGB
    /// Mirrors `YUVParams` in Shaders.metal.
    struct YUVParams {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
        var scale: SIMD3<Float>
        /// xy: uv offset of the chroma sample (siting correction, NV12 path); z: 1 = luma-guided upsampling;
        /// w: 1 / the luma difference at which a neighbour stops counting. SIMD4 so the layout matches Metal's float4.
        var chroma: SIMD4<Float> = .zero
    }

    /// A chroma neighbour whose luma is this far (of the full code range) from the pixel's own counts for 1/e:
    /// several times the noise of a flat area, a fraction of the step at the edge of a letter.
    static let chromaLumaSigma: Float = 0.05

    /// Offset and scale that take what the sampler returns for a plane to Y′ in 0…1 and Cb/Cr in ±0.5, with the
    /// YCbCr→RGB matrix. All in code values: black, the chroma midpoint and the spans are 16, 128, 219 and 224
    /// of 255 for 8 bits, and 64, 512, 876 and 896 of 1023 for 10. The sampler returns code / 255 for an 8-bit
    /// plane; a 10-bit plane is 16 bits with the value in the top ten, so it returns code · 64 / 65535, which
    /// is not code / 1023 (it is 0.09 % more).
    static func yuvParams(fullRange: Bool, matrix709: Bool, tenBit: Bool = false) -> YUVParams {
        // BT.709 or BT.601 YCbCr→RGB.
        let m: simd_float3x3 = matrix709
            ? simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.1873, 1.8556), SIMD3(1.5748, -0.4681, 0)))
            : simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.3441, 1.772), SIMD3(1.402, -0.7141, 0)))
        // Codes per 1.0 of the sampled value, and the code values of the format.
        let unit: Double = tenBit ? 65535.0 / 64 : 255
        let peak: Double = tenBit ? 1023 : 255, black: Double = tenBit ? 64 : 16, mid: Double = tenBit ? 512 : 128
        let ySpan: Double = tenBit ? 876 : 219, cSpan: Double = tenBit ? 896 : 224
        if fullRange {
            return YUVParams(matrix: m, offset: SIMD3(0, Float(mid / unit), Float(mid / unit)), scale: SIMD3(repeating: Float(unit / peak)))
        }
        return YUVParams(matrix: m, offset: SIMD3(Float(black / unit), Float(mid / unit), Float(mid / unit)),
                         scale: SIMD3(Float(unit / ySpan), Float(unit / cSpan), Float(unit / cSpan)))
    }

    private func ensureRGB(_ w: Int, _ h: Int) -> MTLTexture {
        if let t = rgbTexture, t.width == w, t.height == h { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.intermediateFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let t = device.makeTexture(descriptor: d)!
        rgbTexture = t
        return t
    }

    /// Converts the frame to RGB in `rgbTexture`. Returns true when VideoToolbox ML upscaling was applied.
    private func convert(_ frame: RTCVideoFrame, _ cmd: MTLCommandBuffer, targetWidth: Int, targetHeight: Int,
                         upscaler: Upscaler, chromaUpsampling: Bool,
                         orbitCorrection: MTLTexture? = nil, orbitStrength: Float = 0) -> Bool {
        var vtApplied = false
        let w = Int(frame.width), h = Int(frame.height)
        if (w, h) != lastSize {
            lastSize = (w, h)
            log("Render", "decoded frame size \(w)x\(h) (buffer \(type(of: frame.buffer)))")
            let cb = onFrameSize
            DispatchQueue.main.async { cb?(w, h) }
        }
        if let base = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer {
            var pb = base
            if !loggedFormat {
                loggedFormat = true
                log("Render", "decoder pixel format \(fourCC(CVPixelBufferGetPixelFormatType(pb)))")
            }
            let srcFmt = CVPixelBufferGetPixelFormatType(pb)
            let eightBit = srcFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || srcFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            if eightBit, upscaler == .videoToolbox, #available(macOS 26.0, iOS 26.0, *), VTSuperResolution.isSupported,
               // The RTP timestamp, not the render time: libwebrtc reports that as 0 for every frame when the
               // playout delay is forced to zero, and the scaler is owed a time that moves.
               let up = vtsr?.process(pb, pts: CMTime(value: Int64(UInt32(bitPattern: frame.timeStamp)), timescale: 90_000),
                                      targetWidth: targetWidth, targetHeight: targetHeight, cmd: cmd) {
                pb = up
                vtApplied = true
            }
            let target = ensureRGB(CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = target
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            let fmt = CVPixelBufferGetPixelFormatType(pb)
            let full = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            // 10-bit biplanar (x420/xf20, from HEVC Main 10) samples as 16-bit planes with the value in the top
            // ten bits; `yuvParams` has the constants for that.
            let tenBit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            var is709 = true
            if let m = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String {
                is709 = m != (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
            }
            guard let y = cvTexture(pb, plane: 0, tenBit ? .r16Unorm : .r8Unorm), let uv = cvTexture(pb, plane: 1, tenBit ? .rg16Unorm : .rg8Unorm),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return vtApplied }
            var p = Self.yuvParams(fullRange: full, matrix709: is709, tenBit: tenBit)
            // Left-sited chroma (H.264's default, also assumed when the buffer says nothing) is sampled a quarter
            // of a chroma texel to the right; see nv12_fragment. Centre needs nothing, and other sitings are left
            // uncorrected rather than guessed at. The VT upscaler's output is asked first, then the decoded buffer.
            let siting = (CVBufferCopyAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, nil)
                ?? CVBufferCopyAttachment(base, kCVImageBufferChromaLocationTopFieldKey, nil)) as? String
            if siting == nil || siting == (kCVImageBufferChromaLocation_Left as String) {
                p.chroma.x = 0.25 / Float(max(1, CVPixelBufferGetWidthOfPlane(pb, 1)))
            }
            if chromaUpsampling { p.chroma.z = 1; p.chroma.w = 1 / Self.chromaLumaSigma }
            if siting != loggedSiting { loggedSiting = siting; log("Render", "chroma siting \(siting ?? "not tagged (assuming Left)")") }
            if let plane = CVMetalTextureGetTexture(y) {
                // How the alternative analysis expands it: video range has black at 16 (64 in 10 bits) and white
                // at 235 (940); 10-bit planes sample with the value in the top ten of sixteen bits.
                let black: Float = full ? 0 : (tenBit ? 64.0 / 1023 : 16.0 / 255)
                let span: Float = full ? 1 : (tenBit ? 876.0 / 1023 : 219.0 / 255)
                lastLumaPlane = (plane, black, 1 / span)
            }
            if !vtApplied, let correction = orbitCorrection, let livePipeline = orbitLivePipeline, orbitStrength > 0 {
                enc.setRenderPipelineState(livePipeline)
                enc.setFragmentTexture(correction, index: 2)
                var strength = orbitStrength
                enc.setFragmentBytes(&strength, length: MemoryLayout<Float>.stride, index: 1)
            } else { enc.setRenderPipelineState(nv12Pipeline) }
            enc.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0)
            enc.setFragmentTexture(CVMetalTextureGetTexture(uv), index: 1)
            enc.setFragmentBytes(&p, length: MemoryLayout<YUVParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            // Keep the CVMetalTextures alive until the GPU is done.
            let keep = pb
            cmd.addCompletedHandler { _ in _ = y; _ = uv; _ = keep }
        } else {
            let target = ensureRGB(w, h)
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = target
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            let i420 = frame.buffer.toI420()
            let cw = Int(i420.chromaWidth), ch = Int(i420.chromaHeight)
            if i420Textures.count != 3 || i420Textures[0].width != w || i420Textures[0].height != h {
                i420Textures = [(w, h), (cw, ch), (cw, ch)].map { size in
                    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: size.0, height: size.1, mipmapped: false)
                    d.usage = .shaderRead
                    return device.makeTexture(descriptor: d)!
                }
            }
            i420Textures[0].replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: i420.dataY, bytesPerRow: Int(i420.strideY))
            i420Textures[1].replace(region: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0, withBytes: i420.dataU, bytesPerRow: Int(i420.strideU))
            i420Textures[2].replace(region: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0, withBytes: i420.dataV, bytesPerRow: Int(i420.strideV))
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
            var p = Self.yuvParams(fullRange: false, matrix709: true)
            enc.setRenderPipelineState(i420Pipeline)
            for (i, t) in i420Textures.enumerated() { enc.setFragmentTexture(t, index: i) }
            enc.setFragmentBytes(&p, length: MemoryLayout<YUVParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }
        return vtApplied
    }

    private func fourCC(_ t: OSType) -> String {
        String(bytes: [UInt8(t >> 24 & 0xff), UInt8(t >> 16 & 0xff), UInt8(t >> 8 & 0xff), UInt8(t & 0xff)], encoding: .ascii) ?? "\(t)"
    }

    private func cvTexture(_ pb: CVPixelBuffer, plane: Int, _ fmt: MTLPixelFormat) -> CVMetalTexture? {
        guard let cache = textureCache else { return nil }
        var tex: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, w, h, plane, &tex)
        return tex
    }

    // MARK: MetalFX
    private func upscale(_ input: MTLTexture, to w: Int, _ h: Int, _ cmd: MTLCommandBuffer) -> MTLTexture? {
        #if canImport(MetalFX)
        let key = (input.width, input.height, w, h)
        if scaler == nil || scalerKey != key {
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = input.width; d.inputHeight = input.height
            d.outputWidth = w; d.outputHeight = h
            d.colorTextureFormat = input.pixelFormat
            d.outputTextureFormat = Self.intermediateFormat
            d.colorProcessingMode = .perceptual
            guard MTLFXSpatialScalerDescriptor.supportsDevice(device), let s = d.makeSpatialScaler(device: device) else {
                log("Render", "MetalFX spatial scaler unavailable for \(input.width)x\(input.height) \(input.pixelFormat.rawValue)")
                return nil
            }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.intermediateFormat, width: w, height: h, mipmapped: false)
            td.usage = s.outputTextureUsage.union(.shaderRead)
            td.storageMode = .private
            upscaledTexture = device.makeTexture(descriptor: td)
            scaler = s
            scalerKey = key
            log("Render", "MetalFX spatial \(input.width)x\(input.height) -> \(w)x\(h)")
        }
        guard let s = scaler, let out = upscaledTexture else { return nil }
        s.colorTexture = input
        s.outputTexture = out
        s.encode(commandBuffer: cmd)
        return out
        #else
        return nil
        #endif
    }
}

// BEGIN TURBO SCALE COMPARISON TIMING
/// One active profile window. Reject callbacks from a previous profile after a mid-stream switch.
final class ScaleComparisonTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var gpuSamples: [Double] = [], presentSamples: [Double] = []
    private var renderedSummary = "Messung startet mit der Profilauswahl."

    func begin(epoch newEpoch: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard newEpoch > epoch else { return }
        epoch = newEpoch; gpuSamples.removeAll(); presentSamples.removeAll()
        renderedSummary = "Messung läuft …"
    }

    func gpu(milliseconds: Double, epoch: UInt64) { record(milliseconds, epoch: epoch, forGPU: true) }
    func presented(milliseconds: Double, epoch: UInt64) { record(milliseconds, epoch: epoch, forGPU: false) }

    private func record(_ ms: Double, epoch sampleEpoch: UInt64, forGPU: Bool) {
        guard ms.isFinite, ms > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard sampleEpoch == epoch, epoch > 0 else { return }
        if forGPU {
            if gpuSamples.count < 90 { gpuSamples.append(ms) }
        } else {
            if presentSamples.count < 90 { presentSamples.append(ms) }
        }
        guard gpuSamples.count >= 90, presentSamples.count >= 90 else { return }
        func p95(_ samples: [Double]) -> Double { samples.sorted()[85] }
        renderedSummary = String(format: "Originalbilder: GPU %.1f ms · Übergabe bis Anzeige %.1f ms (95 %% der Messwerte)",
                                 p95(gpuSamples), p95(presentSamples))
        gpuSamples.removeAll(keepingCapacity: true); presentSamples.removeAll(keepingCapacity: true)
    }

    var summary: String { lock.lock(); defer { lock.unlock() }; return renderedSummary }
}
// END TURBO SCALE COMPARISON TIMING

/// Rolling per-frame render cost: GPU time of the command buffer, and wall time from the start of
/// encoding (incl. the CPU-side 420f→420v transfer for VT) until the GPU finished.
final class FrameTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var gpu: [Double] = [], total: [Double] = []
    private(set) var summary = "-"
    private var windowGPU: Double?, windowTotal: Double?, windowP95: Double?
    private var orbitLastSample: OrbitBudgetSample?
    var orbitSample: OrbitBudgetSample? { lock.lock(); defer { lock.unlock() }; return orbitLastSample }

    func add(gpu g: Double, total t: Double, label: String) {
        lock.lock(); defer { lock.unlock() }
        gpu.append(g); total.append(t)
        guard gpu.count >= 120 else { return }
        func avg(_ a: [Double]) -> Double { a.reduce(0, +) / Double(a.count) }
        let sorted = total.sorted()
        windowGPU = avg(gpu); windowTotal = avg(total); windowP95 = sorted[Int(Double(sorted.count) * 0.95)]
        if let g = windowGPU, let p = windowP95 {
            orbitLastSample = OrbitBudgetSample(at: CACurrentMediaTime(), gpuMs: g, p95Ms: p)
        }
        summary = String(format: "gpu %.2f ms (max %.2f), encode→done %.2f ms (p95 %.2f)",
                         avg(gpu), gpu.max() ?? 0, avg(total), sorted[Int(Double(sorted.count) * 0.95)])
        log("Timing", "\(label): \(summary)")
        gpu.removeAll(); total.removeAll()
    }

    var current: String { lock.lock(); defer { lock.unlock() }; return summary }
    /// What nineteen frames in twenty took from the start of encoding to the GPU being done, in ms, in the
    /// last full window; nil until the first one closes.
    var p95Total: Double? { lock.lock(); defer { lock.unlock() }; return windowP95 }
    /// Average GPU ms per frame of the last full window; nil until the first one closes.
    var recentGPU: Double? { lock.lock(); defer { lock.unlock() }; return windowGPU }
    var recentTotal: Double? { lock.lock(); defer { lock.unlock() }; return windowTotal }
}

extension Upscaler {
    /// How much each one does: off < MetalFX < VideoToolbox ML (which runs MetalFX after it).
    private var rank: Int { switch self { case .off: 0; case .metalFX: 1; case .videoToolbox: 2 } }
    /// The lower of this and `ceiling`.
    func capped(by ceiling: Upscaler) -> Upscaler { rank <= ceiling.rank ? self : ceiling }
}

// MARK: - Frame pacing

/// Mean, spread and tail of a set of intervals (ms): the numbers the pacing lines report.
struct IntervalStats: Equatable {
    var count = 0
    var mean = 0.0, sd = 0.0, p95 = 0.0, max = 0.0

    init() {}
    init(_ values: [Double]) {
        guard !values.isEmpty else { return }
        count = values.count
        mean = values.reduce(0, +) / Double(count)
        sd = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(count)).squareRoot()
        let sorted = values.sorted()
        // Nearest rank: the smallest value with at least 95 % of the samples at or below it.
        p95 = sorted[Swift.max(0, Int((Double(count) * 0.95).rounded(.up)) - 1)]
        max = sorted[count - 1]
    }

    /// Several windows as one: mean, sd and max are exact; p95 is the worst window's, which is the most that
    /// can be said without the samples.
    static func pooled(_ parts: [IntervalStats]) -> IntervalStats {
        var r = IntervalStats()
        r.count = parts.reduce(0) { $0 + $1.count }
        guard r.count > 0 else { return r }
        let n = Double(r.count)
        r.mean = parts.reduce(0) { $0 + $1.mean * Double($1.count) } / n
        let squares = parts.reduce(0) { $0 + ($1.sd * $1.sd + $1.mean * $1.mean) * Double($1.count) } / n
        r.sd = Swift.max(0, squares - r.mean * r.mean).squareRoot()
        r.p95 = parts.map(\.p95).max() ?? 0
        r.max = parts.map(\.max).max() ?? 0
        return r
    }

    var json: [String: Any] {
        func r(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        return ["count": count, "meanMs": r(mean), "sdMs": r(sd), "p95Ms": r(p95), "maxMs": r(max)]
    }
}

/// What happened to the frames of one reporting window, between the decoder and the screen.
struct PacingWindow {
    var seconds = 0.0
    /// Frames from the decoder, and those replaced before a display tick took them (or dropped by the pacer).
    var received = 0, dropped = 0
    /// Keep synthetic discards out of the automatic display guard's loss signal.
    var realSubmitted = 0, realDropped = 0
    /// Display ticks, and those with no new frame to show.
    var ticks = 0, repeats = 0
    /// Intervals between decoded frames arriving, between their RTP timestamps (the server's cadence) and
    /// between new frames reaching the screen.
    var arrival = IntervalStats(), stream = IntervalStats(), shown = IntervalStats()
    /// How many of `shown` come from draw times because the drawable reported no presentation time.
    var shownFromDrawTime = 0
    var paced = false

    var summary: String {
        guard received > 0 || ticks > 0 else { return "-" }
        return String(format: "%.1f fps in (arrival ±%.1f ms), on screen every %.1f ±%.1f ms (p95 %.1f, max %.1f), %d dropped, %d of %d ticks repeat",
                      seconds > 0 ? Double(received) / seconds : 0, arrival.sd, shown.mean, shown.sd, shown.p95, shown.max, dropped, repeats, ticks)
            + (paced ? ", paced" : "")
    }

    var json: [String: Any] {
        ["seconds": (seconds * 100).rounded() / 100, "received": received, "dropped": dropped, "ticks": ticks, "repeats": repeats,
         "originalSubmitted": realSubmitted, "originalOverwritten": realDropped,
         "arrival": arrival.json, "stream": stream.json, "shown": shown.json, "shownFromDrawTime": shownFromDrawTime, "paced": paced]
    }
}

// BEGIN TURBO DISPLAY GUARD
/// The single-slot path stays bounded. Turbo never trades a queued original for a synthetic picture.
enum TurboPendingFramePriority: Equatable {
    case replace, keepOriginal

    static func offer(pendingIsGenerated: Bool?, incomingIsGenerated: Bool, protectsOriginals: Bool,
                      pendingRepeat: Bool? = nil, incomingRepeat: Bool? = nil) -> Self {
        guard protectsOriginals, pendingIsGenerated == false else { return .replace }
        if incomingIsGenerated || (incomingRepeat == true && pendingRepeat == false) { return .keepOriginal }
        return .replace
    }
}

/// Measured after decoding/interpolation. Protect presentation, not the network or nominal game FPS.
struct TurboDisplayGuard {
    enum Transition: Equatable { case useOriginals, reduceNearNativeScale, restoreScale, retryTurbo }

    private(set) var protectsDisplay = false
    private(set) var trimsScale = false
    private var stageSince = 0.0
    private var severeStreak = 0
    private var healthyStreak = 0
    private var retried = false
    private var triedRestoringScale = false

    /// A small compromise only: the 1.09× case can qualify, not 720p → 1080p.
    static func nearNativeScale(sourceW: Int, sourceH: Int, targetW: Int, targetH: Int) -> Bool {
        guard sourceW > 0, sourceH > 0, targetW >= sourceW, targetH >= sourceH else { return false }
        let ratio = max(Double(targetW) / Double(sourceW), Double(targetH) / Double(sourceH))
        return ratio > 1 && ratio <= 1.15
    }

    mutating func observe(seconds: Double, submitted: Int, dropped: Int, shownIntervals: Int,
                          shownMeanMs: Double, unconfirmedIntervals: Int, canTrimScale: Bool = false,
                          at now: Double) -> Transition? {
        // Ignore suspension, missing present callbacks, and very slow source streams.
        guard (4.5...6.0).contains(seconds), Double(submitted) / seconds >= 24,
              shownIntervals - unconfirmedIntervals >= 45, unconfirmedIntervals <= shownIntervals / 10,
              (1...100).contains(shownMeanMs), now.isFinite else {
            severeStreak = 0; healthyStreak = 0
            return nil
        }
        let expectedMs = 1000 * seconds / Double(submitted)
        let loss = Double(dropped) / Double(submitted)
        let severe = loss >= 0.25 && shownMeanMs >= max(25, expectedMs * 1.35)
        severeStreak = severe ? min(2, severeStreak + 1) : 0
        if protectsDisplay {
            // Escalate only if original delivery still suffers in two full windows with no interpolation.
            if !trimsScale, canTrimScale, severeStreak >= 2, now - stageSince >= 10 {
                trimsScale = true; stageSince = now; severeStreak = 0; healthyStreak = 0
                return .reduceNearNativeScale
            }
            guard !retried else { return nil } // do not oscillate after the Turbo retry failed
            let healthy = loss <= 0.12 && shownMeanMs <= max(21, expectedMs * 1.2)
            healthyStreak = healthy ? min(3, healthyStreak + 1) : 0
            guard now - stageSince >= 20, healthyStreak >= 3 else { return nil }
            if trimsScale {
                guard !triedRestoringScale else { return nil }
                trimsScale = false; triedRestoringScale = true
                stageSince = now; severeStreak = 0; healthyStreak = 0
                return .restoreScale
            }
            protectsDisplay = false; retried = true; severeStreak = 0
            return .retryTurbo
        }
        guard severeStreak >= 2 || (loss >= 0.40 && shownMeanMs >= max(28, expectedMs * 1.55)) else { return nil }
        protectsDisplay = true; stageSince = now; healthyStreak = 0; severeStreak = 0
        return .useOriginals
    }
}
// END TURBO DISPLAY GUARD

/// Counts and times frames on their way to the screen. `arrived` is called on the decoder thread, `tick` on
/// the display thread and `presented` wherever Metal calls back, hence the lock.
final class PacingMeter: @unchecked Sendable {
    static let windowSeconds = 5.0
    private let lock = NSLock()
    private var window = PacingWindow()
    private var windowStart: Double?
    private var arrivals: [Double] = [], streamSteps: [Double] = [], shown: [Double] = []
    private var lastArrival: Double?, lastRTP: UInt32?
    private var lastShown: (time: Double, presented: Bool)?
    private var lastReceived = 0
    private var summary = "-"

    var current: String { lock.lock(); defer { lock.unlock() }; return summary }

    /// A decoded frame arrived; `dropped` frames were given up to make room for it.
    func arrived(at now: Double, rtp: UInt32, dropped: Int, generated: Bool = false, repeated: Bool = false, realDropped: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        if windowStart == nil { windowStart = now }
        window.received += 1
        window.dropped += dropped
        if !generated && !repeated { window.realSubmitted += 1 }
        window.realDropped += realDropped
        if let last = lastArrival { arrivals.append((now - last) * 1000) }
        if let last = lastRTP { streamSteps.append(Double(Int32(truncatingIfNeeded: rtp &- last)) / 90) }
        lastArrival = now; lastRTP = rtp
    }

    /// A display tick. Closes the window when it is due and returns it.
    @discardableResult
    func tick(at now: Double, newFrame: Bool, dropped: Int, paced: Bool) -> PacingWindow? {
        lock.lock(); defer { lock.unlock() }
        // Before the first frame there is no stream to repeat.
        guard let start = windowStart else { return nil }
        window.ticks += 1
        window.dropped += dropped
        if !newFrame { window.repeats += 1 }
        guard now - start >= Self.windowSeconds else { return nil }
        var w = window
        w.seconds = now - start
        w.arrival = IntervalStats(arrivals); w.stream = IntervalStats(streamSteps); w.shown = IntervalStats(shown)
        w.paced = paced
        window = PacingWindow(); windowStart = now
        arrivals.removeAll(keepingCapacity: true); streamSteps.removeAll(keepingCapacity: true); shown.removeAll(keepingCapacity: true)
        // A view left up after the stream ended keeps ticking: one empty window is news, the rest are not.
        defer { lastReceived = w.received }
        guard w.received > 0 || lastReceived > 0 else { return nil }
        summary = w.summary
        return w
    }

    /// A new frame reached the screen. `presented` is the drawable's presentation time, 0 when the system
    /// didn't report one (not shown, or not supported); then the time it was drawn stands in. The two clocks
    /// differ by the wait for the display, so an interval is only taken between two times of the same kind.
    func presented(at presented: Double, drawn: Double) {
        lock.lock(); defer { lock.unlock() }
        let now = (time: presented > 0 ? presented : drawn, presented: presented > 0)
        if let last = lastShown, last.presented == now.presented, now.time > last.time {
            shown.append((now.time - last.time) * 1000)
            if !now.presented { window.shownFromDrawTime += 1 }
        }
        lastShown = now
    }
}

/// Distinct decoder and physical-display observations, without draw-time or Simulator stand-ins.
final class TurboDiagnosticsMeter: @unchecked Sendable {
    private struct Window {
        var decoded = 0, repeated = 0, unique = 0
        var shownReal = 0, shownGenerated = 0
        var presentationTimes: [Double] = [], realDelays: [Double] = []
        var shownUnique = 0, queueUniqueDrop = 0, queueRepeatDrop = 0, queueUnknownDrop = 0, noDrawable = 0
        var feeder: [Double] = [], pending: [Double] = [], encode: [Double] = [], drawable: [Double] = []
        var gpuWait: [Double] = [], gpuWork: [Double] = [], submitPresent: [Double] = [], targetLate: [Double] = []
    }

    private static let seconds = 5.0
    // More than five seconds at 120 Hz, even if the overlay stalls before closing the window.
    private static let sampleLimit = 1024
    private let lock = NSLock()
    private var start: Double?
    private var window = Window()
    private var previousSummary: String?

    func decoded(at now: Double, repeated: Bool?) {
        guard now.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        if start == nil { start = now }
        window.decoded += 1
        if repeated == true { window.repeated += 1 }
        else if repeated == false { window.unique += 1 }
    }

    func queueDrop(at time: Double, repeated: Bool?) {
        lock.lock(); defer { lock.unlock() }
        guard let start, time >= start else { return }
        switch repeated {
        case true?: window.queueRepeatDrop += 1
        case false?: window.queueUniqueDrop += 1
        case nil: window.queueUnknownDrop += 1
        }
    }

    func missedDrawable(at time: Double) {
        lock.lock(); defer { lock.unlock() }
        if let start, time >= start { window.noDrawable += 1 }
    }

    func staged(at submit: Double, arrived: Double, queued: Double, started: Double, drawableWait: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let start, submit >= start else { return }
        Self.sample(queued - arrived, into: &window.feeder)
        Self.sample(started - queued, into: &window.pending)
        Self.sample(submit - started, into: &window.encode)
        Self.sample(drawableWait, into: &window.drawable)
    }

    func completedGPU(submitted: Double, start gpuStart: Double, end: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let start, submitted >= start, gpuStart > 0 else { return }
        Self.sample(gpuStart - submitted, into: &window.gpuWait)
        Self.sample(end - gpuStart, into: &window.gpuWork)
    }

    private static func sample(_ seconds: Double, into values: inout [Double]) {
        guard seconds.isFinite, seconds >= 0, values.count < sampleLimit else { return }
        values.append(seconds * 1000)
    }

    func presented(at time: Double, arrived: Double, generated: Bool,
                   repeated: Bool? = nil, submitted: Double? = nil, target: Double? = nil) {
        // Simulator and an unconfirmed drawable report zero. They are never presented samples.
        guard time.isFinite, time > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard let start, time >= start else { return } // late callback for a window already reported
        if window.presentationTimes.count < Self.sampleLimit { window.presentationTimes.append(time) }
        if generated {
            window.shownGenerated += 1
        } else {
            window.shownReal += 1
            if repeated == false {
                window.shownUnique += 1
                if let submitted { Self.sample(time - submitted, into: &window.submitPresent) }
                if let target { Self.sample(max(0, time - target), into: &window.targetLate) }
            }
            let delay = (time - arrived) * 1000
            if arrived.isFinite, delay.isFinite, delay >= 0, window.realDelays.count < Self.sampleLimit {
                window.realDelays.append(delay)
            }
        }
    }

    func summary(at now: Double) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let start else { return "Turbo: waiting for decoded frames" }
        let seconds = now - start
        guard seconds.isFinite, seconds >= Self.seconds else {
            return previousSummary ?? "Turbo: sampling first 5 s"
        }
        let w = window
        self.start = now
        window = Window()

        // Presentation callbacks may arrive out of order. Use the actual timestamps, not callback order.
        let ordered = w.presentationTimes.sorted()
        let intervals = zip(ordered, ordered.dropFirst()).compactMap { pair in
            pair.1 > pair.0 ? (pair.1 - pair.0) * 1000 : nil
        }
        let unknown = w.decoded - w.repeated - w.unique
        let visible = w.shownReal + w.shownGenerated
        let uniqueRate = w.decoded == unknown ? "n/a" : Self.rate(w.unique, seconds)
        let visibleRate = visible == 0 ? "n/a" : Self.rate(visible, seconds)
        let summary = "Decoded \(Self.rate(w.decoded, seconds)) fps | Unique est. \(uniqueRate) fps (\(w.repeated) repeats, \(unknown) unclassified) | Presented \(visibleRate) fps (\(w.shownReal) real / \(w.shownGenerated) generated) | Cadence p95 \(Self.percentile(intervals)) | App pipeline delay p95 \(Self.percentile(w.realDelays))"
        let stages = "Known new shown: \(w.shownUnique); Pending drops (new/repeat/unknown): \(w.queueUniqueDrop)/\(w.queueRepeatDrop)/\(w.queueUnknownDrop); Missing drawable after dequeue: \(w.noDrawable)"
        let timeline = "New originals p95: decoded→queued \(Self.percentile(w.feeder)), queued→render \(Self.percentile(w.pending)), render→submit \(Self.percentile(w.encode)), drawable wait \(Self.percentile(w.drawable)), submit→GPU \(Self.percentile(w.gpuWait)), GPU work \(Self.percentile(w.gpuWork)), submit→shown \(Self.percentile(w.submitPresent)), requested target→shown \(Self.percentile(w.targetLate))"
        let report = summary + "\n" + stages + "\n" + timeline
        previousSummary = report
        return report
    }

    private static func rate(_ count: Int, _ seconds: Double) -> String {
        String(format: "%.1f", Double(count) / seconds)
    }

    private static func percentile(_ values: [Double]) -> String {
        let intervals = IntervalStats(values)
        guard intervals.count > 0 else { return "n/a" }
        return String(format: "%.1f ms", intervals.p95)
    }
}

/// Smooth frame pacing: decides on which display tick each decoded frame is shown.
///
/// Frames arrive from the decoder with several ms of jitter, so "show the newest at every tick" puts them on
/// uneven ticks, or two in one tick and none in the next. Here each frame gets a due time on a steady clock:
/// its RTP timestamp (the server's own cadence) plus the smoothed difference between arrival and RTP time,
/// plus half a stream frame of margin so that a frame arriving a little late still makes its tick.
///
/// Added latency: that margin, half a stream frame (8 ms at 60 fps) on average. Where the stream's cadence
/// falls between display ticks moves it a few ms either way (simulated with 7 ms of arrival jitter: 8 to 11 ms
/// over unpaced on a 120 Hz display, 5 to 15 ms on 60 Hz). A frame is never held behind one that is due
/// (`dequeue` skips ahead), and the queue holds 3, so a burst can't add more than that.
struct FramePacer<Frame> {
    static var capacity: Int { 3 }
    /// Share of each frame's arrival error that moves the clock: about 20 frames to follow a change, and what
    /// is left of the arrival jitter is a sixth of it.
    static var gain: Double { 0.05 }
    /// No frame for this long is a stall (or the start): the clock starts again from the next frame.
    static var stall: Double { 0.25 }

    private var queue: [(frame: Frame, due: Double)] = []
    private var lastRTP: UInt32?
    private var lastArrival = -Double.infinity
    /// Stream time in seconds: RTP timestamps unwrapped from their 32 bits.
    private var media = 0.0
    /// Smoothed arrival time − stream time; nil until a frame sets it.
    private var offset: Double?
    private var synced = 0
    private var mediaSteps: [Double] = []
    private var lastTick: Double?
    private var tickSteps: [Double] = []
    private var lastRelease = -Double.infinity
    /// Stream frame interval (median RTP step) and display tick interval (median tick step), in seconds;
    /// 0 until known.
    private(set) var interval = 0.0
    private(set) var refresh = 0.0
    /// Frames dropped to keep latency down, and times the clock started again.
    private(set) var dropped = 0
    private(set) var resyncs = 0
    var count: Int { queue.count }

    /// A decoded frame arrived. `rtp` is its 90 kHz RTP timestamp.
    mutating func enqueue(_ frame: Frame, rtp: UInt32, at now: Double) {
        let step = lastRTP.map { Double(Int32(truncatingIfNeeded: rtp &- $0)) / 90_000 }
        let stalled = now - lastArrival > Self.stall
        lastRTP = rtp; lastArrival = now
        if let step, step > 0, step < Self.stall {
            media += step
            mediaSteps.append(step)
            if mediaSteps.count > 15 { mediaSteps.removeFirst() }
            interval = mediaSteps.sorted()[mediaSteps.count / 2]
        } else {
            // The first frame, or timestamps that stand still or jump: no cadence to follow. Such frames are
            // due at once, which makes a stream without usable timestamps behave exactly as unpaced.
            offset = nil
            if step != nil { mediaSteps.removeAll(); interval = 0 }
        }
        let raw = now - media
        // A frame two intervals off the clock is not jitter: the delay itself changed.
        if !stalled, let o = offset, abs(raw - o) <= 2 * interval {
            synced += 1
            // A plain average over the first frames, so that one late frame doesn't set the clock.
            offset = o + (raw - o) * max(Self.gain, 1 / Double(synced))
        } else {
            offset = raw; synced = 1; resyncs += 1
        }
        queue.append((frame, media + (offset ?? raw) + interval / 2))
        if queue.count > Self.capacity { queue.removeFirst(); dropped += 1 }
    }

    /// A display tick: the frame to show now, or nil to keep the one on screen.
    mutating func dequeue(at now: Double) -> Frame? {
        if let last = lastTick, now > last {
            tickSteps.append(now - last)
            if tickSteps.count > 9 { tickSteps.removeFirst() }
            refresh = tickSteps.sorted()[tickSteps.count / 2]
        }
        lastTick = now
        guard let head = queue.first else { return nil }
        // Hysteresis in favour of an even cadence on screen: on the tick one stream frame after the last
        // release a frame may go a little early. Without it a due time that falls near a tick boundary flips
        // between the two ticks. (With a display no faster than the stream every tick is that tick.)
        let onCadence = now - lastRelease >= interval - refresh / 2
        guard head.due <= now + (onCadence ? min(refresh / 2, interval / 4) : 0) else { return nil }
        // Catch up: when the next frame is due as well, showing this one first would only carry the delay forward.
        while queue.count > 1, queue[1].due <= now { queue.removeFirst(); dropped += 1 }
        lastRelease = now
        return queue.removeFirst().frame
    }

    mutating func reset() { self = FramePacer() }
}

#if os(iOS) && !targetEnvironment(simulator)
/// Experimental same-frame Core ML residual. CPU+ANE is permitted; actual ANE execution is not guaranteed.
/// All expensive work stays on the worker; render/decode only try-lock the single-slot mailbox.
private final class OrbitLiveWorker: @unchecked Sendable {
    static let width = 640, height = 360
    private static let encodedModel = "CAMSmQEKFQoEbHVtYRoNKgsKBQHoAoAFEKCABFIZCghyZXNpZHVhbBoNKgsKBQHoAoAFEKCABKIGZApdT1JCSVQgQ2xlYW5WaXNpb24gTGl2ZSBDTk4gdjEgNjQweDM2MCwgcmF3IHJlc2lkdWFsIG11bHRpcGxpZWQgYnkgMTYsIHN5bnRoZXRpYyB0cmFpbmluZyBvbmx5EgMxLjCiH5MGCoIDCgVjb252MRIEbHVtYRoIZmVhdHVyZXOiBucCCAgQAVABogECAwPyAQIBAcICAgEBmgMAsAQB0gWjAgqgArAKLj77BJE+GfNLvRr+oT6P8IK+O744OnAberyuJHM+kGZFPpoKe75Z/bM+BFmcPtJyNj7qsts9fybPPkPSbL6Cnqo+9kGAPhhZH762Aq49yEMdvtYdIL2oogq+Pm5iPhy4hr6zWx2+kMTAvQV9Wr7sNTw8IKG4vhc5kz4s3Jy+3L9xPhxcGD0l+QW+OUtCPuuErD0jAI8+cSWqPYpyCL7cnho8F1mEvbPnSD4sPK0+/a5gPlqkCz7pPgM/6DWZPiGngj7qUqK+ll2xvtqJGb5Pkwm/mIl/PsppjD67fbQ+9aibPTge5T1P63s+SpSxvlzAmLzmM+u+jOGRvbSqWj5Y+aQ92Y1bvqy9Iz+KJDy+TpgCv8AlIT4AJB0/nq5nPdoFIgogBR+JPliJTr67R6m+9qKMvqBxTb4d3Jk9gI42PcTZaj4KHwoEcmVsdRIIZmVhdHVyZXMaCHBvc2l0aXZlkggCUgAK6gIKBWNvbnYyEghwb3NpdGl2ZRoIcmVzaWR1YWyiBssCCAEQCFABogECAwPyAQIBAcICAgEBmgMAsAQB0gWjAgqgAnBJT70E+n29t/FVPSa7PL3X8xc+DCPcu7OsGzz2BaC9opKCvFVZkT34ZTo9Zg7nvYhaVT5QVnE+awNKvlhaKL0czQI+MOezvawhK72siem9HDiKvWkr8Tyv3H68/zKvveYqNTsy3qS9rcTMveCP6r16/jC9FUGZvd8TGD6GwsS8g78MPNuYpr3VKVm9RRmMu10t4DwpdbS9SNq1vbXTkDycbPM9MogFPX0IqL2Nvia+YhXYvRME4b6+Or++p2HUvsLx6jwgmVi9lXaevdLmhzz5INM9GVvLPnBcH75kRQW+qF3XvRK8Br5iDB09S5klPvP1/T1dZAE+sXSzPj6/Cr6ojuY8sxpMPlYRJ72Qrk8+IbNqPtmXvb5wGHm9LVFHPdoFBgoEgZEHPA=="
    private static let maxAge: Double = 0.040
    struct Output {
        let pixelBuffer: CVPixelBuffer
        let rtp: UInt32
        let arrived: Double
        let texture: MTLTexture
        let workMs: Double
    }
    enum Result { case warming, paused, miss, unsupported, hit(Output) }
    private let device: MTLDevice
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.orbit.cleanvision.live", qos: .utility)
    // Worker queue only: model and input workspace are never used concurrently.
    private var model: MLModel?
    private var input: MLMultiArray?
    private var compiledModelURL: URL?
    private var scaled = [UInt8](repeating: 0, count: 640 * 360)
    // Mailbox: always protected by lock; never hold across Core ML, pixel locks or Metal allocation.
    private var enabled = false, busy = false, ready = false, failed = false
    private var epoch: UInt64 = 0
    private var pauseUntil = 0.0
    private var latest: Output?

    init(device: MTLDevice) { self.device = device }
    deinit {
        model = nil
        if let compiledModelURL { try? FileManager.default.removeItem(at: compiledModelURL) }
    }
    static var pressure: Bool {
        let info = ProcessInfo.processInfo
        return info.thermalState == .serious || info.thermalState == .critical || info.isLowPowerModeEnabled
    }
    static func supported(_ pb: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(pb)
        return (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            && CVPixelBufferGetPlaneCount(pb) == 2 && CVPixelBufferGetWidthOfPlane(pb, 0) == 1920
            && CVPixelBufferGetHeightOfPlane(pb, 0) == 1080
    }
    func setEnabled(_ value: Bool) {
        // Short critical section. No inference waits: worker never holds the lock during work.
        lock.lock(); defer { lock.unlock() }
        if value == enabled { return }
        enabled = value; epoch &+= 1; latest = nil; pauseUntil = 0
    }
    func backOff(until time: Double) {
        lock.lock(); defer { lock.unlock() }
        pauseUntil = time; latest = nil; epoch &+= 1
    }
    func offer(_ pb: CVPixelBuffer, rtp: UInt32, arrived: Double) {
        guard Self.supported(pb), !Self.pressure, lock.try() else { return }
        guard enabled, !failed, !busy, arrived >= pauseUntil else { lock.unlock(); return }
        let ticket = epoch
        busy = true
        lock.unlock()
        queue.async { [weak self] in self?.process(pb, rtp: rtp, arrived: arrived, ticket: ticket) }
    }
    func take(_ pb: CVPixelBuffer, rtp: UInt32, now: Double) -> Result {
        guard Self.supported(pb) else { return .unsupported }
        guard !Self.pressure, lock.try() else { return .miss }
        defer { lock.unlock() }
        guard enabled else { return .paused }
        if failed { return .unsupported }
        if now < pauseUntil { return .paused }
        guard ready else { return .warming }
        guard let out = latest else { return .miss }
        guard now >= out.arrived, now - out.arrived <= Self.maxAge else { latest = nil; return .miss }
        // Both object identity AND RTP timestamp must match; never reuse on a generated or later frame.
        guard out.pixelBuffer === pb, out.rtp == rtp else { return .miss }
        latest = nil
        return .hit(out)
    }
    private func current(_ ticket: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return enabled && epoch == ticket && !failed && CACurrentMediaTime() >= pauseUntil
    }
    private func process(_ pb: CVPixelBuffer, rtp: UInt32, arrived: Double, ticket: UInt64) {
        var result: Output?
        defer {
            lock.lock()
            if enabled && epoch == ticket, let result { latest = result }
            busy = false
            lock.unlock()
        }
        guard current(ticket), !Self.pressure else { return }
        if model == nil {
            do { try loadModel() }
            catch {
                lock.lock(); failed = true; lock.unlock()
                log("OrbitLive", "Core ML model unavailable: \(error.localizedDescription)")
                return
            }
            lock.lock(); ready = true; lock.unlock()
            // Compiling/loading cannot meet this frame's deadline. Next decoded frame tries normally.
            return
        }
        guard CACurrentMediaTime() - arrived < Self.maxAge,
              let model, let input, prepare(pb, input: input), current(ticket), !Self.pressure else { return }
        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: ["luma": MLFeatureValue(multiArray: input)])
            let prediction = try model.prediction(from: provider)
            guard CACurrentMediaTime() - arrived < Self.maxAge, current(ticket), !Self.pressure,
                  let array = prediction.featureValue(for: "residual")?.multiArrayValue,
                  let texture = makeResidual(array) else { return }
            let end = CACurrentMediaTime()
            guard end - arrived <= Self.maxAge else { return }
            result = Output(pixelBuffer: pb, rtp: rtp, arrived: arrived, texture: texture, workMs: (end - arrived) * 1000)
        } catch {
            lock.lock(); failed = true; lock.unlock()
            log("OrbitLive", "Core ML inference disabled for this session: \(error.localizedDescription)")
        }
    }
    private func loadModel() throws {
        guard let bytes = Data(base64Encoded: Self.encodedModel) else { throw Failure.model }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("OrbitCleanVisionLive.mlmodel")
        try bytes.write(to: url, options: .atomic)
        let compiled = try MLModel.compileModel(at: url)
        var keepCompiled = false
        defer { if !keepCompiled { try? FileManager.default.removeItem(at: compiled) } }
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndNeuralEngine
        let loaded = try MLModel(contentsOf: compiled, configuration: config)
        let workspace = try MLMultiArray(shape: [1, NSNumber(value: Self.height), NSNumber(value: Self.width)], dataType: .float32)
        model = loaded; input = workspace; compiledModelURL = compiled; keepCompiled = true
        log("OrbitLive", "640x360 model loaded (CPU+ANE allowed, GPU excluded); physical ANE use unverified")
    }
    private enum Failure: Error { case model }
    private func prepare(_ pb: CVPixelBuffer, input: MLMultiArray) -> Bool {
        // CPU mapping/scaling occurs only on worker. Pixel buffer stays retained until done.
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return false }
        let didScale: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return false }
            var src = vImage_Buffer(data: base, height: 1080, width: 1920, rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
            return scaled.withUnsafeMutableBytes { raw in
                guard let p = raw.baseAddress else { return false }
                var dst = vImage_Buffer(data: p, height: vImagePixelCount(Self.height), width: vImagePixelCount(Self.width), rowBytes: Self.width)
                return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
            }
        }()
        guard didScale else { return false }
        let full = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let black: Float = full ? 0 : 16, range: Float = full ? 255 : 219
        let strides = input.strides.map(\.intValue)
        guard strides.count == 3, strides[1] > 0, strides[2] > 0 else { return false }
        let dest = input.dataPointer.assumingMemoryBound(to: Float.self)
        for y in 0..<Self.height { for x in 0..<Self.width {
            dest[y * strides[1] + x * strides[2]] = min(1, max(0, (Float(scaled[y * Self.width + x]) - black) / range))
        } }
        return true
    }
    private func makeResidual(_ array: MLMultiArray) -> MTLTexture? {
        guard array.shape.map(\.intValue) == [1, Self.height, Self.width] else { return nil }
        let strides = array.strides.map(\.intValue)
        guard strides.count == 3, strides[1] > 0, strides[2] > 0 else { return nil }
        var values = [Float16](repeating: 0, count: Self.width * Self.height)
        let f32 = array.dataType == .float32 ? array.dataPointer.assumingMemoryBound(to: Float.self) : nil
        let f16 = array.dataType == .float16 ? array.dataPointer.assumingMemoryBound(to: Float16.self) : nil
        guard f32 != nil || f16 != nil else { return nil }
        for y in 0..<Self.height { for x in 0..<Self.width {
            let i = y * strides[1] + x * strides[2]
            let raw: Float
            if let f32 { raw = f32[i] } else if let f16 { raw = Float(f16[i]) } else { return nil }
            guard raw.isFinite else { return nil }
            // Model predicts residual ×16; clamp before upload and avoid padding artifacts near edges.
            let edge = min(min(x, Self.width - 1 - x), min(y, Self.height - 1 - y))
            let fade = min(1, Float(edge) / 3)
            values[y * Self.width + x] = Float16(min(4.0/255, max(-4.0/255, raw / 16)) * fade)
        } }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: Self.width, height: Self.height, mipmapped: false)
        d.storageMode = .shared; d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        values.withUnsafeBytes { raw in
            if let p = raw.baseAddress { texture.replace(region: MTLRegionMake2D(0, 0, Self.width, Self.height), mipmapLevel: 0, withBytes: p, bytesPerRow: Self.width * MemoryLayout<Float16>.stride) }
        }
        return texture
    }
}
#endif

#if os(iOS)
/// Explicit one-shot capture, RAM only. Decoder thread does no pixel copies or GPU work.
final class OrbitMotionCapture: @unchecked Sendable {
    static let shared = OrbitMotionCapture()
    struct Pair { let a: CVPixelBuffer; let b: CVPixelBuffer; let ticks: UInt32 }
    private let lock = NSLock()
    private var owner: ObjectIdentifier?
    private var first: (CVPixelBuffer, UInt32)?
    private var pair: Pair?
    private var deadline: Double = 0
    private var capturedAt: Double = 0
    private var generation: UInt64 = 0
    private func expire(after seconds: Double, ticket: UInt64) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now()+seconds) { [weak self] in
            guard let self else { return }; self.lock.lock(); defer { self.lock.unlock() }
            guard self.generation == ticket else { return }
            self.owner=nil; self.first=nil; self.pair=nil
        }
    }
    func arm(owner: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1; self.owner=owner; first=nil; pair=nil; deadline=CACurrentMediaTime()+8
        expire(after:8,ticket:generation)
    }
    func offer(owner: ObjectIdentifier, pixel: CVPixelBuffer, rtp: UInt32, repeatFrame: Bool?, cut: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard self.owner == owner else { return }
        guard CACurrentMediaTime() <= deadline else { self.owner=nil; first=nil; return }
        guard repeatFrame == false, CVPixelBufferGetWidth(pixel)==1920, CVPixelBufferGetHeight(pixel)==1080 else { return }
        let fmt=CVPixelBufferGetPixelFormatType(pixel)
        guard fmt==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return }
        if let (prior, ts)=first {
            let ticks=rtp &- ts
            if !cut, (1000...4500).contains(ticks), CVPixelBufferGetPixelFormatType(prior)==fmt {
                pair=Pair(a:prior,b:pixel,ticks:ticks); capturedAt=CACurrentMediaTime(); first=nil; self.owner=nil
                generation &+= 1; expire(after:600,ticket:generation)
                return
            }
        }
        first=(pixel,rtp)
    }
    func status() -> String {
        lock.lock(); defer { lock.unlock() }
        if pair != nil && CACurrentMediaTime()-capturedAt>600 { pair=nil }
        if let pair { return String(format:"Bildpaar im RAM · %.1f ms Abstand",Double(pair.ticks)/90) }
        if owner != nil && CACurrentMediaTime()<=deadline { return "Warte auf zwei verschiedene NV12-Bilder …" }
        owner=nil; first=nil; return "Kein Bildpaar vorhanden. Optional im GTA-Menü aufnehmen."
    }
    func take() -> Pair? {
        lock.lock(); defer { lock.unlock() }
        defer { generation &+= 1; pair=nil; first=nil; owner=nil }
        guard CACurrentMediaTime()-capturedAt<=600 else { return nil }
        return pair
    }
    func clear() { lock.lock(); defer { lock.unlock() }; generation &+= 1; owner=nil; first=nil; pair=nil }
}
#endif
