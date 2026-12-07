import SwiftUI
#if os(macOS)
import ServiceManagement
#endif

/// Settings as a console-style list: every row can be reached with the controller; A toggles or steps a value,
/// left / right step it either way.
struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var auth: AuthManager
    @State private var showExpert = false
    #if os(iOS)
    @AppStorage("turbo.videoOutput") private var videoOutput: StreamVideoOutput = .automatic
    #endif
    @State private var showLog = false
    @State private var showLicenses = false
    #if os(iOS)
    @State private var tryingTouchControls = false
    #else
    @State private var awdlHelper: AWDLHelperStatus?
    @State private var awdlService = SMAppService.Status.notRegistered
    @State private var awdlNote: String?
    #endif

    var body: some View {
        Group {
            if showLog {
                LogView { showLog = false }
            } else if showLicenses {
                LicensesView { showLicenses = false }
            } else if usesSimpleSettings {
                gtaSettings
            } else {
                list
            }
        }
        #if os(iOS)
        .onDisappear { showExpert = false }
        #endif
    }

    private var usesSimpleSettings: Bool {
        #if os(iOS)
        !showExpert
        #else
        settings.gtaTVMode && !showExpert
        #endif
    }

    private var gtaSettings: some View {
        PadScrollView {
            VStack(alignment: .leading, spacing: 10) {
                #if os(iOS)
                PageHeader(title: "Einstellungen") { EmptyView() }
                Label(settings.gtaTVMode ? "GTA-TV-Modus aktiv" : "Standardprofil aktiv",
                      systemImage: settings.gtaTVMode ? "gamecontroller" : "tv")
                    .font(.headline)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Xbox.surface, in: RoundedRectangle(cornerRadius: Xbox.corner))
                XboxChoiceRow(id: "settings-tv-output", title: "TV-Ausgabe",
                              detail: videoOutput == .airPlay
                                  ? "Den Empfänger am Fire TV öffnen und am iPhone unter „Bildschirmsynchronisierung“ wählen."
                                  : "Die Ausgabe kannst du auch während des Spiels umstellen.",
                              options: StreamVideoOutput.allCases, label: \.label, selection: $videoOutput)
                #else
                PageHeader(title: "GTA-VI-TV-Modus") { EmptyView() }
                Text("Bild, Zwischenbilder und TV-Ausgabe werden automatisch angepasst.")
                    .foregroundStyle(Xbox.secondaryText)
                XboxToggleRow(id: "toggle-gta-auto", title: "GTA-VI-TV-Modus", detail: "Aus stellt die gewohnte Ansicht wieder her. Deine bisherigen Einstellungen bleiben erhalten.", isOn: $settings.gtaTVMode)
                #endif
                XboxRow(id: "gta-expert", title: "Erweiterte Einstellungen", detail: "Optional für Bild, Verbindung und Steuerung.", action: { showExpert = true }) {
                    Image(systemName: "chevron.right").foregroundStyle(Xbox.secondaryText)
                }
            }
            .padding(24)
        }
    }

    private var list: some View {
        PadScrollView {
            VStack(alignment: .leading, spacing: 6) {
                PageHeader(title: "Einstellungen") { EmptyView() }
                #if os(iOS)
                XboxRow(id: "expert-back", title: "Zurück zur einfachen Ansicht", action: { showExpert = false }) {
                    Image(systemName: "chevron.left").foregroundStyle(Xbox.secondaryText)
                }
                #endif

                XboxSection(title: "Konto") {
                    XboxRow(id: "set-account", title: auth.gamertag ?? "Angemeldet", detail: "Xbox-Anmeldung aktualisieren", action: { Task { await auth.refreshAll() } }) {
                        Image(systemName: "arrow.clockwise").foregroundStyle(Xbox.secondaryText)
                    }
                    XboxRow(id: "set-signout", title: "Abmelden", action: { auth.signOut() }) {
                        Image(systemName: "rectangle.portrait.and.arrow.right").foregroundStyle(Color(red: 1, green: 0.45, blue: 0.42))
                    }
                }

                XboxSection(title: "Übertragung") {
                    XboxChoiceRow(id: "set-quality", title: "Videoqualität",
                                  detail: "Legt die gewünschte Auflösung fest.",
                                  caution: "Bei Rucklern zuerst eine Stufe zurück, z. B. von 1080p HQ auf 1080p. Mehr Auflösung ist nicht immer flüssiger.",
                                  options: StreamQuality.allCases, label: { germanOption($0.label) }, selection: $settings.quality)
                    XboxToggleRow(id: "set-hold", title: "Gewählte Auflösung erneut anfragen",
                                  detail: "Fragt nach fünf Sekunden unter der Zielauflösung erneut an, höchstens dreimal.",
                                  isOn: $settings.holdResolution)
                    HStack {
                        Text("Sprache des Spielstreams").font(.body.weight(.medium)).foregroundStyle(.white)
                        Spacer()
                        TextField("en-US", text: $settings.locale).textFieldStyle(.plain).multilineTextAlignment(.trailing)
                            .foregroundStyle(Xbox.brightGreen).frame(maxWidth: 140).autocorrectionDisabled()
                    }
                    .padding(.horizontal, 14).frame(minHeight: 46)
                    .background(Xbox.surface, in: RoundedRectangle(cornerRadius: Xbox.corner))
                }

                XboxSection(title: "Bild") {
                    XboxChoiceRow(id: "set-scaling", title: "Bildformat", options: ScalingMode.allCases, label: { germanOption($0.label) }, selection: $settings.scaling)
                    XboxChoiceRow(id: "set-upscaler", title: "Hochskalierung",
                                  detail: "Rechnet das Bild größer.",
                                  caution: "Wenn das iPhone heiß wird oder das Bild ruckelt, eine Stufe runter oder ausschalten. Den Bildratenschutz anlassen.",
                                  options: Upscaler.allCases, label: { germanOption($0.label) }, selection: $settings.upscaler)
                    if settings.upscaler != .off {
                    XboxToggleRow(id: "set-protectfps", title: "Hochskalierung bei Wärme oder hoher Last reduzieren",
                                  detail: "Reduziert die Hochskalierung bei Hitze oder hoher Last.",
                                  caution: "Am besten anlassen. Ohne Schutz kann die Hochskalierung bei Hitze den Stream zusätzlich ausbremsen.",
                                  isOn: $settings.protectFrameRate)
                    }
                    XboxToggleRow(id: "set-deband", title: "Farbverläufe glätten",
                                  detail: "Glättet sichtbare Farbstufen in Himmel, Nebel oder dunklen Bereichen, ohne Kanten gezielt zu verändern.",
                                  isOn: $settings.deband)
                    XboxChoiceRow(id: "set-sharpness", title: "Schärfe",
                                  detail: "Betont Bildkanten und Details.",
                                  caution: "Immer nur eine Stufe mehr ausprobieren. Wenn Kanten helle Ränder bekommen oder Details flimmern, wieder runterstellen.",
                                  options: Array(0...10), label: { $0 == 0 ? "Aus" : "\($0)" }, selection: $settings.sharpness)
                    if settings.sharpness > 0 || settings.deband {
                    XboxToggleRow(id: "set-adaptivesharp", title: "Bei Bildartefakten weniger nachschärfen",
                                  detail: "Verringert bei starken Kompressionsartefakten die Schärfung und glättet Farbverläufe stärker.",
                                  isOn: $settings.adaptiveSharpening)
                    }
                    XboxToggleRow(id: "set-chroma", title: "Schärfere Farbkanten",
                                  detail: "Verringert verschmierte Farbkanten, etwa bei roter Schrift. Aus nutzt die normale Interpolation.",
                                  isOn: $settings.chromaUpsampling)
                    if settings.scaling == .fit || settings.spatialFill.isGenerated {
                    XboxToggleRow(id: "set-ambient", title: "Leuchtende Bildränder",
                                  detail: "Füllt schwarze Balken mit einem sanften Farbverlauf aus dem Bildrand.",
                                  isOn: $settings.ambientBars)
                    }
                    XboxChoiceRow(id: "set-edr", title: "Helle Bildbereiche verstärken (HDR)",
                                  detail: "Verstärkt Highlights im SDR-Stream. Das ist kein natives HDR und kann auch Menüs und Untertitel aufhellen.",
                                  options: EDRExpansion.allCases, label: { germanOption($0.label) }, selection: $settings.edrExpansion)
                    XboxToggleRow(id: "set-pacing", title: "Bildrhythmus glätten (etwa 8 ms zusätzlich)",
                                  detail: "Zeigt eintreffende Bilder in gleichmäßigeren Abständen.",
                                  caution: "Kostet bei 60 Bildern/s etwa 8 ms. Wenn die Steuerung träger wirkt, ausschalten. Nicht mit Zwischenbildern kombinierbar.",
                                  disabled: settings.frameGeneration != .off, isOn: $settings.framePacing)
                    #if os(macOS)
                    XboxToggleRow(id: "set-fullscreen", title: "Streams im Vollbild starten", isOn: $settings.startFullscreen)
                    XboxChoiceRow(id: "set-controlshide", title: "Stream-Bedienelemente ausblenden",
                                  detail: "Blendet die Werkzeugleiste nach der gewählten Zeit ohne Mausbewegung aus.",
                                  options: [0, 2, 3, 5, 10], label: { $0 == 0 ? "Nie" : "Nach \($0) Sekunden" }, selection: $settings.controlsHideAfter)
                    #endif
                    XboxToggleRow(id: "set-stats", title: "Statistik beim Streamstart einblenden", isOn: $settings.showStats)
                    XboxToggleRow(id: "set-framecounter", title: "Bildrate einblenden",
                                  detail: "Zeigt Originalbilder und die ausgegebene Bildrate mit Zwischenbildern getrennt an.",
                                  isOn: $settings.frameCounter)
                }

                XboxSection(title: "Steuerung") {
                    XboxToggleRow(id: "set-onconsole", title: "Controller direkt an der Xbox",
                                  detail: "Die App zeigt nur das Bild. Gespielt wird mit dem Controller an der Xbox. Gilt nicht für Cloud Gaming.",
                                  isOn: $settings.controllerOnConsole)
                    #if os(iOS)
                    XboxToggleRow(id: "set-touch", title: "Touch-Steuerung ohne verbundenen Controller", isOn: $settings.touchControls)
                    XboxToggleRow(id: "set-touchhaptics", title: "Haptisches Feedback bei Touch-Eingaben", isOn: $settings.touchHaptics)
                    XboxRow(id: "set-trytouch", title: "Touch-Steuerung ausprobieren", action: { tryingTouchControls = true }) {
                        Image(systemName: "chevron.right").foregroundStyle(Xbox.secondaryText)
                    }
                    .fullScreenCover(isPresented: $tryingTouchControls) { TouchGamepadTestView() }
                    #endif
                    XboxChoiceRow(id: "set-kbm", title: "Tastatur und Maus", detail: keyboardMouseDetail,
                                  options: KeyboardMouseMode.allCases, label: { germanOption($0.label) }, selection: $settings.keyboardMouse)
                    if settings.keyboardMouse == .mouseAim {
                    XboxChoiceRow(id: "set-mouseaim-sens", title: "Mausempfindlichkeit",
                                  options: Array(1...10), label: { "\($0)" }, selection: $settings.mouseAimSensitivity)
                    XboxChoiceRow(id: "set-mouseaim-curve", title: "Feine Mausbewegungen",
                                  detail: "Verstärkt kleine Bewegungen, wenn sich präzises Zielen zu träge anfühlt.",
                                  options: [0, 1, 2], label: { ["Linear", "Verstärkt", "Stark"][$0] }, selection: $settings.mouseAimCurve)
                    XboxChoiceRow(id: "set-mouseaim-dz", title: "Totzone beim Zielen mit der Maus",
                                  detail: "Höher einstellen, wenn kleine Mausbewegungen nichts bewirken; niedriger, wenn die Kamera springt oder driftet.",
                                  options: Array(stride(from: 0, through: 30, by: 5)), label: { "\($0)%" }, selection: $settings.mouseAimDeadZone)
                    XboxChoiceRow(id: "set-mouseaim-vertical", title: "Vertikale Mausgeschwindigkeit",
                                  detail: "Regelt Bewegungen nach oben und unten unabhängig von der horizontalen Mausgeschwindigkeit.",
                                  options: [50, 75, 100, 125, 150, 175, 200], label: { "\($0)%" }, selection: $settings.mouseAimVertical)
                    XboxChoiceRow(id: "set-mouseaim-aiming", title: "Mausgeschwindigkeit beim Zielen",
                                  detail: "Gilt beim Halten der rechten Maustaste (LT).",
                                  options: [50, 60, 70, 80, 90, 100, 125, 150], label: { "\($0)%" }, selection: $settings.mouseAimAiming)
                    XboxToggleRow(id: "set-mouseaim-carry", title: "Schnelle Mausbewegungen ausgleichen",
                                  detail: "Gleicht sehr schnelle Bewegungen für bis zu eine Zehntelsekunde aus.",
                                  isOn: $settings.mouseAimCarry)
                    }
                    XboxToggleRow(id: "set-vibration", title: "Bei Spielvibrationen vibrieren",
                                  detail: vibrationDetail, isOn: $settings.vibration)
                }

                XboxSection(title: "Verbindung") {
                    XboxToggleRow(id: "set-consoleice", title: "Direktverbindung zur Xbox versuchen",
                                  detail: "Probiert bei Remote Play zusätzlich die Netzwerkadresse der Xbox. Ein anderer Verbindungsweg bleibt möglich.",
                                  isOn: $settings.consoleAddressCandidate)
                    regionRow("set-region-home", "Region für Remote Play", token: auth.xhome, selection: $settings.xhomeRegionOverride)
                    regionRow("set-region-cloud", "Cloud-Region", token: auth.xcloud, selection: $settings.xcloudRegionOverride)
                    #if os(macOS)
                    XboxToggleRow(id: "set-awdl", title: "AWDL beim Streamen deaktivieren",
                                  detail: "Pausiert AirDrop, AirPlay und Handoff während des Streams. Nur mit dem macOS-Helfer verfügbar.",
                                  disabled: awdlHelper == nil, isOn: $settings.awdlOffWhileStreaming)
                    awdlHelperRow
                    #endif
                }

                XboxSection(title: "Erweitert: Diagnose") {
                    XboxToggleRow(id: "set-diag", title: "Diagnose für jeden Stream aufzeichnen",
                                  detail: "Speichert technische Verbindungs- und Bilddaten lokal. Teile sie nur bewusst.",
                                  isOn: $settings.diagnosticsEnabled)
                    XboxToggleRow(id: "set-diagoverlay", title: "Diagnose einblenden", disabled: !settings.diagnosticsEnabled, isOn: $settings.diagnosticsOverlay)
                    XboxRow(id: "set-diagfolder", title: "Diagnoseordner öffnen", action: {
                        let url = DiagnosticsRecorder.rootURL
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        Platform.reveal(url)
                    }) { Image(systemName: "folder").foregroundStyle(Xbox.secondaryText) }
                    XboxChoiceRow(id: "set-codec", title: "Bevorzugter Videocodec",
                                  detail: "Wählt einen Video-Codec bevorzugt aus.",
                                  caution: "Wenn du nicht weißt, was deine Xbox unterstützt, den Standard lassen. Ein anderer Codec kann den Start erschweren.", options: VideoCodecPreference.allCases, label: { germanOption($0.label) }, selection: $settings.codecPreference)
                    XboxToggleRow(id: "set-codeconly", title: "Nur bevorzugten Codec anbieten (kein H.264-Ersatz)",
                                  detail: "Verzichtet auf H.264 als Ausweichcodec.",
                                  caution: "Am besten auslassen. Ohne Ausweichcodec kann die Verbindung scheitern.",
                                  isOn: $settings.codecOnlyPreferred)
                    XboxChoiceRow(id: "set-profile", title: "Clientprofil (os.name)",
                                  detail: "Gibt an, welchen Client die App beim Verbindungsaufbau meldet.",
                                  caution: "Bei Problemen mit dem Streamstart auf das vorherige Clientprofil zurückstellen.", options: ClientProfile.allCases, label: { germanOption($0.label) }, selection: $settings.clientProfile)
                    XboxChoiceRow(id: "set-sdk", title: "Clientkennung",
                                  detail: "Ändert die beim Start gemeldete Clientkennung.",
                                  caution: "Nur ändern, wenn du ein konkretes Problem prüfst. Wenn der Stream nicht startet, auf die vorherige Kennung zurück.", options: SDKProfile.allCases, label: { germanOption($0.label) }, selection: $settings.sdkProfile)
                    XboxChoiceRow(id: "set-bitrate", title: "Obergrenze der Videobitrate",
                                  detail: "Begrenzt die Datenrate des Videos.",
                                  caution: "Bei „Keine (Serverstandard)“ lassen, solange die Verbindung stabil ist. Eine zu niedrige Grenze verschlechtert das Bild.",
                                  options: [0] + [5, 10, 15, 20, 25, 30, 40, 50, 60, 80, 100].map { $0 * 1000 },
                                  label: { $0 == 0 ? "Keine (Serverstandard)" : "\($0 / 1000) Mbit/s" }, selection: $settings.maxVideoBitrateKbps)
                    XboxToggleRow(id: "set-1610", title: "Bild im Format 16:10 anfragen",
                                  detail: "Fragt 16:10 statt 16:9 an. Die tatsächliche Größe steht in der Statistik.",
                                  disabled: settings.reportedDisplaySize != .auto, isOn: $settings.request1610)
                    XboxChoiceRow(id: "set-display", title: "Gemeldete Bildschirmgröße",
                                  detail: "Gemeldet werden: \(settings.osName), \(settings.requestedSize.width)×\(settings.requestedSize.height).",
                                  options: ReportedDisplaySize.allCases, label: { germanOption($0.label) }, selection: $settings.reportedDisplaySize)
                }

                XboxSection(title: "Experimentell: Datenübertragung") {
                    XboxToggleRow(id: "set-rtx", title: "Erneutes Senden ermöglichen (RTX)",
                                  detail: "Versucht, verlorene Videopakete erneut anzufordern.",
                                  caution: "Experimentell. Wenn der Stream nach der Änderung schlechter läuft oder nicht startet, ausschalten und neu verbinden.",
                                  isOn: $settings.offerRTX)
                    XboxToggleRow(id: "set-playout", title: "Wiedergabe mit niedriger Latenz",
                                  detail: "Wartet kürzer auf eintreffende Videodaten.",
                                  caution: "Bei schwankendem WLAN auslassen. Der kleinere Puffer kann Aussetzer verstärken.",
                                  isOn: $settings.lowLatencyPlayout)
                    XboxToggleRow(id: "set-audiocatchup", title: "Ton nach Aussetzern schneller aufholen",
                                  detail: "Lässt den Ton nach Aussetzern schneller aufholen.",
                                  caution: "Wenn Stimmen oder Musik verzerrt klingen, wieder ausschalten.",
                                  isOn: $settings.fastAudioCatchUp)
                    XboxToggleRow(id: "set-framefeedback", title: "Bildzeitpunkte an den Server melden",
                                  detail: "Meldet die Bildzeitpunkte an den Server.",
                                  caution: "Die Wirkung auf der Xbox ist nicht belegt. Bei Problemen ausschalten und neu verbinden.",
                                  isOn: $settings.frameTimingFeedback)
                }

                XboxSection(title: "Turbo und Zwischenbilder") {
                    XboxToggleRow(id: "set-gta-auto", title: "GTA-VI-TV-Modus", detail: "Die Automatik verwendet für Remote Play eigene Regeln und lässt deine Experteneinstellungen unverändert.", isOn: $settings.gtaTVMode)
                    #if os(macOS)
                    if settings.gtaTVMode {
                        XboxRow(id: "expert-back", title: "Zurück zur einfachen Ansicht", action: { showExpert = false }) {
                            Image(systemName: "chevron.left").foregroundStyle(Xbox.secondaryText)
                        }
                    }
                    #endif
                    XboxChoiceRow(id: "set-framegen", title: "Leistungsprofil",
                                  detail: "Ergänzt Bilder zwischen den echten Spielbildern.",
                                  caution: "Das Spiel selbst rendert nicht schneller. Bei Schlieren oder träger Steuerung Zwischenbilder ausschalten.",
                                  options: FrameGeneration.allCases, label: { germanOption($0.label) }, selection: $settings.frameGeneration)
                    let profile = TurboGameProfile.gtaVISeriesS
                    XboxRow(id: "set-gta-series-s", title: "\(profile.title) aktivieren", action: {
                        settings.gtaTVMode = true
                        showExpert = false
                    }) { Image(systemName: "gamecontroller").foregroundStyle(Xbox.secondaryText) }
                    if settings.frameGeneration != .off {
                        XboxToggleRow(id: "set-framegen-awake", title: "Grafikchip reaktionsbereit halten",
                                      detail: "Turbo hält den Grafikchip nur kurz aktiv, wenn die Verarbeitung messbar langsamer wird.",
                                      isOn: $settings.frameGenerationKeepAwake)
                    }
                }

                XboxSection(title: "Experimentell: Bildfüllung") {
                    XboxChoiceRow(id: "set-spatialfill", title: "Bildfüllung",
                                  detail: "Füllt breite oder hohe Bildschirme, statt Balken zu zeigen. Experimentell; ersetzt dann das normale Bildformat.",
                                  options: SpatialFillMode.allCases, label: { germanOption($0.label) }, selection: $settings.spatialFill)
                    if settings.spatialFill.isSmart {
                    XboxChoiceRow(id: "set-spatialfill-style", title: "Art der dynamischen Bildfüllung",
                                  detail: "Regelt, wie stark sich das Bild zur Bildschirmkante dehnt.",
                                  options: SpatialFillStyle.allCases, label: { germanOption($0.label) }, selection: $settings.spatialFillStyle)
                    }
                    if settings.spatialFill.isSmart || settings.spatialFill == .panoramic {
                    XboxToggleRow(id: "set-spatialfill-hud", title: "Spielanzeigen unverzerrt lassen",
                                  detail: "Versucht Anzeigen wie Minikarte und HUD an den Rändern unverzerrt zu halten.",
                                  isOn: $settings.spatialFillHUD)
                    }
                    if settings.spatialFill.isGenerated {
                    XboxToggleRow(id: "set-spatialfill-genhud", title: "Spielanzeigen nicht in Bildränder übernehmen",
                                  detail: "Erkennt Spielanzeigen und lässt sie bei der Erzeugung der Bildränder aus.",
                                  isOn: $settings.spatialFillGeneratedHUD)
                    }
                    XboxToggleRow(id: "set-spatialfillcapture", title: "Testbild im Stream-Menü speichern",
                                  detail: "Speichert auf Wunsch das nächste decodierte Bild als PNG.",
                                  isOn: $settings.spatialFillCapture)
                    XboxRow(id: "set-spatialfillfolder", title: "Ordner für Testbilder öffnen", action: {
                        let url = AppSettings.spatialFillFramesURL
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        Platform.reveal(url)
                    }) { Image(systemName: "folder").foregroundStyle(Xbox.secondaryText) }
                }

                XboxSection(title: "Protokoll") {
                    XboxRow(id: "set-log", title: "Protokoll anzeigen", action: { showLog = true }) {
                        Image(systemName: "chevron.right").foregroundStyle(Xbox.secondaryText)
                    }
                    #if os(iOS)
                    XboxRow(id: "set-files", title: "App-Ordner in „Dateien“ öffnen", action: { Platform.reveal(Platform.dataDirectory) }) {
                        Image(systemName: "folder").foregroundStyle(Xbox.secondaryText)
                    }
                    #else
                    XboxRow(id: "set-reveallog", title: "Protokolldatei im Finder anzeigen", action: { Platform.reveal(Log.shared.logFileURL) }) {
                        Image(systemName: "folder").foregroundStyle(Xbox.secondaryText)
                    }
                    #endif
                }

                XboxSection(title: "Über die App") {
                    XboxRow(id: "set-licenses", title: "Open-Source-Lizenzen", detail: "Greenlight, WebRTC und weitere Bibliotheken", action: { showLicenses = true }) {
                        Image(systemName: "chevron.right").foregroundStyle(Xbox.secondaryText)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }

    #if os(macOS)
    /// The root helper: turn it on (registers it and sends the user to approve it), or off again.
    @ViewBuilder private var awdlHelperRow: some View {
        let running = awdlHelper != nil
        XboxRow(id: "set-awdl-helper", title: awdlHelperTitle(running: running), detail: awdlNote ?? awdlHelperDetail(running: running),
                action: { awdlHelperAction(running: running) }) {
            Image(systemName: running ? "checkmark.circle.fill" : awdlService == .requiresApproval ? "exclamationmark.circle" : "power")
                .foregroundStyle(running ? Xbox.brightGreen : Xbox.secondaryText)
        }
        .task {
            // Approval happens in System Settings, so keep asking the helper whether it is there.
            while !Task.isCancelled {
                let status = await AWDLHold.helperStatus()
                if (status != nil) != (awdlHelper != nil) { awdlNote = nil }
                awdlHelper = status
                // An XPC round trip to the system: not on the main thread.
                awdlService = await Task.detached { AWDLHold.service.status }.value
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func awdlHelperTitle(running: Bool) -> String {
        if running { return "AWDL helper is on" }
        switch awdlService {
        case .requiresApproval: return "AWDL helper is waiting for your approval"
        case .enabled: return "AWDL helper isn't answering"
        default: return "Turn on the AWDL helper"
        }
    }

    private func awdlHelperDetail(running: Bool) -> String {
        switch (running, awdlService) {
        case (true, .enabled): "Select to turn it off."
        case (true, _): "It was installed from Terminal. Select to copy the command that removes it."
        case (false, .requiresApproval): "Select to open System Settings, then switch on iGreenLight under Allow in the Background."
        case (false, .enabled): "Select to turn it off, then turn it on again."
        default: "Turning AWDL off needs administrator rights, which the app doesn't have, so a small background service does it. Select, then switch on iGreenLight under Allow in the Background in System Settings. You only do this once."
        }
    }

    private func awdlHelperAction(running: Bool) {
        let service = AWDLHold.service
        awdlNote = nil
        switch service.status {
        case .enabled:
            do { try service.unregister() } catch { awdlNote = "Couldn't turn it off: \(error.localizedDescription)" }
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
        default:
            if running {
                Platform.copy(AWDLHold.uninstallCommand)
                awdlNote = "Copied. Paste it in Terminal and enter your password."
                break
            }
            do {
                try service.register()
            } catch where service.status != .requiresApproval {
                // A build that can't register a daemon can still install the helper with the bundled script and sudo.
                if let command = AWDLHold.installCommand {
                    Platform.copy(command)
                    awdlNote = "This build can't turn the helper on by itself (\(error.localizedDescription)). A Terminal command that installs it is copied instead: paste it in Terminal and enter your password."
                } else {
                    awdlNote = "Couldn't turn it on: \(error.localizedDescription)"
                }
            } catch {}
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
        awdlService = service.status
    }
    #endif

    /// What the chosen keyboard and mouse mode does, with its key layout.
    private var keyboardMouseDetail: String {
        switch settings.keyboardMouse {
        case .off:
            return "Tastatur und Maus steuern das Spiel nicht."
        case .gamepad:
            return "Tastatur als Controller: Eingabe/Leertaste = A, Escape/Entf = B, Pfeile = Steuerkreuz, WASD = linker Stick, HUJK = rechter Stick, Q/E = Schultertasten, Z/C = Trigger, M = Menü, V = Ansicht, N = Xbox-Taste. Die Maus bleibt aus."
        case .mouseAim:
            let layout = "Experimental. For games that only take a controller, laid out like a PC shooter. Mouse = right stick, left button = RT, right button = LT, middle button or V = right stick click. WASD = left stick, Shift = left stick click, Space/Enter = A, Ctrl or C = B, R = X, F = Y, Q = LB, E = RB, arrows or 1–4 = D-pad (up, right, down, left), Tab = View, Esc = Menu, N = Xbox button."
            #if os(macOS)
            return layout + " Click the picture to capture the pointer; press ⌘ to get it back."
            #else
            return layout
            #endif
        case .native:
            #if os(macOS)
            return "Experimentell. In kompatiblen Spielen werden Maus und Tastatur direkt weitergegeben. Klick ins Bild fängt den Mauszeiger ein; ⌘ gibt ihn frei."
            #else
            return "Experimentell. Kompatible Spiele erhalten die Eingaben direkt als Maus und Tastatur."
            #endif
        }
    }

    private var vibrationDetail: String {
        #if os(iOS)
        "The controller's motors play the game's rumble. With the on-screen controls, the phone vibrates instead."
        #else
        "The controller's motors play the game's rumble."
        #endif
    }

    private func regionRow(_ id: String, _ title: String, token: XboxAuth.StreamToken?, selection: Binding<String>) -> some View {
        XboxChoiceRow(id: id, title: title, options: [""] + (token?.offeringSettings.regions.map(\.name) ?? []),
                      label: { $0.isEmpty ? "Default (\(token?.defaultRegion?.name ?? "-"))" : $0 }, selection: selection)
    }
}

/// Settings → About → Open-source licences: the texts in the bundle's `Licenses` folder.
struct LicensesView: View {
    let onClose: () -> Void

    private static let texts: [(name: String, text: String)] = {
        guard let dir = Bundle.main.url(forResource: "Licenses", withExtension: nil),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            (try? String(contentsOf: url, encoding: .utf8)).map { (url.deletingPathExtension().lastPathComponent, $0) }
        }
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            XboxButton(id: "licenses-back", title: "Zurück", systemImage: "chevron.left", prominent: false, action: onClose)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Self.texts, id: \.name) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.name).font(.title3.bold()).foregroundStyle(.white)
                            Text(item.text).font(.system(.caption, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
            }
            .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: Xbox.corner))
        }
        .padding(20)
        .padScope("licenses", onBack: onClose)
    }
}

// The values behind these display labels are left untouched to preserve saved settings.
func germanOption(_ english: String) -> String {
    switch english {
    case "On": "An"
    case "Off": "Aus"
    case "Unknown": "Status unbekannt"
    case "1440p (best)": "1440p (höchste Auflösung)"
    case "Fit (letterbox)": "Einpassen (schwarze Ränder)"
    case "Zoom (fill, crop)": "Füllen (Bild wird beschnitten)"
    case "Stretch": "Strecken"
    case "Off (bilinear)": "Aus (bilinear)"
    case "Off (SDR)": "Aus (SDR)"
    case "Subtle (up to 1.5×)": "Leicht (bis 1,5×)"
    case "Medium (up to 2.5×)": "Mittel (bis 2,5×)"
    case "Strong (up to 4×)": "Stark (bis 4×)"
    case "Not used": "Aus"
    case "Keyboard plays as a controller": "Tastatur als Controller"
    case "Keyboard and mouse play as a controller": "Tastatur und Maus als Controller"
    case "Sent to the game as keyboard and mouse": "Tastatur und Maus an das Spiel senden"
    case "From Quality setting": "Nach Videoqualität"
    case "From Quality / 16:10 setting": "Nach Videoqualität / 16:10"
    case "Off (use the Scaling setting)": "Aus (normales Bildformat)"
    case "Panoramic (fixed warp)": "Panorama (feste Verzerrung)"
    case "Smart (follows the picture)": "Dynamisch (folgt der Szene)"
    case "Smart, alternative analysis": "Dynamisch (alternative Analyse)"
    case "Generated bars (MI-GAN)": "Generierte Bildränder (MI-GAN)"
    case "Generated bars, finer (MI-GAN 512, 2× cost)": "Feinere Bildränder (doppelte Last)"
    case "Generated bars, a tile per bar (2× cost)": "Generiert je Bildrand (doppelte Last)"
    case "Gentle (spread the stretch)": "Sanft (gleichmäßig verteilt)"
    case "Balanced": "Ausgewogen"
    case "Strong (keep the middle true)": "Stark (Bildmitte unverzerrt)"
    case "Latency · No generated frames": "Niedrige Latenz · Ohne Zwischenbilder"
    case "Up to 60 fps, fastest (generated at 576p)": "Bis zu 60 Bilder/s · Sehr schnell (576p)"
    case "Up to 60 fps, fast (generated at 720p)": "Bis zu 60 Bilder/s · Schnell (720p)"
    case "Balanced · 75% size, tiled": "Ausgewogen · 75 % Auflösung, gekachelt"
    case "Quality · Full size, tiled": "Qualität · Volle Auflösung, gekachelt"
    case "Turbo · Adaptive": "Turbo · Automatisch angepasst"
    default: english
    }
}
