import Foundation
import CoreVideo

/// Frame generation (experimental): a 30 fps game shown at 60, with a picture made up between every two real
/// ones. The real frames are shown as they are; what the modes differ in is how the made-up one is computed.
/// See `FrameGenerator`.
enum FrameGeneration: String, CaseIterable, Identifiable, Codable {
    case off, fastest, fast, balanced, sharp, turbo
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Latency · No generated frames"
        case .fastest: "Up to 60 fps, fastest (generated at 576p)"
        case .fast: "Up to 60 fps, fast (generated at 720p)"
        case .balanced: "Balanced · 75% size, tiled"
        case .sharp: "Quality · Full size, tiled"
        case .turbo: "Turbo · Adaptive"
        }
    }
}

// BEGIN FRAME CALLBACK WAIT
/// Each submitted operation owns one ticket. A late or duplicate callback cannot unblock
/// another batch or turn a timed-out frame into a deliverable frame.
final class FrameCallbackWait: @unchecked Sendable {
    enum Result: Equatable { case complete, failed(String), timedOut }

    private let group = DispatchGroup()
    private let lock = NSLock()
    private var next = 0
    private var pending = Set<Int>()
    private var failure: String?

    func submit() -> @Sendable (String?) -> Void {
        lock.lock()
        next += 1
        let ticket = next
        pending.insert(ticket)
        group.enter()
        lock.unlock()
        return { [self] reason in
            lock.lock()
            guard pending.remove(ticket) != nil else { lock.unlock(); return }
            if failure == nil { failure = reason }
            lock.unlock()
            group.leave()
        }
    }

    /// The caller submits all work before waiting. A timed-out batch is never reused.
    func wait(until deadline: DispatchTime) -> Result {
        guard group.wait(timeout: deadline) == .success else { return .timedOut }
        lock.lock(); defer { lock.unlock() }
        return failure.map(Result.failed) ?? .complete
    }
}
// END FRAME CALLBACK WAIT

// BEGIN FRAME WORK WATCHDOG
/// Tracks forward progress of the serial generation queue from the decoder side.
/// Once it stalls, do not feed it again in the same renderer (it may still be blocked).
struct FrameWorkWatchdog {
    static let stallSeconds = 0.25
    private(set) var bypass = false
    private var pending = 0
    private var progressAt: Double?

    mutating func queued(at now: Double) {
        guard !bypass else { return }
        if pending == 0 { progressAt = now }
        pending += 1
    }

    mutating func finished(at now: Double) {
        guard pending > 0 else { return }
        pending -= 1
        progressAt = pending > 0 ? now : nil
    }

    func stalled(at now: Double) -> Bool {
        guard !bypass, let progressAt else { return false }
        return now - progressAt >= Self.stallSeconds
    }

    mutating func tripIfStalled(at now: Double) -> Bool {
        guard stalled(at: now) else { return false }
        bypass = true
        discardPending()
        return true
    }

    /// Mode/lifecycle invalidation clears pending work, but cannot repair a blocked queue.
    mutating func discardPending() {
        pending = 0
        progressAt = nil
    }
}
// END FRAME WORK WATCHDOG

// BEGIN FRAME DELIVERY EPOCH
/// A frame admitted before a mode or lifecycle change must not reach the new path.
/// Access is serialized by the owning generator's existing lock.
struct FrameDeliveryEpoch {
    private(set) var current: UInt64 = 0
    mutating func invalidate() { current &+= 1 }
    func accepts(_ value: UInt64) -> Bool { value == current }
}
// END FRAME DELIVERY EPOCH

// BEGIN TURBO POLICY (also exercised without Apple frameworks by scripts/test-turbo-policy.sh)
struct TurboFrameGovernor {
    enum Pressure: Equatable { case normal, elevated, critical }
    enum Route: Equatable {
        case interpolate(FrameGeneration), passthrough(String)
    }

    private var reduced = false
    private var lastPressure = -Double.infinity
    private var slowStreak = 0
    private var goodStreak = 0
    private var nativeStreak = 0
    private var nonNativeStreak = 0
    private var native = false
    private var lastRTP: UInt32?
    private var previousWasRepeat = false

    mutating func recordCadence(rtp: UInt32, repeated: Bool?) {
        defer { lastRTP = rtp; previousWasRepeat = repeated == true }
        guard let lastRTP, let repeated else {
            nativeStreak = 0; nonNativeStreak = 0; native = false
            return
        }
        let ticks = Int32(truncatingIfNeeded: rtp &- lastRTP)
        guard (900...11_250).contains(ticks) else {
            nativeStreak = 0; nonNativeStreak = 0; native = false
            return
        }
        if (1200...1950).contains(ticks), !repeated, !previousWasRepeat {
            nativeStreak = min(24, nativeStreak + 1)
            nonNativeStreak = 0
            if nativeStreak == 24 { native = true }
        } else {
            nonNativeStreak = min(3, nonNativeStreak + 1)
            nativeStreak = 0
            if nonNativeStreak == 3 { native = false }
        }
    }

    mutating func route(at now: Double, pressure: Pressure) -> Route {
        if pressure != .normal { lower(at: now) }
        if pressure == .critical { return .passthrough("thermal protection") }
        if native { return .passthrough("stream already near 60 fps") }
        if reduced && pressure == .normal && now - lastPressure >= 30 && goodStreak >= 60 {
            reduced = false
            slowStreak = 0
            goodStreak = 0
        }
        return .interpolate(reduced ? .fastest : .fast)
    }

    mutating func record(milliseconds: Double, at now: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        if milliseconds > 12 {
            slowStreak = min(4, slowStreak + 1)
            goodStreak = 0
            if slowStreak == 4 { lower(at: now) }
        } else {
            slowStreak = 0
            goodStreak = milliseconds <= 8 ? min(60, goodStreak + 1) : 0
        }
    }

    mutating func recordBacklog(at now: Double) { lower(at: now) }

    private mutating func lower(at now: Double) {
        reduced = true
        lastPressure = now
        goodStreak = 0
    }
}
// END TURBO POLICY

/// How one picture is cut up for the interpolator, which takes at most 1280×720 at a time.
///
/// Fast: the whole picture, scaled down to fit, in one pass. Fastest: the same at no more than 1024×576,
/// which takes the interpolator about half as long. Sharp: a picture that doesn't fit is cut into
/// 2×2 tiles that overlap, each interpolated by itself and cross-faded where they meet; a 1080p picture is
/// cut without scaling, a 1440p one has its tiles scaled to about 95 %. Balanced: the same four tiles at
/// three quarters of their size, whatever the picture's: a 1440p picture is generated at about 1080p, a
/// 1080p one at about 810p, for a little over half of what Sharp costs.
struct FrameGenPlan: Hashable {
    /// A part of the source picture, in its pixels.
    struct Tile: Hashable { var x, y, width, height: Int }

    /// The most the interpolator takes, long side by short side (measured: 1296×736 and 1280×800 are refused,
    /// 1920×1080 is taken but needs 86 ms a frame on an M1 Max against 5.5 ms for 1280×720).
    static let maxLong = 1280, maxShort = 720
    /// Fastest's one pass.
    static let fastestLong = 1024, fastestShort = 576
    /// Balanced's tiles, as a share of the picture's own scale.
    static let balancedScale = 0.75
    /// How far a tile reaches past the middle of the picture, in source pixels: neighbours overlap by twice this.
    /// The interpolator is unsure of itself near the edge of what it is given: with 32, small text in the
    /// overlap came out garbled; with 64 it doesn't.
    static let reach = 64

    let sourceWidth: Int, sourceHeight: Int
    /// The size every tile is interpolated at.
    let tileWidth: Int, tileHeight: Int
    let tiles: [Tile]

    /// Nil for `.off` and for a picture too small or oddly sized to work on.
    init?(width: Int, height: Int, mode: FrameGeneration) {
        guard mode != .off, mode != .turbo, width >= 128, height >= 128, width % 2 == 0, height % 2 == 0 else { return nil }
        sourceWidth = width; sourceHeight = height
        let capW = width >= height ? Self.maxLong : Self.maxShort, capH = width >= height ? Self.maxShort : Self.maxLong
        func down16(_ v: Double) -> Int { max(16, Int(v) / 16 * 16) }
        func up16(_ v: Int) -> Int { (v + 15) / 16 * 16 }
        let small = mode == .fastest
        let oneW = small ? (width >= height ? Self.fastestLong : Self.fastestShort) : capW, oneH = small ? (width >= height ? Self.fastestShort : Self.fastestLong) : capH
        if width <= oneW, height <= oneH {
            // Fits as it is: one pass at the picture's own size, in either mode.
            tileWidth = width; tileHeight = height
            tiles = [Tile(x: 0, y: 0, width: width, height: height)]
        } else if mode == .fast || mode == .fastest {
            let s = min(Double(oneW) / Double(width), Double(oneH) / Double(height))
            tileWidth = down16(Double(width) * s + 0.5); tileHeight = down16(Double(height) * s + 0.5)
            tiles = [Tile(x: 0, y: 0, width: width, height: height)]
        } else {
            // Each tile: half the picture and a little more, in multiples of 16 (other sizes run at half the speed).
            let rw = min(width, up16(width / 2 + Self.reach))
            let rh = min(height, up16(height / 2 + Int((Double(Self.reach) * Double(height) / Double(width)).rounded())))
            let scale = mode == .balanced ? Self.balancedScale : 1
            tileWidth = min(down16(Double(rw) * scale), capW); tileHeight = min(down16(Double(rh) * scale), capH)
            tiles = [0, height - rh].flatMap { y in [0, width - rw].map { x in Tile(x: x, y: y, width: rw, height: rh) } }
        }
    }

    /// Pixels of the source that two neighbouring tiles share, per axis (0 with one tile).
    var overlap: (x: Int, y: Int) {
        guard tiles.count == 4 else { return (0, 0) }
        return (2 * tiles[0].width - sourceWidth, 2 * tiles[0].height - sourceHeight)
    }

    /// Whether the tiles are interpolated at the source's own scale.
    var unscaled: Bool { tiles.allSatisfy { $0.width == tileWidth && $0.height == tileHeight } }

    var summary: String {
        tiles.count == 1 ? (unscaled ? "\(tileWidth)x\(tileHeight)" : "at \(tileWidth)x\(tileHeight)")
            : "\(tiles.count) tiles of \(tileWidth)x\(tileHeight)" + (unscaled ? "" : String(format: " (%.0f %%)", 100 * Double(tileWidth) / Double(tiles[0].width)))
    }
}

/// The steps between two pictures of a stream, in 90 kHz RTP ticks, as frame generation tells them apart.
enum FrameCadence {
    /// One frame of the stream.
    static let slot: Int32 = 1500
    /// From here on a step is long: there is room for a generated frame in it.
    static let long: Int32 = 2550
    /// Steps a moving picture takes: from a 60 fps frame to an eighth of a second. Beyond that the picture
    /// stood still or the stream stalled, and there is nothing in between to make up.
    static let moving: ClosedRange<Int32> = 1200...11_250
}

/// When to show a frame, going by its RTP timestamp and not by when it happened to arrive.
///
/// Frames reach the app unevenly (the network holds one back, the next is on its heels), and shown as they
/// arrive the 60 fps rhythm would be as uneven. The clock keeps track of how early a frame can arrive
/// (`arrived` answers when this one would have, at best) and of how late they have lately been (`margin`);
/// a frame shown at the first plus the second is on time whenever it is no later than its recent
/// neighbours. The margin rises at once and falls slowly (by half in two seconds), so the timeline moves by a
/// small fraction of a millisecond a frame instead of jumping.
struct FrameClock {
    /// The most the clock waits for late frames; a frame later than this is shown late.
    static let maxMargin = 0.033

    private var baseRTP: UInt32?
    private var base = 0.0
    /// Seconds a frame is held so that late ones are still on time.
    private(set) var margin = 0.0

    /// A new picture arrived at `time`. The answer is when it would have arrived with no delay on the way.
    mutating func arrived(rtp: UInt32, at time: Double) -> Double {
        guard let start = baseRTP else { baseRTP = rtp; base = time; return time }
        var seconds = Double(Int32(truncatingIfNeeded: rtp &- start)) / 90_000
        if abs(seconds) > 600 {
            // Keep the distance small, the timestamp being 32 bits.
            base += seconds; baseRTP = rtp; seconds = 0
        }
        let offset = time - seconds
        if offset < base {
            base = offset
            margin *= 0.995
        } else {
            let late = offset - base
            // The two clocks drift apart slowly, some hundred parts in a million at most: follow at that
            // pace. Faster, and a stream whose frames arrive unevenly moves the timeline by milliseconds
            // back and forth, which on the display is a frame one refresh late every so often.
            base += 2e-6 + late * 0.0005
            margin = max(min(late, Self.maxMargin), margin * 0.995)
        }
        return base + seconds
    }
}

/// How much the brightness of a frame differs from the stream frame before it, in the two ways that tell a
/// new picture from the same one sent again (docs/REAL_FPS_RESEARCH.md).
///
/// An encoder that is given the same picture twice rarely sends nothing the second time: it spends the frame
/// on touching the picture up. That moves many pixels, but each by little, and nowhere do many strong
/// changes sit together. A new picture is the opposite in at least one of the two: either a good share of
/// the pixels moved by a lot (the camera moved), or a few did, side by side (a cursor, a digit of a timer).
struct LumaChange: Equatable {
    /// Share of the pixels that moved by 8 codes (of 255) or more.
    var moved: Double
    /// Runs of 16 pixels in which 4 or more changed by 48 codes or more.
    var clusters: Int
    /// The mean change, in codes.
    var mean: Double

    /// Measured on encoded sequences: 999 of 1000 repeats stay below 0.42 % moved and 99 of 100 moving pictures
    /// are above 1.3 %; a touched-up repeat has had at most 5 clusters and one in a thousand more than 1, a
    /// 12-pixel cursor makes 4 or more.
    static let movedShare = 0.005, clusterCount = 4

    /// The picture of the frame before, sent again.
    var isRepeat: Bool { moved <= Self.movedShare && clusters < Self.clusterCount }
    /// A different picture altogether, which there is nothing to interpolate towards.
    var isCut: Bool { mean > 60 }

    /// Compares the luma planes of two 8-bit biplanar buffers of the same size, every pixel; nil for anything else.
    static func between(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> LumaChange? {
        func eightBit(_ p: CVPixelBuffer) -> Bool {
            let f = CVPixelBufferGetPixelFormatType(p)
            return f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let w = CVPixelBufferGetWidthOfPlane(a, 0), h = CVPixelBufferGetHeightOfPlane(a, 0)
        guard eightBit(a), eightBit(b), w >= 16, h > 0, w == CVPixelBufferGetWidthOfPlane(b, 0), h == CVPixelBufferGetHeightOfPlane(b, 0),
              CVPixelBufferGetBytesPerRowOfPlane(a, 0) == CVPixelBufferGetBytesPerRowOfPlane(b, 0) else { return nil }
        if a === b { return LumaChange(moved: 0, clusters: 0, mean: 0) }
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0), let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return nil }
        var moved = 0, clusters = 0, sum = 0, compared = 0
        IGLLumaChange(pa.assumingMemoryBound(to: UInt8.self), pb.assumingMemoryBound(to: UInt8.self), w, h, CVPixelBufferGetBytesPerRowOfPlane(a, 0), 1,
                      &moved, &clusters, &sum, &compared)
        guard compared > 0 else { return nil }
        return LumaChange(moved: Double(moved) / Double(compared), clusters: clusters, mean: Double(sum) / Double(compared))
    }
}

/// Keeps the stream frame before, to compare each frame with: with that one, not with the last new picture,
/// because touching up adds up over a picture that is held. Used from one thread at a time.
struct RepeatWatch {
    private var last: CVPixelBuffer?
    /// The frame's change from the one before it; nil for the first frame and one that can't be compared
    /// (not 8-bit, not in memory, another size), which are then taken for new pictures.
    mutating func change(to buffer: CVPixelBuffer?) -> LumaChange? {
        defer { last = buffer }
        guard let buffer, let last else { return nil }
        return LumaChange.between(buffer, last)
    }
}

/// How many of the game's new pictures a second reach the display, and how many frames a second do once the
/// generated ones are added, over the last two seconds. Nothing is counted before the display says it showed
/// it. Fed from the decoder's thread (what arrived) and from the display's callbacks (what was shown).
final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var isOn = false
    /// Which picture each frame that arrived lately carries, and the pictures the display hasn't shown yet.
    private var picture: [UInt32: Int] = [:]
    private var order: [UInt32] = []
    private var unshown = Set<Int>()
    private var pictures = 0
    private var real: [Double] = [], generated: [Double] = []
    private static let window = 2.0
    /// For tests: every frame the display showed, with its timestamp, whether it was generated, and when.
    var onShown: ((UInt32, Bool, Double) -> Void)?

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isOn }
        set {
            lock.lock(); defer { lock.unlock() }
            guard newValue != isOn else { return }
            isOn = newValue; real = []; generated = []
            picture = [:]; order = []; unshown = []
        }
    }

    /// A frame came out of the decoder: the picture before it again, or a new one.
    func arrived(rtp: UInt32, isRepeat: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard isOn else { return }
        // A repeat carries the picture before it: shown in its place, it is that picture reaching the display.
        if !isRepeat || pictures == 0 { pictures += 1; unshown.insert(pictures) }
        picture[rtp] = pictures
        order.append(rtp)
        if order.count > 64 {
            let old = order.removeFirst()
            if let p = picture.removeValue(forKey: old), p != pictures, !picture.values.contains(p) { unshown.remove(p) }
        }
    }

    /// The display showed a frame, at `time`: one of the stream's (by its timestamp) or a generated one.
    func shown(rtp: UInt32, generated isGenerated: Bool, at time: Double) {
        onShown?(rtp, isGenerated, time)
        lock.lock(); defer { lock.unlock() }
        guard isOn else { return }
        if isGenerated { generated.append(time) }
        else if let p = picture[rtp], unshown.remove(p) != nil { real.append(time) }
    }

    /// Frames a second on the display: the game's own new pictures, and those with the generated ones.
    func reading(at time: Double) -> (real: Int, shown: Int) {
        lock.lock(); defer { lock.unlock() }
        real.removeAll { $0 < time - Self.window }
        generated.removeAll { $0 < time - Self.window }
        let r = Double(real.count) / Self.window, g = Double(generated.count) / Self.window
        return (Int(r.rounded()), Int((r + g).rounded()))
    }
}
