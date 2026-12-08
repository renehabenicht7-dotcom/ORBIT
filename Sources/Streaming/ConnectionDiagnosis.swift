import Foundation

/// Only short-lived, numeric stream measurements. No endpoint, account, log, raw error or video data.
struct ConnectionSample {
    var seconds: Double
    var decoded: Double
    var dropped: Double?
    var lost: Double?
    var received: Double?
    var freezes: Int
}

struct ConnectionDiagnosis {
    enum Stage: Equatable { case setup, transport, interrupted, live }
    enum Symptom: String, CaseIterable, Hashable {
        case picture = "Bild hängt"
        case controls = "Steuerung reagiert spät"
        case television = "Nur am Fernseher"
    }
    enum Finding: Equatable {
        case setup, transport, interrupted, insufficient, noVideo, lossWithBreaks, imageBreaks, quiet
        var title: String {
            switch self {
            case .setup: "Start vor der Stream-Verbindung abgebrochen"
            case .transport: "Kein spielbares Bild beim Verbinden"
            case .interrupted: "Ein bereits laufender Stream wurde getrennt"
            case .insufficient: "Noch zu wenig Messdaten"
            case .noVideo: "Keine neuen Bilder decodiert"
            case .lossWithBreaks: "Paketverlust und Bildaussetzer im selben Zeitraum"
            case .imageBreaks: "Bildaussetzer im Stream gemessen"
            case .quiet: "Keine klaren Aussetzer im kurzen Messfenster"
            }
        }
        var detail: String {
            switch self {
            case .setup: "Es gibt noch keine Videomessung. Die genaue Ursache ist daraus nicht erkennbar."
            case .transport: "Der Aufbau lief, ein empfangenes Bild ist aber nicht belegt. Das beweist kein WLAN-Problem."
            case .interrupted: "Das Bild war bereits da. Die Trennung allein verrät nicht, wodurch sie ausgelöst wurde."
            case .insufficient: "Lass den Stream einige Sekunden laufen und öffne die Prüfung erneut."
            case .noVideo: "Mehrere frische Messungen zeigen keinen Bildfortschritt. Die Ursache kann die Übertragung oder die Verarbeitung sein."
            case .lossWithBreaks: "Die Auffälligkeiten traten im selben Messfenster auf. Ein Netzwerkproblem ist möglich, aber nicht bewiesen."
            case .imageBreaks: "Die Messung kann nicht sicher zwischen Netzwerk, Decoder und Bildausgabe unterscheiden."
            case .quiet: "Das schließt frühere Aussetzer, Verzögerung der Steuerung oder Ruckler nach der Ausgabe ans TV nicht aus."
            }
        }
    }

    struct Check: Equatable {
        let id: String
        let text: String
    }

    let stage: Stage
    let home: Bool
    let samples: [ConnectionSample]

    var seconds: Double { samples.reduce(0) { $0 + $1.seconds } }
    var drops: Double { samples.compactMap(\.dropped).reduce(0, +) }
    var freezes: Int { samples.reduce(0) { $0 + $1.freezes } }

    var finding: Finding {
        switch stage {
        case .setup: return .setup
        case .transport: return .transport
        case .interrupted: return .interrupted
        case .live: break
        }
        guard samples.count >= 4, seconds >= 4 else { return .insufficient }
        if samples.allSatisfy({ $0.decoded == 0 }) { return .noVideo }
        let packetSamples = samples.compactMap { sample -> (lost: Double, received: Double)? in
            guard let l = sample.lost, let r = sample.received else { return nil }
            return (l, r)
        }
        let lost = packetSamples.reduce(0) { $0 + $1.lost }
        let total = packetSamples.reduce(0) { $0 + $1.received + $1.lost }
        if freezes > 0 || drops >= 3 {
            if packetSamples.count >= 3, total >= 200, lost / total >= 0.02 { return .lossWithBreaks }
            return .imageBreaks
        }
        return .quiet
    }

    func checks(for symptom: Symptom) -> [Check] {
        let xbox = Check(id: "xbox", text: "Prüfe die Remotefunktionen auf der Xbox und starte dort den Remote-Play-Test.")
        let cloud = Check(id: "cloud", text: "Starte das gleiche Spiel zum Vergleich im offiziellen Xbox Cloud Gaming.")
        let network = Check(id: "network", text: home ? "Teste im selben Heimnetz, möglichst mit Xbox am LAN-Kabel und iPhone nahe am WLAN-Router." : "Teste denselben Cloud-Stream in einem anderen Netz oder näher am WLAN-Router.")
        let tv = Check(id: "tv", text: "Vergleiche dieselbe Spielszene kurz auf dem iPhone ohne TV-Ausgabe. So prüfst du, ob das Ruckeln erst am Fernseher sichtbar wird.")
        let controls = Check(id: "controls", text: home ? "Vergleiche dieselbe Eingabe mit dem Controller direkt an der Xbox. Entscheidend ist, ob der Unterschied wiederholt auffällt." : "Vergleiche die Eingabe am iPhone ohne TV-Ausgabe und beobachte, ob Bild und Steuerung unterschiedlich spät reagieren.")
        let retry = Check(id: "retry", text: "Starte die Verbindung einmal neu und prüfe, ob der Fehler an derselben Stelle wiederkommt.")
        switch finding {
        case .setup, .transport: return [home ? xbox : cloud, network, retry]
        case .interrupted: return [network, retry, home ? xbox : cloud]
        case .lossWithBreaks: return symptom == .television ? [tv, network] : [network, symptom == .controls ? controls : tv]
        default:
            switch symptom {
            case .picture: return [network, tv]
            case .controls: return [controls, network]
            case .television: return [tv, network]
            }
        }
    }
}
