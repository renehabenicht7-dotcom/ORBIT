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
