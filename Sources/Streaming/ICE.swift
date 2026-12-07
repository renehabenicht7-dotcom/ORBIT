import Foundation

/// Teredo decoding and candidate helpers (Greenlight ice.ts / teredo.ts).
enum ICEHelper {
    /// For a Teredo address 2001:0:SSSS:SSSS:FLAG:PORT:CLIENT:CLIENT returns the obfuscated client IPv4 + port.
    static func teredo(_ address: String) -> (ip: String, port: Int)? {
        let parts = expandIPv6(address)
        guard parts.count == 8, parts[0] == "2001", Int(parts[1], radix: 16) == 0 else { return nil }
        guard let p = UInt16(parts[5], radix: 16), let hi = UInt16(parts[6], radix: 16), let lo = UInt16(parts[7], radix: 16) else { return nil }
        let ip = [~UInt8(hi >> 8), ~UInt8(hi & 0xff), ~UInt8(lo >> 8), ~UInt8(lo & 0xff)].map(String.init).joined(separator: ".")
        return (ip, Int(~p))
    }

    static func expandIPv6(_ s: String) -> [String] {
        let halves = s.components(separatedBy: "::")
        let head = halves[0].isEmpty ? [] : halves[0].split(separator: ":").map(String.init)
        let tail = halves.count > 1 && !halves[1].isEmpty ? halves[1].split(separator: ":").map(String.init) : []
        let fill = halves.count > 1 ? Array(repeating: "0", count: max(0, 8 - head.count - tail.count)) : []
        return (head + fill + tail).map { $0.lowercased() }
    }

    static func hostCandidate(foundation: Int, ip: String, port: Int) -> String {
        "candidate:\(foundation) 1 UDP 1 \(ip) \(port) typ host "
    }

    /// The gssv service sends candidates as "a=candidate:..."; libwebrtc wants "candidate:...".
    static func stripPrefix(_ c: String) -> String { c.hasPrefix("a=") ? String(c.dropFirst(2)) : c }

    /// One entry of the gssv `/ice` answer as libwebrtc wants it; nil for end-of-candidates and malformed entries.
    static func remoteCandidate(_ c: [String: Any]) -> (sdp: String, mid: String, index: Int32)? {
        guard let raw = c["candidate"] as? String, !raw.contains("end-of-candidates") else { return nil }
        let mid = (c["sdpMid"] as? String) ?? (c["sdpMid"] as? Int).map(String.init) ?? "0"
        let rawIndex = (c["sdpMLineIndex"] as? Int) ?? Int((c["sdpMLineIndex"] as? String) ?? "0") ?? 0
        guard rawIndex >= 0, let index = Int32(exactly: rawIndex) else { return nil }
        return (stripPrefix(raw), mid, index)
    }

    /// Keep all service candidates. Add each equivalent, synthesized UDP IPv4 host endpoint at most once.
    static func plannedRemoteCandidates(_ remote: [[String: Any]], extra: [(String, Int)]) -> [(sdp: String, mid: String, index: Int32)] {
        let native = remote.compactMap(remoteCandidate)
        struct Endpoint: Hashable {
            let mid: String
            let index: Int32
            let ip: String
            let port: Int
        }
        func canonicalIPv4(_ ip: String) -> String? {
            guard isIPv4(ip) else { return nil }
            return ip.split(separator: ".").compactMap { UInt8($0).map(String.init) }.joined(separator: ".")
        }
        var seen = Set<Endpoint>()
        for candidate in native {
            let parts = candidate.sdp.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 8, parts[1] == "1", parts[2].lowercased() == "udp",
                  parts[6].lowercased() == "typ", parts[7].lowercased() == "host",
                  let ip = canonicalIPv4(String(parts[4])), let port = Int(parts[5]), (1...65535).contains(port) else { continue }
            seen.insert(Endpoint(mid: candidate.mid, index: candidate.index, ip: ip, port: port))
        }
        var result: [(sdp: String, mid: String, index: Int32)] = []
        var foundation = 10
        func add(_ ip: String, _ port: Int, _ mid: String, _ index: Int32) {
            guard let ip = canonicalIPv4(ip), (1...65535).contains(port),
                  seen.insert(Endpoint(mid: mid, index: index, ip: ip, port: port)).inserted else { return }
            result.append((hostCandidate(foundation: foundation, ip: ip, port: port), mid, index))
            foundation += 1
        }
        for candidate in native {
            let parts = candidate.sdp.split(whereSeparator: { $0.isWhitespace })
            if parts.count > 4, let decoded = teredo(String(parts[4])) {
                add(decoded.ip, 9002, candidate.mid, candidate.index)
                add(decoded.ip, decoded.port, candidate.mid, candidate.index)
            }
            result.append(candidate)
        }
        for (ip, port) in extra { add(ip, port, native.last?.mid ?? "0", native.last?.index ?? 0) }
        return result
    }

    /// One of our candidates as the `/ice` endpoint takes it: what a browser's `RTCIceCandidate` serialises to, which is
    /// what the official client sends. No `a=` in front (only the console's own candidates carry one); with it the
    /// console may not read the entry, which goes unnoticed on the same network, where it learns our address from the
    /// packets we send it, but not away from home, where it has to send to our public address first.
    static func localCandidate(sdp: String, mid: String?, index: Int32) -> [String: Any] {
        var c: [String: Any] = ["candidate": stripPrefix(sdp), "sdpMid": mid ?? "0", "sdpMLineIndex": index]
        let parts = sdp.split(separator: " ")
        if let i = parts.firstIndex(of: "ufrag"), i + 1 < parts.count { c["usernameFragment"] = String(parts[i + 1]) }
        return c
    }

    /// The STUN servers the session configuration names (`serverDetails.stunServerAddresses`), as libwebrtc takes them.
    static func stunServers(_ serverDetails: [String: Any]) -> [String] {
        ((serverDetails["stunServerAddresses"] as? [Any]) ?? []).compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased().hasPrefix("stun:") && $0.count > 5 }
    }

    /// A second Microsoft STUN server, at another address than the one the session names. It is only there to compare
    /// answers: see `isSymmetricNAT`.
    static let natCheckSTUNServer = "stun:worldaz.relay.teams.microsoft.com:3478"

    /// Whether our own candidates show one local socket under two public addresses or ports, one per STUN server.
    /// That is a network that maps every destination differently (symmetric NAT): the address the console is told
    /// is not the one our packets to it come from, so the two sides cannot open a path to each other.
    static func isSymmetricNAT(_ candidates: [String]) -> Bool {
        var mapped: [String: Set<String>] = [:]
        for c in candidates {
            let p = c.split(separator: " ").map(String.init)
            guard p.count > 5, let t = p.firstIndex(of: "typ"), t + 1 < p.count, p[t + 1] == "srflx",
                  let a = p.firstIndex(of: "raddr"), a + 1 < p.count, let r = p.firstIndex(of: "rport"), r + 1 < p.count else { continue }
            mapped["\(p[a + 1]):\(p[r + 1])", default: []].insert("\(p[4]):\(p[5])")
        }
        return mapped.values.contains { $0.count > 1 }
    }

    static func isIPv4(_ s: String) -> Bool {
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        return p.count == 4 && p.allSatisfy { UInt8($0) != nil }
    }
}
