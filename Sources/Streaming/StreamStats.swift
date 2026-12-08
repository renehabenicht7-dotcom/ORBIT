import Foundation
import WebRTC

struct StreamStats {
    var fps: Double = 0
    var resolution = "-"
    var bitrateMbps: Double = 0
    var rttMs: Double?
    var packetsLost: Int = 0
    var jitterMs: Double = 0
    var decodeMs: Double?
    var codec = "-"
    var path = "-"           // e.g. "host 192.168.1.20:9002 (udp)"
    var upscale = "-"
    var serverSize: String?
    /// Decoded size in pixels, 0 until known.
    var width = 0, height = 0
    /// Average quantiser of the frames decoded in this sample; nil when the decoder reports none.
    var avgQp: Double?
    /// "sharpening at 64% (QP 38)" while adaptive sharpening holds it below the setting.
    var sharpenNote: String?
    /// What "Protect frame rate" is holding back, when it is.
    var frameRateNote: String?
    /// Freezes libwebrtc counted since the stream began (a frame that came much later than the ones before it),
    /// and the time spent in them.
    var freezeCount = 0
    var freezeSeconds: Double = 0
    /// Of those, what this sample added.
    var newFreezes = 0
    var newFreezeSeconds: Double = 0
    /// Seconds since a sample last saw a new freeze.
    var sinceFreeze: Double?

    var connectionSample: ConnectionSample?
    var orbitRoute: OrbitLinkRoute = .unknown
    var orbitJitterMs: Double?

    var freezeIsRecent: Bool { sinceFreeze.map { $0 < 10 } ?? false }
    var freezeLine: String {
        var l = String(format: "Standbilder: %d (%.2f s)", freezeCount, freezeSeconds)
        if newFreezes > 0 { l += String(format: "  +%d neu (%.2f s)", newFreezes, newFreezeSeconds) }
        else if let t = sinceFreeze { l += String(format: "  zuletzt vor %.0f s", t) }
        return l
    }
}

/// Turns RTCStatisticsReport snapshots into overlay numbers (Greenlight stats.ts).
final class StatsSampler {
    private var lastBytes: Double = 0
    private var lastTime: Double = 0
    private var lastDecodeTime: Double = 0
    private var lastFramesDecoded: Double = 0
    private var lastQpSum: Double?
    private var sampleCount = 0
    private var lastFreeze = FreezeCounters()
    private var lastFreezeTime: Double?

    private var activeID: String?
    private var lastQuality: (drops: Double?, lost: Double?, received: Double?)?
    private var lastInbound: [String: (frames: Double, bytes: Double)] = [:]

    private func number(_ value: NSObject?) -> Double? {
        guard let n = (value as? NSNumber)?.doubleValue, n.isFinite else { return nil }
        return n
    }

    private func videoStreams(in report: RTCStatisticsReport) -> [(key: String, value: RTCStatistics)] {
        report.statistics.filter { _, stats in
            stats.type == "inbound-rtp" && (stats.values["kind"] as? String) == "video"
        }.map { (key: $0.key, value: $0.value) }
    }

    /// Keep a stable decoder ID through ordinary stalls; prefer actual frame progress over background streams.
    private func pick(_ video: [(key: String, value: RTCStatistics)]) -> (key: String, value: RTCStatistics)? {
        func score(_ key: String, _ v: [String: NSObject]) -> (Int, Double, Int, Double, Double) {
            let frames = number(v["framesDecoded"]) ?? 0, bytes = number(v["bytesReceived"]) ?? 0
            let last = lastInbound[key]
            let delta = max(0, frames - (last?.frames ?? frames))
            let fps = number(v["framesPerSecond"]) ?? 0
            return (delta > 0 ? 2 : fps > 0 ? 1 : 0, delta, key == activeID ? 1 : 0, frames, bytes)
        }
        return video.max {
            let a = score($0.key, $0.value.values), b = score($1.key, $1.value.values)
            return a == b ? $0.key > $1.key : a < b
        }
    }

    func inboundVideo(in report: RTCStatisticsReport) -> RTCStatistics? {
        let video = videoStreams(in: report)
        return video.first { $0.key == activeID }?.value ?? pick(video)?.value
    }

    func sample(_ report: RTCStatisticsReport) -> StreamStats {
        var s = StreamStats()
        let all = report.statistics
        let video = videoStreams(in: report)
        let selected = pick(video)
        lastInbound = Dictionary(uniqueKeysWithValues: video.map { item in
            (item.key, (number(item.value.values["framesDecoded"]) ?? 0, number(item.value.values["bytesReceived"]) ?? 0))
        })
        func num(_ v: NSObject?) -> Double? { number(v) }
        if let (id, st) = selected {
            let v = st.values
            sampleCount += 1
            if sampleCount % 5 == 1 {
                let keys = ["framesReceived", "framesDecoded", "keyFramesDecoded", "framesDropped", "frameWidth", "frameHeight", "decoderImplementation", "powerEfficientDecoder", "pliCount", "firCount", "nackCount", "framesPerSecond", "trackIdentifier"]
                log("Stats", "inbound video: " + keys.map { "\($0)=\(v[$0].map { "\($0)" } ?? "-")" }.joined(separator: " "))
            }
            s.fps = num(v["framesPerSecond"]) ?? 0
            if let w = num(v["frameWidth"]), let h = num(v["frameHeight"]) { s.resolution = "\(Int(w))x\(Int(h))"; s.width = Int(w); s.height = Int(h) }
            s.packetsLost = Int(num(v["packetsLost"]) ?? 0)
            s.jitterMs = (num(v["jitter"]) ?? 0) * 1000
            s.orbitJitterMs = num(v["jitter"]).map { $0 * 1000 }
            let bytes = num(v["bytesReceived"]) ?? 0
            let t = st.timestamp_us / 1_000_000
            let dt = num(v["totalDecodeTime"]) ?? 0, fd = num(v["framesDecoded"]) ?? 0
            let now = FreezeCounters(freezes: num(v["freezeCount"]) ?? 0, seconds: num(v["totalFreezesDuration"]) ?? 0, pauses: num(v["pauseCount"]) ?? 0,
                                     nack: num(v["nackCount"]) ?? 0, pli: num(v["pliCount"]) ?? 0, dropped: num(v["framesDropped"]) ?? 0,
                                     lost: num(v["packetsLost"]) ?? 0)
            let comparable = activeID == id && lastTime > 0 && t > lastTime && bytes >= lastBytes &&
                             dt >= lastDecodeTime && fd >= lastFramesDecoded &&
                             now.freezes >= lastFreeze.freezes && now.seconds >= lastFreeze.seconds
            let quality = (drops: num(v["framesDropped"]), lost: num(v["packetsLost"]),
                           received: num(v["packetsReceived"]))
            if comparable, (0.25...3).contains(t - lastTime), let prior = lastQuality,
               v["framesDecoded"] != nil {
                func delta(_ current: Double?, _ previous: Double?) -> Double? {
                    guard let current, let previous, current >= previous else { return nil }
                    return current - previous
                }
                s.connectionSample = ConnectionSample(seconds: t - lastTime, decoded: fd - lastFramesDecoded,
                    dropped: delta(quality.drops, prior.drops), lost: delta(quality.lost, prior.lost),
                    received: delta(quality.received, prior.received),
                    freezes: Int(now.freezes - lastFreeze.freezes))
            }
            lastQuality = quality
            if comparable {
                s.bitrateMbps = (bytes - lastBytes) * 8 / (t - lastTime) / 1_000_000
                if fd > lastFramesDecoded {
                    s.decodeMs = (dt - lastDecodeTime) / (fd - lastFramesDecoded) * 1000
                    if let qp = num(v["qpSum"]), let last = lastQpSum, qp >= last {
                        s.avgQp = (qp - last) / (fd - lastFramesDecoded)
                    }
                }
            } else {
                lastFreezeTime = nil
            }
            activeID = id
            lastBytes = bytes; lastTime = t; lastDecodeTime = dt; lastFramesDecoded = fd; lastQpSum = num(v["qpSum"])
            s.freezeCount = Int(now.freezes); s.freezeSeconds = now.seconds
            if comparable, let line = now.report(since: lastFreeze, resolution: s.resolution, fps: s.fps) {
                s.newFreezes = Int(now.freezes - lastFreeze.freezes); s.newFreezeSeconds = now.seconds - lastFreeze.seconds
                lastFreezeTime = t
                // Nobody sees a freeze counter move: the log has to say when each one happened and what came with it.
                log("Stream", line)
                DiagnosticsRecorder.current?.event("freeze", ["count": s.freezeCount, "seconds": s.newFreezeSeconds, "totalSeconds": now.seconds,
                                                              "nack": now.nack - lastFreeze.nack, "pli": now.pli - lastFreeze.pli, "resolution": s.resolution])
            }
            lastFreeze = now
            s.sinceFreeze = lastFreezeTime.map { t - $0 }
            if let cid = v["codecId"] as? String, let c = all[cid] { s.codec = (c.values["mimeType"] as? String ?? "-").replacingOccurrences(of: "video/", with: "") }
        } else {
            lastQuality = nil
        }
        let transports = all.values.filter { $0.type == "transport" }
        let transport = (selected?.value.values["transportId"] as? String).flatMap { all[$0] }
            ?? (transports.count == 1 ? transports.first : nil)
        let pairID = transport?.values["selectedCandidatePairId"] as? String
        let nominated = all.values.filter {
            $0.type == "candidate-pair" && ($0.values["state"] as? String) == "succeeded" &&
                ($0.values["nominated"] as? NSNumber)?.boolValue == true
        }
        if let pair = pairID.flatMap({ all[$0] }) ?? (pairID == nil && nominated.count == 1 ? nominated.first : nil),
           pair.type == "candidate-pair" {
            let v = pair.values
            if let rtt = num(v["currentRoundTripTime"]) { s.rttMs = rtt * 1000 }
            if (v["state"] as? String) == "succeeded" {
                let local = (v["localCandidateId"] as? String).flatMap { all[$0]?.values }
                let remote = (v["remoteCandidateId"] as? String).flatMap { all[$0]?.values }
                s.orbitRoute = OrbitLinkRoute.classify(local: local?["candidateType"] as? String,
                    remote: remote?["candidateType"] as? String,
                    localAddress: (local?["address"] ?? local?["ip"]) as? String,
                    remoteAddress: (remote?["address"] ?? remote?["ip"]) as? String)
            }
            if let rid = v["remoteCandidateId"] as? String, let r = all[rid]?.values {
                let type = r["candidateType"] as? String ?? "?"
                let addr = r["address"] as? String ?? r["ip"] as? String ?? "?"
                let port = (r["port"] as? NSNumber)?.intValue ?? 0
                s.path = "\(type) \(addr):\(port) (\(r["protocol"] as? String ?? "udp"))"
            }
        }
        return s
    }
}

/// The inbound-rtp counters that describe a freeze, as of one stats sample.
struct FreezeCounters: Equatable {
    var freezes = 0.0, seconds = 0.0, pauses = 0.0, nack = 0.0, pli = 0.0, dropped = 0.0, lost = 0.0

    /// The log line for the freezes counted since `last`, nil when there were none. NACK and PLI say whether
    /// packets went missing (retransmission, then a keyframe request); none of either points at the sender or
    /// the decoder.
    func report(since last: FreezeCounters, resolution: String, fps: Double) -> String? {
        guard freezes > last.freezes else { return nil }
        return String(format: "freeze #%d: %.2f s (%d new, %.2f s frozen in total); since the last sample NACK +%d, PLI +%d, frames dropped +%d, packets lost +%d, pauses %d; decoding %@ at %.0f fps",
                      Int(freezes), seconds - last.seconds, Int(freezes - last.freezes), seconds,
                      Int(nack - last.nack), Int(pli - last.pli), Int(dropped - last.dropped), Int(lost - last.lost), Int(pauses), resolution, fps)
    }
}

// BEGIN ORBIT XBOX LINK POLICY
// No raw addresses, account identifiers or credentials are stored in the measurements.
enum OrbitLinkProfile: String, CaseIterable, Hashable {
    case standard, latency, retransmission, feedback, cap12
    static let key = "orbit.xbox.link.profile.v1"
    var label: String {
        switch self {
        case .standard: return "Standard"
        case .latency: return "Kurzer Puffer (Test)"
        case .retransmission: return "Paketrettung (Test)"
        case .feedback: return "Frame-Feedback (Test)"
        case .cap12: return "12 Mbit/s Limit (Test)"
        }
    }
    var lowLatency: Bool { self == .latency }
    var rtx: Bool { self == .retransmission }
    var timingFeedback: Bool { self == .feedback }
    var maxKbps: Int { self == .cap12 ? 12_000 : 0 }
}

enum OrbitLinkRoute: String, Hashable {
    case unknown, relay, localHosts, direct
    var label: String {
        switch self {
        case .unknown: return "Route nicht belegt"
        case .relay: return "Relay (TURN)"
        case .localHosts: return "Host ↔ Host · private IPs"
        case .direct: return "Direkte ICE-Route (LAN nicht belegt)"
        }
    }
    static func privateIPv4(_ address: String?) -> Bool {
        guard let address else { return false }
        let fields = address.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4, fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return false }
        let a = fields.compactMap { UInt8($0) }
        guard a.count == 4 else { return false }
        return a[0] == 10 || (a[0] == 172 && (16...31).contains(a[1])) || (a[0] == 192 && a[1] == 168)
    }
    static func classify(local: String?, remote: String?, localAddress: String?, remoteAddress: String?) -> Self {
        if local == "relay" || remote == "relay" { return .relay }
        let directTypes = ["host", "srflx", "prflx"]
        guard let local, let remote, directTypes.contains(local), directTypes.contains(remote) else { return .unknown }
        if local == "host", remote == "host", privateIPv4(localAddress), privateIPv4(remoteAddress) { return .localHosts }
        return .direct
    }
}

struct OrbitLinkSample {
    let at: Double, seconds: Double, decoded: Double
    let lost: Double, received: Double, freezes: Int
    let rtt: Double, jitter: Double
    let route: OrbitLinkRoute
    var fullHD = false
}

// Read-only advice, never reconfigures a live session. Discontinuous windows are discarded.
struct OrbitLinkMonitor {
    private var samples: [OrbitLinkSample] = []
    mutating func reset() { samples.removeAll(keepingCapacity: true) }
    mutating func observe(_ sample: OrbitLinkSample?) {
        guard let s = sample, s.route != .unknown,
              s.at.isFinite, (0.25...3).contains(s.seconds),
              [s.decoded, s.lost, s.received, s.rtt, s.jitter].allSatisfy({ $0.isFinite && $0 >= 0 }), s.freezes >= 0 else { reset(); return }
        if let last = samples.last, s.at <= last.at || s.at - last.at > 3.5 || s.route != last.route { reset() }
        samples.append(s)
        samples.removeAll { s.at - $0.at > 30 }
        if samples.count > 120 { samples.removeFirst(samples.count - 120) }
    }
    func report(now: Double, active: OrbitLinkProfile) -> String {
        guard let last = samples.last, now.isFinite, now >= last.at, now - last.at <= 3.5 else { return "Xbox Link: warte auf aktuelle Messwerte." }
        let duration = samples.reduce(0.0) { $0 + $1.seconds }
        guard duration >= 12, samples.count >= 6 else { return "Xbox Link: \(last.route.label) · Kalibrierung \(Int(duration))/12 s" }
        let lost = samples.reduce(0.0) { $0 + $1.lost }
        let received = samples.reduce(0.0) { $0 + $1.received }
        guard received + lost >= 200 else { return "Xbox Link: zu wenig Paketdaten." }
        let loss = lost / (received + lost)
        let rtts = samples.map(\.rtt).sorted(), jitters = samples.map(\.jitter).sorted()
        let rtt = rtts[max(0, Int(ceil(Double(rtts.count) * 0.95)) - 1)]
        let jitter = jitters[max(0, Int(ceil(Double(jitters.count) * 0.95)) - 1)]
        let fps = samples.reduce(0.0) { $0 + $1.decoded } / duration
        let freezes = samples.reduce(0) { $0 + $1.freezes }
        let advice: String
        if last.route == .relay { advice = "Relay aktiv. Xbox per LAN-Kabel und iPhone im selben Heimnetz prüfen; ICE nicht erzwingen." }
        else if fps < 20 { advice = "Wenig decodierte Bilder. Quelle/Decoder prüfen; kein FPS-Versprechen." }
        else if loss >= 0.02 && freezes > 0 { advice = active == .retransmission ? "Paketrettung aktiv; mit Standard vergleichen." : "Paketverlust und Aussetzer: Paketrettung einzeln testen." }
        else if jitter > 8 || rtt > 40 || freezes > 0 || loss > 0.005 { advice = "Schwankungen: Standard als Referenz behalten, WLAN prüfen." }
        else if last.route == .localHosts && rtt <= 15 && jitter <= 3 { advice = active == .latency ? "Kurzer Puffer aktiv. Bildaussetzer gegen Standard vergleichen." : "Private Host-Route stabil: kurzen Puffer einzeln testen." }
        else { advice = "Kein klarer Transportengpass. Bildausgabe separat prüfen." }
        return String(format: "%@ · %.0f s\nRTT p95 %.1f ms · Jitter p95 %.1f ms\nVerlust %.2f %% · Decoder %.1f FPS · %d Freezes\n%@", last.route.label, duration, rtt, jitter, loss * 100, fps, freezes, advice)
    }
}
// END ORBIT XBOX LINK POLICY

// BEGIN ORBIT LAN CALIBRATION
// SmartGlass discovery framing (OpenXbox simple-message documentation). No authenticated commands.
enum OrbitDiscovery {
    static let request = Data([0xdd,0x00,0x00,0x0a,0x00,0x00,0,0,0,0,0,6,0,0,0,2])
    struct Reply: Equatable { let name: String; let flags: UInt32 }
    static func parse(_ packet: Data) -> Reply? {
        let b = Array(packet)
        guard b.count >= 6, b.count <= 8192, b[0] == 0xdd, b[1] == 1,
              Int(b[2])*256 + Int(b[3]) == b.count-6, b[4] == 0, b[5] == 0 else { return nil }
        var i = 6
        func u16() -> Int? { guard i+2 <= b.count else { return nil }; defer { i += 2 }; return Int(b[i])*256+Int(b[i+1]) }
        func u32() -> UInt32? { guard i+4 <= b.count else { return nil }; defer { i += 4 }; return b[i..<i+4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } }
        func sgString(max: Int) -> String? {
            guard let n = u16(), n > 0, n <= max, i+n < b.count, b[i+n] == 0,
                  let s = String(bytes: b[i..<i+n], encoding: .utf8),
                  !s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            i += n+1; return s
        }
        guard let flags = u32(), u16() != nil, let name = sgString(max: 128),
              let uuid = sgString(max: 64), UUID(uuidString: uuid) != nil,
              u32() != nil, let certificateSize = u16(), certificateSize > 0,
              i+certificateSize == b.count, b[i] == 0x30 else { return nil }
        // Shape check only: response is NOT authenticated, do not persist UUID or certificate.
        return Reply(name: name, flags: flags)
    }
}

struct OrbitCalibrationRecord: Codable, Equatable {
    let profile: String, route: String
    let seconds: Double, rtt95: Double, jitter95: Double, loss: Double, fps: Double
    let freezes: Int
    var valid: Bool {
        OrbitLinkProfile(rawValue: profile) != nil && OrbitLinkRoute(rawValue: route) != nil && route != OrbitLinkRoute.unknown.rawValue &&
        (20...34).contains(seconds) && [rtt95,jitter95,loss,fps].allSatisfy { $0.isFinite && $0 >= 0 } && loss <= 1 && freezes >= 0
    }
}

extension OrbitLinkMonitor {
    func calibration(now: Double, active: OrbitLinkProfile) -> OrbitCalibrationRecord? {
        guard let last = samples.last, now.isFinite, now >= last.at, now-last.at <= 3.5 else { return nil }
        // Never bridge non-1080p samples, route changes, or a gap (observe resets on discontinuity).
        let data = Array(samples.reversed().prefix(while: { $0.fullHD }).reversed())
        let duration = data.reduce(0.0) { $0+$1.seconds }
        let lost = data.reduce(0.0) { $0+$1.lost }, received = data.reduce(0.0) { $0+$1.received }
        guard data.count >= 10, duration >= 20, lost+received >= 2000 else { return nil }
        func p95(_ x: [Double]) -> Double { let s=x.sorted(); return s[max(0,Int(ceil(Double(s.count)*0.95))-1)] }
        let record = OrbitCalibrationRecord(profile: active.rawValue, route: last.route.rawValue, seconds: duration,
            rtt95: p95(data.map(\.rtt)), jitter95: p95(data.map(\.jitter)), loss: lost/(received+lost),
            fps: data.reduce(0.0) { $0+$1.decoded }/duration, freezes: data.reduce(0) { $0+$1.freezes })
        return record.valid ? record : nil
    }
}

enum OrbitCalibrationStore {
    static let key = "orbit.xbox.link.calibration.v1"
    static func decode(_ data: Data?) -> [OrbitCalibrationRecord] {
        guard let data, data.count <= 128_000, let records = try? JSONDecoder().decode([OrbitCalibrationRecord].self, from: data) else { return [] }
        return Array(records.filter(\.valid).suffix(60))
    }
    static func load() -> [OrbitCalibrationRecord] { decode(UserDefaults.standard.data(forKey: key)) }
    static func save(_ record: OrbitCalibrationRecord) -> Bool {
        guard record.valid, let encoded = try? JSONEncoder().encode(Array((load()+[record]).suffix(60))) else { return false }
        UserDefaults.standard.set(encoded, forKey: key); return true
    }
    static func summary(_ records: [OrbitCalibrationRecord], route: OrbitLinkRoute) -> String {
        func median(_ xs: [Double]) -> Double { let s=xs.sorted(); return (s[(s.count-1)/2]+s[s.count/2])/2 }
        let local = records.filter { $0.valid && $0.route == route.rawValue }
        guard !local.isEmpty else { return "Noch keine gespeicherten Full-HD-Vergleiche für diese Route." }
        return OrbitLinkProfile.allCases.compactMap { p -> String? in
            let a = local.filter { $0.profile == p.rawValue }; guard !a.isEmpty else { return nil }
            return String(format: "%@ · %d Sitzung(en)\nRTT p95 %.1f ms · Jitter p95 %.1f ms\nVerlust %.2f %% · Decoder %.1f FPS · Freezes/min %.1f", p.label, a.count, median(a.map(\.rtt95)), median(a.map(\.jitter95)), median(a.map(\.loss))*100, median(a.map(\.fps)), median(a.map { Double($0.freezes)*60/$0.seconds }))
        }.joined(separator: "\n\n")
    }
}
// END ORBIT LAN CALIBRATION
