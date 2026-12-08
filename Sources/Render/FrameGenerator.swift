import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import Metal
import QuartzCore
import WebRTC

/// Frame generation: sits between the decoder and the renderer and, while the game runs below 60 fps,
/// puts a generated picture between every two real ones.
///
/// What it does with the decoder's frames, once switched on (nothing switches it off again but the setting):
/// - every frame is given a time to be shown at, by its RTP timestamp, and passed on then;
/// - a new picture B a thirtieth of a second or more after the last has a generated picture before it, the
///   one that belongs a sixtieth of a second before B (halfway, for a 30 fps game);
/// - the repeat of a picture that a game below 60 fps has in a 60 fps stream is left out, its slot being
///   the generated frame's;
/// - a 60 fps game's frames, and a picture that stands still, are passed on as they are, at their times.
///
/// When the two are passed on is set by the frames' RTP timestamps (`FrameClock`), not by when B arrived:
/// frames arrive unevenly, and the rhythm on screen should not. An odd step now and then (a frame the stream
/// lost, a picture the game held a frame too long) keeps the rhythm too: the generated picture is the one
/// that belongs half an interval before B, wherever that lies between the two (three quarters of the way
/// from the last picture, with one missing).
///
/// What was tried to get rid of the half interval's wait, by predicting the picture after B instead of
/// interpolating up to it: the interpolator answers a phase beyond 1 with B itself, and VideoToolbox's
/// optical flow, to warp B by, takes 15 to 35 ms a frame on an M1 Max where the interpolation takes 5.
///
/// So a real frame reaches the screen later than without it by half a frame interval (16.7 ms), the time
/// the generated one takes and what the clock holds back for late frames, and that is the price: the game
/// looks like 60 fps and responds a little later than at 30.
///
/// The generated picture comes from VideoToolbox's low-latency frame interpolation (macOS 26, iOS 26), which
/// takes at most 1280×720 at a time; `FrameGenPlan` says how a larger picture is fitted to that. The tiles are
/// cut and put back together on the GPU, in the command buffer the interpolation runs in.
/// Keeps the GPU from slowing down between frames.
///
/// A GPU that is idle for even a millisecond between two generated frames takes two to three times as long
/// over the next one (measured on an M1 Max, one frame every thirtieth of a second: 22 ms against 7 for a
/// 1080p picture in one pass, 39 against 15 in four tiles), and every one of those milliseconds is a
/// millisecond the real frames are held back. A burst of work before each frame doesn't help, nor does a
/// job every millisecond; only never being idle does. So while frames are being generated, a thread keeps
/// it busy with small copies: about a quarter of one CPU core, and a GPU that doesn't rest.
final class GPUKeepAwake: @unchecked Sendable {
    private let queue: MTLCommandQueue
    private let from: MTLTexture, to: MTLTexture
    private let lock = NSLock()
    private var until: CFTimeInterval = 0
    private var running = false

    init?(device: MTLDevice) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 256, height: 256, mipmapped: false)
        d.storageMode = .private
        guard let queue = device.makeCommandQueue(), let a = device.makeTexture(descriptor: d), let b = device.makeTexture(descriptor: d) else { return nil }
        self.queue = queue; from = a; to = b
    }

    /// Stay busy for this long from now; called with every frame, so that it ends by itself when they do.
    func stay(for seconds: Double = 0.25) {
        lock.lock()
        until = CACurrentMediaTime() + seconds
        let start = !running
        running = true
        lock.unlock()
        guard start else { return }
        let thread = Thread { [weak self] in
            while let self, self.once() {}
        }
        thread.name = "app.igreenlight.framegen.keepawake"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() { lock.lock(); until = 0; lock.unlock() }

    private func once() -> Bool {
        lock.lock()
        let go = CACurrentMediaTime() < until
        if !go { running = false }
        lock.unlock()
        guard go else { return false }
        autoreleasepool {
            guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return }
            blit.copy(from: from, to: to)
            blit.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
        }
        return true
    }
}

final class FrameGenerator: @unchecked Sendable {
    /// A frame for the renderer: one of the decoder's, or a generated one.
    struct Output {
        let frame: RTCVideoFrame
        let rtp: UInt32
        /// When the decoder delivered the frame this one is (or was made for).
        let arrivedAt: CFTimeInterval
        let generated: Bool
        var isRepeat: Bool?
        /// When it is passed on (host time), for a frame that has a place in the rhythm; nil for one that is
        /// simply passed on. The renderer shows it a fixed time after this, see `MetalVideoRenderer.submit`.
        var presentAt: CFTimeInterval?
    }


    private let emit: (Output) -> Void
    /// Frames are looked at and generated here, in the order they arrived.
    private let queue = DispatchQueue(label: "app.igreenlight.framegen", qos: .userInteractive)
    /// Scheduled frames are passed on from here, so that they are on time while the next one is being generated.
    private let timerQueue = DispatchQueue(label: "app.igreenlight.framegen.timer", qos: .userInteractive)
    private let engineBox: AnyObject?
    private let engineNote: String

    // Guarded by `lock`.
    private let lock = NSLock()
    private var currentMode: FrameGeneration = .off
    private var deliveryEpoch = FrameDeliveryEpoch()
    private var workWatchdog = FrameWorkWatchdog()
    private static let bypassStatus = "interpolator stalled; passing through real frames"
    private var currentStatus = "off"
    private var keepsAwake = true
    private var isSuspended = false
    private let awake: GPUKeepAwake?
    private var backlog = 0
    /// Frames with a time to be passed on at, in order.
    private var scheduled: [(id: Int, output: Output)] = []
    private var nextID = 0
    /// Held around taking scheduled frames and passing a frame on, so that the two queues can't swap two frames.
    private let emitLock = NSLock()

    // Only touched on `queue`.
    /// The frames a new picture had before it lately (the stream frames its step took, less one; at most `maxDepth`).
    private var holds: [Int] = []
    private var lastChange: LumaChange?
    /// For callers that don't say how a frame differs from the one before (decoder thread).
    private var watch = RepeatWatch()
    static let maxDepth = 3
    private var seen = (frames: 0, repeats: 0, sinceLog: 0, generated: 0, skipped: 0, why: "")
    private var clock = FrameClock()
    /// Seconds allowed for generating a frame: what nine in ten lately took. The slowest one in ten is then
    /// late by itself, instead of every frame waiting for it.
    private var budget = 0.0
    private var recentMs: [Double] = []
    private var averageDelay = 0.0
    private var previous: CVPixelBuffer?
    private var previousRTP: UInt32 = 0
    private var generating = false
    private var averageMs = 0.0
    private var generatedCount = 0
    private struct DeadlineKey: Equatable {
        let mode: FrameGeneration
        let width, height: Int
        let pixelFormat: OSType
    }
    private var turboDeadline = TurboInterpolationDeadline()
    private var turboDeadlineKey: DeadlineKey?
    private var turboGovernor = TurboFrameGovernor()
    private var turboEffectiveMode: FrameGeneration?
    private var turboWarmAt = -Double.infinity
    private var turboProduced = 0, turboDiscarded = 0

    /// `emit` is called for every frame to show, in order, on one of the generator's queues.
    init(device: MTLDevice, emit: @escaping (Output) -> Void) {
        self.emit = emit
        awake = GPUKeepAwake(device: device)
        #if targetEnvironment(simulator)
        engineBox = nil
        engineNote = "not available in the Simulator"
        #else
        if #available(macOS 26.0, iOS 26.0, *) {
            if VTLowLatencyFrameInterpolationConfiguration.isSupported, let engine = FrameInterpolationEngine(device: device) {
                engineBox = engine
                engineNote = ""
            } else {
                engineBox = nil
                engineNote = "not supported on this device"
            }
        } else {
            engineBox = nil
            #if os(macOS)
            engineNote = "needs macOS 26"
            #else
            engineNote = "needs iOS 26"
            #endif
        }
        #endif
    }

    /// Any thread. Off: the renderer takes the decoder's frames itself and `push` is not called.
    var mode: FrameGeneration {
        get { lock.lock(); defer { lock.unlock() }; return currentMode }
        set {
            emitLock.lock()
            lock.lock()
            if newValue != currentMode {
                currentMode = newValue
                invalidateDeliveryLocked(resetModel: true)
                currentStatus = newValue == .off ? "off" : (workWatchdog.bypass ? Self.bypassStatus : "starting")
            }
            lock.unlock()
            emitLock.unlock()
        }
    }

    /// Both locks held. Enqueue reset before any decoder callback can enqueue a frame for the new epoch.
    private func invalidateDeliveryLocked(resetModel: Bool) {
        deliveryEpoch.invalidate()
        scheduled.removeAll()
        backlog = 0
        workWatchdog.discardPending()
        awake?.stop()
        queue.async { [weak self] in self?.forget(resetModel: resetModel) }
    }

    /// Keep the GPU busy between frames while generating (`GPUKeepAwake`): faster frames, more power.
    var keepGPUAwake: Bool {
        get { lock.lock(); defer { lock.unlock() }; return keepsAwake }
        set { lock.lock(); keepsAwake = newValue; lock.unlock(); if !newValue { awake?.stop() } }
    }

    /// In the background (iOS): no work for the GPU, which the system doesn't allow there. Frames are passed on as they come.
    var suspended: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isSuspended }
        set {
            emitLock.lock()
            lock.lock()
            if newValue != isSuspended {
                isSuspended = newValue
                invalidateDeliveryLocked(resetModel: false)
                if currentMode != .off {
                    currentStatus = newValue ? "paused in background" : (workWatchdog.bypass ? Self.bypassStatus : "starting")
                }
            }
            lock.unlock()
            emitLock.unlock()
        }
    }

    /// For the stats overlay: what it is doing and what a generated frame costs.
    var status: String { lock.lock(); defer { lock.unlock() }; return currentStatus }

    /// A frame from the decoder (decoder thread). It comes back through `emit`, at once or a little later.
    @discardableResult
    func push(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval) -> Bool {
        push(frame, rtp: rtp, at: time, change: watch.change(to: (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer))
    }

    /// A rejected frame must be submitted directly, including when the generation queue stopped making progress.
    @discardableResult
    func push(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval, change: LumaChange?) -> Bool {
        lock.lock()
        guard currentMode != .off, !isSuspended, !workWatchdog.bypass else { lock.unlock(); return false }
        let now = CACurrentMediaTime()
        if workWatchdog.stalled(at: now) {
            lock.unlock()
            // Match the publisher's lock order. Invalidate before returning false so old
            // queued or timer-driven outputs cannot overtake the renderer's direct frames.
            emitLock.lock()
            lock.lock()
            if currentMode != .off, !isSuspended, workWatchdog.tripIfStalled(at: CACurrentMediaTime()) {
                invalidateDeliveryLocked(resetModel: true)
                currentStatus = Self.bypassStatus
            }
            let routeDirect = currentMode == .off || isSuspended || workWatchdog.bypass
            if !routeDirect {
                // A completion or mode change won the race. Keep the current generation route.
                enqueueLocked(frame, rtp: rtp, at: time, change: change, now: CACurrentMediaTime())
            }
            lock.unlock()
            emitLock.unlock()
            return !routeDirect
        }
        enqueueLocked(frame, rtp: rtp, at: time, change: change, now: now)
        lock.unlock()
        return true
    }

    /// Called only with lock held after checking the route.
    private func enqueueLocked(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval, change: LumaChange?, now: CFTimeInterval) {
        let epoch = deliveryEpoch.current
        workWatchdog.queued(at: now)
        backlog += 1
        let behind = backlog > 2
        // Turbo warms only in short bursts after measured slow work, not for each decoded frame.
        if keepsAwake && currentMode != .turbo && engineNote.isEmpty { awake?.stay() }
        queue.async { [weak self] in self?.handle(frame, rtp: rtp, at: time, change: change, behind: behind, epoch: epoch) }
    }

    private func setStatus(_ text: String, epoch: UInt64) {
        lock.lock()
        if deliveryEpoch.accepts(epoch) { currentStatus = text }
        lock.unlock()
    }

    private func setTurboStatus(_ text: String, epoch: UInt64) {
        setStatus("Turbo \(text) · \(turboProduced) sent / \(turboDiscarded) discarded", epoch: epoch)
    }

    private func forget(resetModel: Bool) {
        holds = []
        clock = FrameClock()
        budget = 0; averageDelay = 0; recentMs = []
        previous = nil
        generating = false
        averageMs = 0; generatedCount = 0
        turboGovernor = TurboFrameGovernor()
        turboEffectiveMode = nil
        turboWarmAt = -.infinity
        turboDeadline = TurboInterpolationDeadline(); turboDeadlineKey = nil
        turboProduced = 0; turboDiscarded = 0
        #if !targetEnvironment(simulator)
        if resetModel, #available(macOS 26.0, iOS 26.0, *) { (engineBox as? FrameInterpolationEngine)?.reset() }
        #endif
    }

    /// Passes `output` on now, after every frame still waiting for its time.
    private func pass(_ output: Output, epoch: UInt64) {
        emitLock.lock()
        defer { emitLock.unlock() }
        lock.lock()
        guard deliveryEpoch.accepts(epoch) else { lock.unlock(); return }
        let waiting = scheduled
        scheduled.removeAll()
        lock.unlock()
        for item in waiting { emit(item.output) }
        emit(output)
    }

    /// Avoid bursting stale intermediate frames when Turbo falls back to live passthrough.
    private func turboPass(_ output: Output, epoch: UInt64) {
        emitLock.lock()
        defer { emitLock.unlock() }
        lock.lock()
        guard deliveryEpoch.accepts(epoch) else { lock.unlock(); return }
        let newestReal = scheduled.last { !$0.output.generated }?.output
        let discarded = scheduled.lazy.filter { $0.output.generated }.count
        scheduled.removeAll()
        let active = currentMode == .turbo
        lock.unlock()
        if active {
            // The new decoded frame supersedes all held frames.
            seen.skipped += discarded
            turboDiscarded += discarded
            if newestReal != nil || discarded > 0 { seen.why = "turbo passthrough" }
            emit(output)
        }
    }

    /// Passes `output` on at `due` (or now, if that is past), after the frames scheduled before it.
    private func pass(_ output: Output, at due: CFTimeInterval, epoch: UInt64) {
        lock.lock()
        guard deliveryEpoch.accepts(epoch) else { lock.unlock(); return }
        nextID += 1
        let id = nextID
        var output = output
        output.presentAt = due
        scheduled.append((id, output))
        lock.unlock()
        let delay = due - CACurrentMediaTime()
        guard delay > 0.0005 else { release(through: id); return }
        // A timer of its own, strict: asyncAfter may be late by a tenth of the delay.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        timer.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            autoreleasepool { self?.release(through: id) }
            timer.cancel()
        }
        timer.resume()
    }

    private func release(through id: Int) {
        emitLock.lock()
        lock.lock()
        let count = scheduled.firstIndex { $0.id == id }.map { $0 + 1 } ?? 0
        let due = Array(scheduled.prefix(count))
        scheduled.removeFirst(count)
        lock.unlock()
        for item in due { emit(item.output) }
        emitLock.unlock()
    }

    private func handle(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval, change: LumaChange?, behind: Bool, epoch: UInt64) {
        // A pool of its own: the queue is never idle while a stream runs, and what is autoreleased here
        // (frames, textures, command buffers) would otherwise wait for a drain that doesn't come.
        autoreleasepool { handleFrame(frame, rtp: rtp, at: time, change: change, behind: behind, epoch: epoch) }
        lock.lock()
        if deliveryEpoch.accepts(epoch) { workWatchdog.finished(at: CACurrentMediaTime()) }
        lock.unlock()
    }

    /// Switched on, it generates: there is no rate the game has to run at and nothing that switches it off.
    /// Every frame is given its time by the clock; a new picture far enough from the last has a generated
    /// one before it. What is left out is only what can't be done or would be wrong: a picture between two
    /// scenes, a picture while the model loads, and a frame's generated picture when frames are arriving
    /// faster than they are dealt with (that one frame's, the next is tried again).
    private func handleFrame(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval, change: LumaChange?, behind: Bool, epoch: UInt64) {
        lock.lock()
        guard deliveryEpoch.accepts(epoch) else { lock.unlock(); return }
        backlog -= 1
        let selectedMode = currentMode, background = isSuspended
        lock.unlock()
        // Switched off while this frame waited: the renderer has taken newer ones itself by now.
        guard selectedMode != .off else { return }
        let real = Output(frame: frame, rtp: rtp, arrivedAt: time, generated: false, isRepeat: change?.isRepeat)
        guard !background else {
            previous = nil
            pass(real, epoch: epoch)
            return
        }
        var mode = selectedMode
        if selectedMode == .turbo {
            let now = CACurrentMediaTime(), pressure = Self.turboPressure()
            turboGovernor.recordCadence(rtp: rtp, repeated: change?.isRepeat)
            if pressure != .normal { awake?.stop() }
            if behind { turboGovernor.recordBacklog(at: now) }
            let route = turboGovernor.route(at: now, pressure: pressure)
            let reason: String?
            switch route {
            case .interpolate(let profile): mode = profile; reason = engineNote.isEmpty ? nil : engineNote
            case .passthrough(let why): reason = why
            }
            if let reason {
                turboEffectiveMode = nil
                previous = nil; holds = []; clock = FrameClock()
                awake?.stop()
                turboPass(real, epoch: epoch)
                setTurboStatus("passthrough (\(reason))", epoch: epoch)
                return
            }
            if turboEffectiveMode != mode {
                turboEffectiveMode = mode
                // Turbo resumes with the same model after a pause.
                recentMs = []; budget = 0; averageMs = 0; averageDelay = 0; generatedCount = 0
                generating = false
            }
        }
        guard let buffer = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer, Self.readable(buffer) else {
            // Nothing to work on: not a picture in memory the GPU can read, or not 8-bit.
            previous = nil
            setStatus("needs an 8-bit stream decoded in hardware", epoch: epoch)
            if selectedMode == .turbo { turboPass(real, epoch: epoch) } else { pass(real, epoch: epoch) }
            return
        }
        let ticks = previous == nil ? Int32(0) : Int32(truncatingIfNeeded: rtp &- previousRTP)
        // A break in the stream (the first frame, a stall, timestamps that jump): the clock starts over.
        if previous == nil || ticks <= 0 || ticks > FrameCadence.moving.upperBound { clock = FrameClock() }
        let half = Double(FrameCadence.slot) / 90_000
        // How many generated frames a step is given room for: as many as the game's pictures lately had
        // stream frames between them (one at 30 fps, two at 20), when that happened more than once or twice.
        let depth = (1...Self.maxDepth).last { d in holds.filter { $0 >= d }.count >= 3 } ?? 1
        // When this frame is due: its generated ones come before it, a 60th apart, the first once it can be
        // ready (they are made together), counting from when this frame would have arrived had nothing held it up.
        let scheduledDue = clock.arrived(rtp: rtp, at: time) + clock.margin + budget + Double(depth) * half
        // Cap intentional holding from decoder arrival, not a claim about input-to-photon latency.
        let due = selectedMode == .turbo ? min(scheduledDue, time + 0.036) : scheduledDue

        let isRepeat = previous != nil && (change?.isRepeat ?? false)
        if let change { lastChange = change }
        seen.frames += 1; seen.sinceLog += 1
        if isRepeat { seen.repeats += 1 }
        if seen.sinceLog >= 600 {
            log("FrameGen", String(format: "last 600 frames: %d repeats, %d generated, %d not (%@); up to %d between two pictures; last change %.2f %% moved, %d clusters; %.1f ms a generated frame",
                               seen.repeats, seen.generated, seen.skipped, seen.why.isEmpty ? "-" : seen.why, depth, (lastChange?.moved ?? 0) * 100, lastChange?.clusters ?? 0, averageMs))
            seen = (seen.frames, 0, 0, 0, 0, "")
        }
        if isRepeat {
            // The picture again. While the game may still be on its way to the next one, its place is a
            // generated frame's, and touched up it is the better copy to generate from. Later than that
            // the picture is standing still, and it is shown.
            if ticks > 0, ticks <= Int32(depth + 1) * FrameCadence.slot + FrameCadence.slot / 2 { previous = buffer } else { pass(real, at: due, epoch: epoch) }
            return
        }
        let last = previous, lastRTP = previousRTP
        previous = buffer; previousRTP = rtp
        func skip(_ why: String) {
            seen.skipped += 1; seen.why = why
            setStatus(why, epoch: epoch)
        }
        // Stream frames this step took: 2 for a 30 fps game's.
        let slots = Int((Double(ticks) / Double(FrameCadence.slot)).rounded())
        if last != nil, ticks > 0, ticks <= FrameCadence.moving.upperBound {
            holds.append(min(Self.maxDepth, max(0, slots - 1)))
            if holds.count > 30 { holds.removeFirst() }
        }
        // A step with no room for a picture in it (a 60 fps frame), or none to fill (a break).
        guard let last, ticks >= FrameCadence.long, ticks <= FrameCadence.moving.upperBound else { pass(real, at: due, epoch: epoch); return }
        guard engineNote.isEmpty else { skip(engineNote); pass(real, at: due, epoch: epoch); return }
        #if targetEnvironment(simulator)
        pass(real, at: due, epoch: epoch)
        #else
        guard #available(macOS 26.0, iOS 26.0, *), let engine = engineBox as? FrameInterpolationEngine else { pass(real, at: due, epoch: epoch); return }
        guard CVPixelBufferGetWidth(last) == CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(last) == CVPixelBufferGetHeight(buffer),
              CVPixelBufferGetPixelFormatType(last) == CVPixelBufferGetPixelFormatType(buffer) else { skip("the picture changed size"); pass(real, at: due, epoch: epoch); return }
        // A new scene: nothing lies between the two pictures.
        if let change, change.isCut { pass(real, at: due, epoch: epoch); return }
        // Frames are waiting behind this one: its generated pictures would only make them wait longer.
        guard !behind else {
            skip("behind: a generated frame left out")
            if selectedMode == .turbo { turboPass(real, epoch: epoch) } else { pass(real, at: due, epoch: epoch) }
            return
        }
        // The pictures of the stream frames before this one, as many as there is room for, the earliest first,
        // made together.
        let began = CACurrentMediaTime()
        var backs = Array(stride(from: min(slots - 1, depth), through: 1, by: -1))
        if selectedMode == .turbo {
            let key = DeadlineKey(mode: mode, width: CVPixelBufferGetWidth(buffer),
                                  height: CVPixelBufferGetHeight(buffer), pixelFormat: CVPixelBufferGetPixelFormatType(buffer))
            if turboDeadlineKey != key {
                turboDeadlineKey = key
                turboDeadline = TurboInterpolationDeadline()
            }
            let eligible = turboDeadline.slots(backs, now: began, originalDue: due, spacing: half)
            if eligible.count < backs.count {
                turboDiscarded += backs.count - eligible.count
                skip("preflight: interpolation deadline")
            }
            backs = eligible
            guard !backs.isEmpty else { pass(real, at: due, epoch: epoch); return }
        }
        let pictures: [CVPixelBuffer], plan: FrameGenPlan, firstLiveBatch: Bool
        switch engine.generate(previous: last, current: buffer, previousRTP: lastRTP, currentRTP: rtp, mode: mode,
                               phases: backs.map { Float(1 - Double($0) * Double(FrameCadence.slot) / Double(ticks)) }) {
        case .frames(let p, let q, let first): pictures = p; plan = q; firstLiveBatch = first
        case .unavailable(let why): skip(why); pass(real, at: due, epoch: epoch); return
        }
        let completed = CACurrentMediaTime()
        var delivered = 0
        for (back, picture) in zip(backs, pictures) {
            let displayDue = due - Double(back) * half
            if selectedMode == .turbo && displayDue < completed - 0.004 {
                turboDiscarded += 1
                skip("missed interpolation deadline")
                continue
            }
            delivered += 1
            let midRTP = rtp &- UInt32(back) &* UInt32(FrameCadence.slot)
            let made = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: frame.rotation, timeStampNs: frame.timeStampNs)
            made.timeStamp = Int32(bitPattern: midRTP)
            pass(Output(frame: made, rtp: midRTP, arrivedAt: time, generated: true), at: due - Double(back) * half, epoch: epoch)
        }
        pass(real, at: due, epoch: epoch)
        let ms = (completed - began) * 1000
        if selectedMode == .turbo {
            if firstLiveBatch {
                log("FrameGen", "First live batch excluded from sustained Turbo load: \(String(format: "%.1f", ms)) ms")
            } else {
                turboGovernor.record(milliseconds: ms, at: completed)
                turboDeadline.record(seconds: completed - began, at: completed)
            }
            if (8...12).contains(ms), completed - turboWarmAt > 0.5,
               Self.turboPressure() == .normal {
                lock.lock()
                if deliveryEpoch.accepts(epoch), keepsAwake, !isSuspended {
                    turboWarmAt = completed
                    awake?.stay(for: 0.040)
                }
                lock.unlock()
            }
        }
        recentMs.append(ms)
        if recentMs.count > 40 { recentMs.removeFirst() }
        averageMs = generatedCount == 0 ? ms : averageMs * 0.9 + ms * 0.1
        generatedCount += delivered
        seen.generated += delivered
        if !generating { generating = true; log("FrameGen", "generating up to 60 fps, \(plan.summary), first frame \(String(format: "%.1f", ms)) ms") }
        // No more than a frame's worth: slower than that, the frames come out late instead of later and later.
        budget = min(0.030, recentMs.sorted()[min(recentMs.count - 1, recentMs.count * 9 / 10)] / 1000 + 0.001)
        let delay = max(due, CACurrentMediaTime()) - time
        averageDelay = averageDelay == 0 ? delay : averageDelay * 0.9 + delay * 0.1
        if selectedMode == .turbo {
            turboProduced += delivered
            setTurboStatus(String(format: "%@: %@, %.1f ms interpolation, %.0f ms real-frame wait", mode.rawValue, plan.summary, averageMs, averageDelay * 1000), epoch: epoch)
        } else {
            setStatus(String(format: "up to 60 fps, %@, %.1f ms a go, real frames %.0f ms later", plan.summary, averageMs, averageDelay * 1000), epoch: epoch)
        }
        #endif
    }

    private static func turboPressure() -> TurboFrameGovernor.Pressure {
        let info = ProcessInfo.processInfo
        switch info.thermalState {
        case .critical: return .critical
        case .serious: return .elevated
        case .nominal, .fair: return info.isLowPowerModeEnabled ? .elevated : .normal
        @unknown default: return .elevated
        }
    }

    /// 8-bit biplanar: what the comparison and the interpolator read.
    private static func readable(_ buffer: CVPixelBuffer) -> Bool {
        let f = CVPixelBufferGetPixelFormatType(buffer)
        return f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
}

// BEGIN TURBO INTERPOLATION DEADLINE
/// Times measured around the whole workload: tile preparation, model, and GPU composition.
/// The display's post-compute deadline check still applies if our estimate is wrong.
struct TurboInterpolationDeadline {
    private static let margin = 0.0015
    private var samples: [Double] = []
    private var expected: Double?
    private var lastSample = -Double.infinity
    private var lastProbe = -Double.infinity

    mutating func record(seconds: Double, at now: Double) {
        guard seconds.isFinite, seconds > 0, now.isFinite else { return }
        samples.append(seconds)
        if samples.count > 16 { samples.removeFirst() }
        lastSample = now
        // Cache an upper estimate, not the fastest of the recent runs.
        if samples.count >= 3 {
            let ordered = samples.sorted()
            expected = ordered[(9 * ordered.count - 1) / 10]
        }
    }

    mutating func slots(_ candidates: [Int], now: Double, originalDue: Double, spacing: Double) -> [Int] {
        guard let expected else { return candidates }  // Model setup/initial timing unchanged.
        let usable = candidates.filter { originalDue - Double($0) * spacing - now >= expected + Self.margin }
        if !usable.isEmpty { return usable }
        // A faster device state can recover. At most one probe every two seconds, only for the
        // last slot, and only if the previous estimate still fits before the real frame is due.
        if now - max(lastSample, lastProbe) >= 2, let last = candidates.last,
           originalDue - Double(last) * spacing - now >= 0.008,
           originalDue - now >= expected + Self.margin {
            lastProbe = now
            return [last]
        }
        return []
    }
}
// END TURBO INTERPOLATION DEADLINE

// BEGIN FRAME MODEL WARMUP
/// One warm-up sample per actual VideoToolbox session, not per route toggle or log line.
struct FrameModelWarmup {
    private var isFirst = true

    mutating func recordSuccessfulBatch() -> Bool {
        defer { isFirst = false }
        return isFirst
    }
}
// END FRAME MODEL WARMUP

#if !targetEnvironment(simulator)
/// The GPU side of `FrameGenerator`: cuts two frames into the plan's tiles, has VideoToolbox interpolate each
/// tile and puts the result together at the frames' own size and format. Used from one queue at a time.
@available(macOS 26.0, iOS 26.0, *)
final class FrameInterpolationEngine: @unchecked Sendable {
    /// Pictures between two frames that one call makes at most (a 15 fps game's three).
    static let maxPhases = 3

    enum Result {
        case frame(CVPixelBuffer, FrameGenPlan)
        case unavailable(String)
    }

    struct Key: Hashable { let plan: FrameGenPlan; let format: OSType }

    private final class Session {
        let key: Key
        var processors: [VTFrameProcessor] = []
        var warmup = FrameModelWarmup()
        var sourcePool: CVPixelBufferPool?, destinationPool: CVPixelBufferPool?, outputPool: CVPixelBufferPool?
        init(key: Key) { self.key = key }

        deinit {
            // A generating call retains its session through the bounded callback wait. After a
            // timeout, only this cleanup path can touch the retired processors, off the video queues.
            let retired = processors
            guard !retired.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async {
                for processor in retired { _ = IGLCatchingException({ processor.endSession() }) }
            }
        }
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var lastRestart: CFAbsoluteTime = 0
    private var textureCache: CVMetalTextureCache?
    private let copyLuma: MTLRenderPipelineState, copyChroma: MTLRenderPipelineState
    private let composeLuma: MTLRenderPipelineState, composeChroma: MTLRenderPipelineState

    private let lock = NSLock()
    private var session: Session?
    private var pendingKey: Key?
    private var setupEpoch = FrameDeliveryEpoch()
    private var failedKeys = Set<Key>()
    private var callbackTimedOut = false
    private static let callbackTimeout = "VideoToolbox callback timed out; passing through real frames"
    private let setupQueue = DispatchQueue(label: "app.igreenlight.framegen.setup", qos: .userInitiated)
    /// The tiles of the frame that was `current` last time, which is `previous` this time.
    /// The tiles of the two pictures last worked on: the next call is for the same two, or for the later one and a new one.
    private var cached: [(buffer: CVPixelBuffer, key: Key, tiles: [CVPixelBuffer])] = []

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(), let lib = try? device.makeDefaultLibrary(bundle: .main) else { return nil }
        func pipeline(_ fragment: String, _ format: MTLPixelFormat) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
            d.fragmentFunction = lib.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = format
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let cl = pipeline("framegen_copy_fragment", .r8Unorm), let cc = pipeline("framegen_copy_fragment", .rg8Unorm),
              let ml = pipeline("framegen_compose_fragment", .r8Unorm), let mc = pipeline("framegen_compose_fragment", .rg8Unorm) else { return nil }
        self.device = device
        commandQueue = queue
        copyLuma = cl; copyChroma = cc; composeLuma = ml; composeChroma = mc
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// The picture halfway between `previous` and `current` (same size and format, 8-bit biplanar), at their
    /// size. Blocks until the GPU is done. `.unavailable` while the model loads, and when it can't be done.
    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, previousRTP: UInt32, currentRTP: UInt32, mode: FrameGeneration, phase: Float = 0.5) -> Result {
        switch generate(previous: previous, current: current, previousRTP: previousRTP, currentRTP: currentRTP, mode: mode, phases: [phase]) {
        case .frames(let pictures, let plan, _): return .frame(pictures[0], plan)
        case .unavailable(let why): return .unavailable(why)
        }
    }

    enum Results {
        case frames([CVPixelBuffer], FrameGenPlan, firstLiveBatch: Bool)
        case unavailable(String)
    }

    /// The pictures at `phases` of the way from `previous` to `current` (up to `maxPhases`, rising), in one go:
    /// two at thirds cost one and a half times what one of them does, not twice.
    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, previousRTP: UInt32, currentRTP: UInt32, mode: FrameGeneration, phases: [Float]) -> Results {
        guard !phases.isEmpty, phases.count <= Self.maxPhases else { return .unavailable("not for \(phases.count) pictures at once") }
        let w = CVPixelBufferGetWidth(current), h = CVPixelBufferGetHeight(current)
        guard let plan = FrameGenPlan(width: w, height: h, mode: mode) else { return .unavailable("not for a \(w)x\(h) picture") }
        let key = Key(plan: plan, format: CVPixelBufferGetPixelFormatType(current))

        lock.lock()
        guard !callbackTimedOut else { lock.unlock(); return .unavailable(Self.callbackTimeout) }
        let s = session
        let ready = s?.key == key
        let failed = failedKeys.contains(key)
        if ready || failed {
            // We went back to the resident format, or to one already rejected.
            // A different pending model must not bump the usable model as it finishes.
            if pendingKey != nil {
                pendingKey = nil
                setupEpoch.invalidate()
            }
        } else if pendingKey != key {
            pendingKey = key
            setupEpoch.invalidate()
            let ticket = setupEpoch.current
            setupQueue.async { [weak self] in self?.startSession(key, ticket: ticket) }
        }
        lock.unlock()
        guard ready, let s else { return .unavailable(failed ? "the interpolator refused \(plan.summary)" : "loading the model for \(plan.summary)…") }

        // The interpolator is not given our command buffer: asked that way it raises an exception after
        // some 65,000 calls in a process, whatever is done about it. It does its own GPU work instead, on
        // tiles that are already drawn, and the picture is put together when it is done.
        guard let cutting = commandQueue.makeCommandBuffer() else { return .unavailable("no command buffer") }
        var keep: [CVMetalTexture] = []
        // Kept only once this pass has run: tiles cut in a command buffer that is given up were never drawn.
        let known = cached
        cached = []
        func tiles(of buffer: CVPixelBuffer) -> [CVPixelBuffer]? {
            known.first { $0.buffer === buffer && $0.key == key }?.tiles ?? self.cut(buffer, plan, s, cutting, &keep)
        }
        guard let before = tiles(of: previous), let after = tiles(of: current) else { return .unavailable("no buffers for the tiles") }
        cutting.commit()
        cutting.waitUntilCompleted()
        guard cutting.status == .completed else { return .unavailable("the GPU pass failed: \(cutting.error?.localizedDescription ?? "?")") }

        // Times that move with the stream; the generated frame's lies between them.
        let step = Int64(max(2, Int32(truncatingIfNeeded: currentRTP &- previousRTP)))
        let t1 = Int64(currentRTP) + (1 << 33), t0 = t1 - step
        // By phase, then by tile.
        var made = [[CVPixelBuffer]](repeating: [], count: phases.count)
        let done = FrameCallbackWait()
        // A recovery deadline, not the normal per-frame performance budget.
        let deadline = DispatchTime.now() + .milliseconds(120)
        // All the tiles are asked for at once, each of its own session.
        for i in plan.tiles.indices {
            let outs = phases.compactMap { _ in Self.buffer(from: s.destinationPool) }
            let ds = zip(outs, phases).compactMap { out, phase in
                VTFrameProcessorFrame(buffer: out, presentationTimeStamp: CMTime(value: t0 + CMTimeValue(Double(step) * Double(phase)), timescale: 90_000))
            }
            guard ds.count == phases.count,
                  let a = VTFrameProcessorFrame(buffer: before[i], presentationTimeStamp: CMTime(value: t0, timescale: 90_000)),
                  let b = VTFrameProcessorFrame(buffer: after[i], presentationTimeStamp: CMTime(value: t1, timescale: 90_000)),
                  let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: b, previousFrame: a, interpolationPhase: phases, destinationFrames: ds)
            else {
                if done.wait(until: deadline) == .timedOut {
                    disableAfterCallbackTimeout()
                    return .unavailable(Self.callbackTimeout)
                }
                return .unavailable("no buffers for the tiles")
            }
            let finish = done.submit()
            if let reason = IGLCatchingException({ s.processors[i].process(parameters: params) { _, error in
                // Keep the frame parameters alive for a late callback, without retaining its session.
                withExtendedLifetime(params) { finish(error?.localizedDescription) }
            } }) {
                finish(reason)
            }
            for (k, out) in outs.enumerated() { made[k].append(out) }
        }
        switch done.wait(until: deadline) {
        case .complete: break
        case .timedOut:
            disableAfterCallbackTimeout()
            return .unavailable(Self.callbackTimeout)
        case .failed(let reason):
            // It costs this frame; a new session is tried, but not over and over: each holds a model.
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastRestart > 5 {
                lastRestart = now
                log("FrameGen", "the interpolator failed (\(reason)); starting a new session")
                restart()
            }
            return .unavailable("the interpolator failed: \(reason)")
        }
        guard let cmd = commandQueue.makeCommandBuffer() else { return .unavailable("no command buffer") }
        var outputs: [CVPixelBuffer] = []
        for tiles in made {
            guard let output = Self.buffer(from: s.outputPool), compose(tiles, into: output, plan, cmd, &keep) else { return .unavailable("no buffer for the picture") }
            outputs.append(output)
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        keep.removeAll()
        // The cache holds on to the textures of buffers that have gone back to their pools until it is told to look.
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
        guard cmd.status == .completed else { return .unavailable("the GPU pass failed: \(cmd.error?.localizedDescription ?? "?")") }
        cached = [(previous, key, before), (current, key, after)]
        // What says how to read the picture (matrix, range of colours, where the chroma samples sit).
        for k in [kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                  kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey] {
            if let v = CVBufferCopyAttachment(current, k, nil) { for output in outputs { CVBufferSetAttachment(output, k, v, .shouldPropagate) } }
        }
        return .frames(outputs, plan, firstLiveBatch: s.warmup.recordSuccessfulBatch())
    }

    /// Called only on the generation queue, after the last bounded wait.
    private func disableAfterCallbackTimeout() {
        lock.lock()
        callbackTimedOut = true
        session = nil
        pendingKey = nil
        setupEpoch.invalidate()
        lock.unlock()
        cached = []
        log("FrameGen", Self.callbackTimeout)
    }

    /// A new session for the same picture, after the old one failed: the next `generate` starts it.
    private func restart() { clearSession(clearFailures: false) }

    /// Lets go of the sessions (each holds a model) and the cached tiles.
    func reset() { clearSession(clearFailures: true) }

    private func clearSession(clearFailures: Bool) {
        lock.lock()
        session = nil
        pendingKey = nil
        setupEpoch.invalidate()
        if clearFailures {
            failedKeys.removeAll()
            callbackTimedOut = false
        }
        lock.unlock()
        cached = []
    }

    // MARK: Sessions

    private func startSession(_ key: Key, ticket: UInt64) {
        lock.lock()
        let stillRequested = setupEpoch.accepts(ticket) && pendingKey == key
        lock.unlock()
        guard stillRequested else { return }
        let t0 = Date()
        let s = Session(key: key)
        var ok = false
        var probeTimedOut = false
        if let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: key.plan.tileWidth, frameHeight: key.plan.tileHeight, numberOfInterpolatedFrames: Self.maxPhases) {
            s.sourcePool = Self.pool(cfg.sourcePixelBufferAttributes)
            s.destinationPool = Self.pool(cfg.destinationPixelBufferAttributes)
            s.outputPool = Self.pool([kCVPixelBufferPixelFormatTypeKey as String: key.format, kCVPixelBufferWidthKey as String: key.plan.sourceWidth,
                                      kCVPixelBufferHeightKey as String: key.plan.sourceHeight, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
            do {
                // One session per tile: each is given the same part of the picture every time.
                for _ in key.plan.tiles {
                    let p = VTFrameProcessor()
                    try p.startSession(configuration: cfg)
                    s.processors.append(p)
                }
                // A size the interpolator doesn't take starts a session all the same and only fails when used,
                // and in a command buffer without a word: so each is tried once here, where it can say so.
                if let a = Self.buffer(from: s.sourcePool), let b = Self.buffer(from: s.sourcePool), let d = Self.buffer(from: s.destinationPool),
                   let fa = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: 0, timescale: 90_000)),
                   let fb = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: 3000, timescale: 90_000)),
                   let fd = VTFrameProcessorFrame(buffer: d, presentationTimeStamp: CMTime(value: 1500, timescale: 90_000)),
                   let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: fb, previousFrame: fa, interpolationPhase: [0.5], destinationFrames: [fd]) {
                    let deadline = DispatchTime.now() + .seconds(2)
                    for p in s.processors {
                        let probe = FrameCallbackWait()
                        let finish = probe.submit()
                        if let reason = IGLCatchingException({
                            p.process(parameters: params) { _, error in
                                withExtendedLifetime(params) { finish(error?.localizedDescription) }
                            }
                        }) {
                            finish(reason)
                        }
                        let reason: String
                        switch probe.wait(until: deadline) {
                        case .complete: continue
                        case .failed(let failure): reason = failure
                        case .timedOut:
                            probeTimedOut = true
                            reason = Self.callbackTimeout
                        }
                        throw NSError(domain: "iGreenLight.FrameGeneration", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: reason])
                    }
                    ok = s.outputPool != nil
                }
            } catch {
                log("FrameGen", "session failed for \(key.plan.summary): \(error.localizedDescription)")
            }
        }
        lock.lock()
        guard setupEpoch.accepts(ticket), pendingKey == key else { lock.unlock(); return }
        pendingKey = nil
        if probeTimedOut {
            callbackTimedOut = true
            session = nil
            setupEpoch.invalidate()
        } else if ok {
            session = s
        } else {
            failedKeys.insert(key)
        }
        lock.unlock()
        if ok { log("FrameGen", "ready for \(key.plan.sourceWidth)x\(key.plan.sourceHeight), \(key.plan.summary), in \(String(format: "%.0f", Date().timeIntervalSince(t0) * 1000)) ms") }
    }

    private static func pool(_ attributes: [String: Any]) -> CVPixelBufferPool? {
        var attributes = attributes
        attributes[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attributes as CFDictionary, &pool)
        return pool
    }

    private static func buffer(from pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    // MARK: Tiles

    private func texture(_ buffer: CVPixelBuffer, plane: Int, target: Bool, _ keep: inout [CVMetalTexture]) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        var made: CVMetalTexture?
        let usage: MTLTextureUsage = target ? [.renderTarget, .shaderRead] : .shaderRead
        let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, attributes, plane == 0 ? .r8Unorm : .rg8Unorm,
                                                  CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &made)
        guard let made else { return nil }
        keep.append(made)
        return CVMetalTextureGetTexture(made)
    }

    private func pass(_ cmd: MTLCommandBuffer, to target: MTLTexture, _ body: (MTLRenderCommandEncoder) -> Void) -> Bool {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        body(enc)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        return true
    }

    /// Copies each tile's part of `buffer` into a buffer of the tile's size. The bytes are copied as they are:
    /// the interpolator is handed full-range video as if it were video-range and returns it the same way
    /// (measured: a full-range ramp comes back 0…255, within a code).
    private func cut(_ buffer: CVPixelBuffer, _ plan: FrameGenPlan, _ s: Session, _ cmd: MTLCommandBuffer, _ keep: inout [CVMetalTexture]) -> [CVPixelBuffer]? {
        guard let luma = texture(buffer, plane: 0, target: false, &keep), let chroma = texture(buffer, plane: 1, target: false, &keep) else { return nil }
        let w = Float(plan.sourceWidth), h = Float(plan.sourceHeight)
        var tiles: [CVPixelBuffer] = []
        for tile in plan.tiles {
            guard let out = Self.buffer(from: s.sourcePool) else { return nil }
            var rect = SIMD4<Float>(Float(tile.x) / w, Float(tile.y) / h, Float(tile.width) / w, Float(tile.height) / h)
            for (plane, source, pipeline) in [(0, luma, copyLuma), (1, chroma, copyChroma)] {
                guard let target = texture(out, plane: plane, target: true, &keep),
                      pass(cmd, to: target, { enc in
                          enc.setRenderPipelineState(pipeline)
                          enc.setFragmentTexture(source, index: 0)
                          enc.setFragmentBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                      }) else { return nil }
            }
            tiles.append(out)
        }
        return tiles
    }

    /// Mirrors `FrameGenComposeParams` in Shaders.metal.
    private struct ComposeParams {
        var rect: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var feather: SIMD4<Float>
        var count: SIMD4<Float>
    }

    private func compose(_ tiles: [CVPixelBuffer], into output: CVPixelBuffer, _ plan: FrameGenPlan, _ cmd: MTLCommandBuffer, _ keep: inout [CVMetalTexture]) -> Bool {
        let w = Float(plan.sourceWidth), h = Float(plan.sourceHeight)
        let rects = plan.tiles.map { SIMD4<Float>(Float($0.x) / w, Float($0.y) / h, Float($0.width) / w, Float($0.height) / h) }
        func rect(_ i: Int) -> SIMD4<Float> { rects[min(i, rects.count - 1)] }
        // Across an overlap: the outer quarter of each tile is left out and the two cross-fade over the middle half.
        let o = plan.overlap
        let fx = Float(o.x) / w, fy = Float(o.y) / h
        var params = ComposeParams(rect: (rect(0), rect(1), rect(2), rect(3)),
                                   feather: SIMD4(fx / 4, fy / 4, fx > 0 ? 2 / fx : 1e6, fy > 0 ? 2 / fy : 1e6),
                                   count: SIMD4(Float(rects.count), 0, 0, 0))
        for (plane, pipeline) in [(0, composeLuma), (1, composeChroma)] {
            let sources = tiles.compactMap { texture($0, plane: plane, target: false, &keep) }
            guard sources.count == tiles.count, !sources.isEmpty, let target = texture(output, plane: plane, target: true, &keep),
                  pass(cmd, to: target, { enc in
                      enc.setRenderPipelineState(pipeline)
                      for i in 0..<4 { enc.setFragmentTexture(sources[min(i, sources.count - 1)], index: i) }
                      enc.setFragmentBytes(&params, length: MemoryLayout<ComposeParams>.stride, index: 0)
                  }) else { return false }
        }
        return true
    }
}
#endif
