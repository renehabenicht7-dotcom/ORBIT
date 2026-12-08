import SwiftUI
#if os(iOS) && canImport(FoundationModels)
import FoundationModels
#endif

struct ConnectionDiagnosisView: View {
    let report: ConnectionDiagnosis
    let close: () -> Void
    @State private var symptom: ConnectionDiagnosis.Symptom = .picture
    @State private var chosen: ConnectionDiagnosis.Check?
    @State private var aiNote: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(report.finding.title).font(.headline)
                    Text(report.finding.detail)
                    if report.samples.count >= 4, report.seconds >= 4 {
                        Text("Messfenster: \(Int(report.seconds)) s · Standbilder: \(report.freezes)")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if report.stage == .live {
                        Picker("Was fällt dir auf?", selection: $symptom) {
                            ForEach(ConnectionDiagnosis.Symptom.allCases, id: \.self) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                    }
                    Label(chosen?.text ?? report.checks(for: symptom)[0].text, systemImage: "checkmark.circle")
                    #if os(iOS) && canImport(FoundationModels)
                    if #available(iOS 26.0, *) {
                        Button {
                            askOnDevice()
                        } label: {
                            Label("Nächsten Test mit lokaler KI wählen", systemImage: "sparkles")
                        }
                        .disabled(task != nil)
                        if task != nil { ProgressView("Lokale KI prüft …") }
                        if let aiNote { Text(aiNote).font(.footnote).foregroundStyle(.secondary) }
                    }
                    #endif
                    DisclosureGroup("Weitere Verbindungstipps") {
                        VStack(alignment: .leading, spacing: 10) {
                            if report.home {
                                Text("Xbox: Einstellungen → Geräte und Verbindungen → Remotefunktionen prüfen und den Remote-Play-Test starten.")
                                Text("Teste zuerst im selben Heimnetz. Wenn möglich: Xbox per LAN-Kabel, iPhone im 5-GHz-WLAN.")
                                #if os(iOS)
                                Text("Falls iGreenLight unter Einstellungen → Datenschutz & Sicherheit → Lokales Netzwerk angezeigt wird, erlaube den Zugriff.")
                                #endif
                                Text("Wenn es daheim klappt, aber unterwegs nicht, teste zuerst ein anderes Netz statt anderer Codec- oder Pufferwerte.")
                            } else {
                                Text("Prüfe denselben Titel mit deinem Konto im offiziellen Xbox Cloud Gaming. Änderungen an deiner Xbox helfen bei Cloud Gaming nicht.")
                            }
                        }
                        .font(.footnote)
                        .padding(.top, 8)
                    }
                    Text("Die Prüfung ändert keine Einstellungen und sendet keine Diagnosedaten.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(22)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Verbindungshilfe")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig", action: close) } }
        }
        .onChange(of: symptom) { _, _ in reset() }
        .onDisappear { reset() }
    }

    private func reset() {
        task?.cancel()
        task = nil
        chosen = nil
        aiNote = nil
    }

    #if os(iOS) && canImport(FoundationModels)
    @available(iOS 26.0, *)
    @MainActor private func askOnDevice() {
        guard task == nil else { return }
        guard SystemLanguageModel.default.isAvailable else {
            chosen = nil
            aiNote = "Apple Intelligence ist gerade nicht verfügbar. Oben steht die normale Empfehlung."
            return
        }
        let options = report.checks(for: symptom)
        let available = options.map { "\($0.id): \($0.text)" }.joined(separator: "\n")
        // The model only sees an app-defined finding, coarse input and prewritten options.
        // Its output is never displayed or executed; only an exact allowed ID is accepted.
        let prompt = """
            Befund: \(report.finding.title). \(report.finding.detail)
            Nutzerrückmeldung: \(report.stage == .live ? symptom.rawValue : "Verbindung fehlgeschlagen").
            Wähle genau einen sinnvollen, risikoarmen ersten Test aus dieser Liste:
            \(available)
            Antworte nur mit der ID vor dem Doppelpunkt.
            """
        chosen = nil
        aiNote = nil
        task = Task { @MainActor in
            defer { if !Task.isCancelled { task = nil } }
            do {
                let model = LanguageModelSession(model: SystemLanguageModel.default)
                let reply = try await model.respond(to: prompt)
                guard !Task.isCancelled else { return }
                let id = reply.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                chosen = options.first { $0.id == id }
                aiNote = chosen == nil ? "Die normale Empfehlung bleibt sichtbar." : "Test auf dem iPhone ausgewählt. Die genaue Ursache ist damit noch nicht bestätigt."
            } catch {
                guard !Task.isCancelled else { return }
                aiNote = "Die lokale KI konnte nicht antworten. Oben steht die normale Empfehlung."
            }
        }
    }
    #endif
}
