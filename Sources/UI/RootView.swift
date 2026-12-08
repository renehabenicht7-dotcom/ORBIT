import SwiftUI
#if os(iOS)
import Network
#endif
import Metal
#if os(iOS)
import CoreML
import CoreVideo
import os
import Darwin
import UIKit
import ImageIO
import UniformTypeIdentifiers
#endif

enum HomeTab: String, CaseIterable {
    case consoles = "Consoles", cloud = "Cloud Gaming", settings = "Settings"
    var title: String { switch self { case .consoles: "Konsolen"; case .cloud: "Cloud"; case .settings: "Einstellungen" } }
    var icon: String { switch self { case .consoles: "tv"; case .cloud: "cloud"; case .settings: "gearshape" } }
}

extension Notification.Name {
    /// Posted by the Mac's Settings… menu item (⌘,).
    static let showSettingsTab = Notification.Name("showSettingsTab")
}

/// The dashboard: a tab strip along the top (LB / RB), the selected page, controller hints along the bottom.
struct RootView: View {
    @EnvironmentObject var auth: AuthManager
    @EnvironmentObject var library: LibraryModel
    @ObservedObject private var nav = PadNavigator.shared
    @State private var tab: HomeTab = .consoles
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    @State private var streaming: StreamTarget?
    @State private var touchTest = TouchGamepadTestView.requested
    #else
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        ZStack {
            XboxBackground()
            #if os(iOS)
            OrbitDashboard()
                .environment(\.startStream, StartStreamAction { streaming = $0 })
            #else
            switch auth.state {
            case .signedIn: home
            default: SignInView()
            }
            #endif
        }
        .preferredColorScheme(.dark)
        .tint(Xbox.brightGreen)
        .padKeyboard()
        // Signed out (or the sign-in expired): end that account's streams and drop its consoles and games.
        .onChange(of: auth.state) { old, new in
            guard old == .signedIn, new != .signedIn else { return }
            _ = StreamSession.stopAllForTermination(reason: "Abgemeldet.")
            library.clear()
        }
        #if os(iOS)
        .fullScreenCover(item: $streaming) { target in
            StreamContainer(target: target)
                .environmentObject(auth)
                .environmentObject(AppSettings.shared)
        }
        .fullScreenCover(isPresented: $touchTest) { TouchGamepadTestView() }
        #endif
    }

    private var home: some View {
        VStack(spacing: 0) {
            topBar
            Group {
                switch tab {
                case .consoles: ConsoleListView()
                case .cloud: CloudLibraryView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            PadHints(hints: [(.a, "Auswählen"), (.lb, ""), (.rb, "Bereich wechseln")])
        }
        #if os(iOS)
        .environment(\.startStream, StartStreamAction { streaming = $0 })
        #else
        .environment(\.startStream, StartStreamAction { target in
            // One stream at a time: a second request brings the running one to the front.
            if StreamSession.hasActive, let w = StreamWindow.current { w.makeKeyAndOrderFront(nil) }
            else { openWindow(id: "stream", value: target) }
        })
        #endif
        .onAppear { nav.onTab = { step in select(step) } }
        .onReceive(NotificationCenter.default.publisher(for: .showSettingsTab)) { _ in tab = .settings; nav.resetFocus() }
    }

    private func select(_ step: Int) {
        let all = HomeTab.allCases
        let i = (all.firstIndex(of: tab)! + step + all.count) % all.count
        tab = all[i]
        nav.resetFocus()
    }

    private var topBar: some View {
        HStack(spacing: sizeClass == .compact ? 4 : 10) {
            if sizeClass != .compact {
                Image(systemName: "gamecontroller.fill").font(.system(size: 24)).foregroundStyle(.white)
                    .padding(.trailing, 10)
                    .accessibilityHidden(true)
            }
            ForEach(HomeTab.allCases, id: \.self) { t in
                PadButton(id: "tab-\(t.rawValue)", priority: -1, scale: 1.0) {
                    tab = t
                } label: { _ in
                    VStack(spacing: 5) {
                        Text(t.title).font(.system(size: sizeClass == .compact ? 15 : 17, weight: tab == t ? .bold : .medium))
                            .foregroundStyle(tab == t ? .white : Xbox.secondaryText)
                            .lineLimit(1).minimumScaleFactor(0.75)
                        Capsule().fill(tab == t ? Xbox.brightGreen : .clear).frame(height: 3)
                    }
                    .padding(.horizontal, sizeClass == .compact ? 8 : 12)
                    .frame(minHeight: 44)
                    .frame(maxWidth: sizeClass == .compact ? .infinity : nil)
                    .contentShape(Rectangle())
                }
            }
            Spacer(minLength: 0)
            if sizeClass != .compact {
                Label(auth.gamertag ?? "Angemeldet", systemImage: "person.crop.circle.fill")
                    .font(.callout.weight(.medium)).foregroundStyle(Xbox.secondaryText).lineLimit(1)
            }
        }
        .padding(.horizontal, sizeClass == .compact ? 14 : 24).padding(.top, 10).padding(.bottom, 6)
    }
}


#if os(iOS)
// ORBIT Play: provider-first iPhone shell. Existing streaming and settings views are reused.
@MainActor
private struct OrbitDashboard: View {
    private enum Page: String {
        case home, providers, cloud, console, settings, hardware, advanced
        var title: String {
            switch self {
            case .home: "Start"
            case .providers: "Anbieter"
            case .cloud: "Xbox Cloud Gaming"
            case .console: "Meine Xbox"
            case .settings: "Einstellungen"
            case .hardware: "Hardware-Labor"
            case .advanced: "Erweiterte Einstellungen"
            }
        }
    }
    @EnvironmentObject private var auth: AuthManager
    @Environment(\.startStream) private var startStream
    @Environment(\.openURL) private var openURL
    @ObservedObject private var nav = PadNavigator.shared
    @AppStorage(OrbitRecent.key) private var recentData = Data()
    @AppStorage("turbo.videoOutput") private var videoOutput: StreamVideoOutput = .automatic
    @AppStorage(OrbitLinkProfile.key) private var orbitLinkProfile: OrbitLinkProfile = .standard
    @AppStorage(OrbitGamePreset.key) private var orbitGamePreset: OrbitGamePreset = .balanced
    @AppStorage(OrbitPerformanceMode.key) private var orbitPerformanceMode: OrbitPerformanceMode = .defaultMode
    @State private var orbitLANLabOpen = false
    @State private var page: Page = Self.initialPage
    private static let initialPage: Page = {
        #if DEBUG
        if CommandLine.arguments.contains("--orbit-preview-providers") { return .providers }
        #endif
        return .home
    }()
    @State private var providerReturn: Page = .home
    @State private var externalError = false
    @State private var labReport = ""
    @State private var labWorker: Task<String, Never>?
    @State private var coreMLMessage = ""
    @State private var motionReport = ""
    @State private var neuralReport = ""
    @State private var neuralCapture = false
    @State private var neuralImage: Data?
    @State private var neuralWorker: Task<OrbitNeuralR10Lab.Report, Never>?
    private var testingHardware: Bool { labWorker != nil || neuralWorker != nil }
    @State private var neuralTested: Set<OrbitNeuralCandidate> = []

    @AppStorage("orbit.coreml.calibration.v1") private var coreMLReport = ""
    @Environment(\.scenePhase) private var orbitScenePhase
    private let accent = Color(red: 0.30, green: 0.89, blue: 0.83)
    private let panel = Color(red: 0.105, green: 0.123, blue: 0.14)
    private let graphite = Color(red: 0.044, green: 0.055, blue: 0.066)
    private let muted = Color(red: 0.70, green: 0.77, blue: 0.80)

    private var recent: StreamTarget? {
        guard auth.state == .signedIn, auth.hasXCloud, !auth.demo,
              let account = auth.gamertag, !account.isEmpty,
              let record = try? JSONDecoder().decode(OrbitRecent.self, from: recentData),
              record.account == account, record.target.kind == .cloud else { return nil }
        return record.target
    }

    var body: some View {
        ZStack {
            graphite.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Group {
                    switch page {
                    case .home: homePage
                    case .providers: providerPage
                    case .cloud: cloudPage
                    case .console: consolePage
                    case .settings: labSettingsPage
                    case .hardware: hardwarePage
                    case .advanced: advancedSettingsPage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                PadHints(hints: page == .home ? [(.a, "Öffnen")] : [(.a, "Öffnen"), (.b, "Zurück")])
            }
            .padScope("orbit-\(page.rawValue)", onBack: page == .home ? nil : { back() })
            .id(page)
        }
        .onAppear { nav.onTab = nil; nav.activateConnectedPad() }
        .onChange(of: nav.padConnected) { _, connected in
            if connected { nav.activateConnectedPad() }
        }
        .onChange(of: page) { _, _ in nav.resetFocus() }
        .onChange(of: orbitScenePhase) { _, phase in
            if phase != .active { labWorker?.cancel(); neuralWorker?.cancel() }
        }
        .sheet(isPresented: $orbitLANLabOpen) { OrbitLANLab() }
        .alert("Browser konnte nicht geöffnet werden", isPresented: $externalError) {
            Button("OK", role: .cancel) {}
        } message: { Text("Öffne den Dienst in Safari.") }
    }

    private func go(_ destination: Page) {
        guard !testingHardware else { return }
        if destination == .cloud || destination == .console { providerReturn = page == .providers ? .providers : .home }
        page = destination
    }
    private func back() {
        switch page {
        case .cloud, .console: go(providerReturn)
        case .providers, .settings: go(.home)
        case .hardware, .advanced: go(.settings)
        case .home: break
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if page != .home {
                orbitButton("orbit-back", priority: -1, corner: 12, action: back) {
                    Image(systemName: "chevron.left").font(.headline)
                        .frame(width: 44, height: 44)
                        .background(panel, in: RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityLabel("Zurück")
            }
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(accent.opacity(0.13))
                Ellipse().stroke(accent.opacity(0.85), lineWidth: 1.5)
                    .frame(width: 25, height: 14).rotationEffect(.degrees(-28))
                RoundedRectangle(cornerRadius: 2).stroke(accent, lineWidth: 1.5).frame(width: 16, height: 11)
            }
            .frame(width: 41, height: 41).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("ORBIT Play").font(.system(.headline, design: .rounded, weight: .heavy))
                    .accessibilityAddTraits(.isHeader)
                Text(page.title).font(.caption2.weight(.semibold))
                    .foregroundStyle(muted)
            }
            Spacer(minLength: 4)
            if nav.padConnected {
                Image(systemName: "gamecontroller.fill").foregroundStyle(accent)
                    .padding(9).background(accent.opacity(0.10), in: Capsule())
                    .accessibilityLabel("Controller verbunden")
            }
            if page == .home {
                orbitButton("orbit-settings", priority: -2, corner: 12) { go(.settings) } label: {
                    Image(systemName: "gearshape").font(.headline)
                        .frame(width: 44, height: 44)
                        .background(panel, in: RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityLabel("Einstellungen")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22).padding(.vertical, 6)
    }

    private func orbitButton<Label: View>(_ id: String, priority: Int = 0, corner: CGFloat,
                                          action: @escaping () -> Void,
                                          @ViewBuilder label: () -> Label) -> some View {
        let focused = nav.isFocused(id)
        return Button {
            nav.pointerUsed()
            action()
        } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            RoundedRectangle(cornerRadius: corner).strokeBorder(
                focused ? accent : .white.opacity(0.09), lineWidth: focused ? 2.5 : 1)
                .allowsHitTesting(false)
        }
        .shadow(color: focused ? accent.opacity(0.30) : .clear, radius: 8)
        .padFocusable(id, priority: priority, action: action)
    }

    private var homePage: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 590
            PadScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    hero(compact: wide)
                    if wide {
                        HStack(spacing: 10) { shortcuts }
                        HStack(spacing: 10) { quickControls }
                    } else {
                        VStack(spacing: 9) { shortcuts }
                        VStack(spacing: 9) { quickControls }
                    }
                }
                .padding(.horizontal, 22).padding(.vertical, 8)
            }
        }
    }

    private func hero(compact: Bool) -> some View {
        let last = recent
        let title = last == nil ? "Anbieter wählen" : "Weiter spielen"
        return orbitButton("orbit-hero", priority: 10, corner: 19) {
            if let last { startStream(last) } else { go(.providers) }
        } label: {
            ZStack(alignment: .trailing) {
                RoundedRectangle(cornerRadius: 19).fill(
                    LinearGradient(colors: [Color(red: 0.075, green: 0.15, blue: 0.175),
                                            Color(red: 0.075, green: 0.29, blue: 0.29)],
                                   startPoint: .bottomLeading, endPoint: .topTrailing))
                heroArtwork
                    .frame(width: compact ? 260 : 164)
                    .opacity(compact ? 1 : 0.50)
                    .clipped().accessibilityHidden(true)
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(last == nil ? "CLOUD + REMOTE PLAY" : "ZULETZT GESTARTET")
                            .font(.caption2.weight(.heavy)).tracking(1.7).foregroundStyle(accent)
                        Text(title)
                            .font(.system(compact ? .largeTitle : .title, design: .rounded, weight: .heavy))
                            .foregroundStyle(.white)
                        Text(last?.name ?? "Spiele auch ohne eigene Xbox.")
                            .font(.subheadline).foregroundStyle(muted).lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: last == nil ? "arrow.right" : "play.fill")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(graphite)
                        .frame(width: 42, height: 42).background(accent, in: Circle())
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 18).padding(.vertical, 13)
            }
            .frame(maxWidth: .infinity, minHeight: compact ? 116 : 144, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 19))
        }
        .accessibilityElement(children: .combine)
    }

    private var heroArtwork: some View {
        ZStack {
            Ellipse().stroke(accent.opacity(0.22), lineWidth: 1)
                .frame(width: 197, height: 62).rotationEffect(.degrees(-23))
            Ellipse().stroke(accent.opacity(0.42), lineWidth: 1)
                .frame(width: 227, height: 78).rotationEffect(.degrees(-23))
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: 54, weight: .regular))
                .foregroundStyle(accent.opacity(0.30)).rotationEffect(.degrees(-8))
            Circle().fill(accent).frame(width: 7, height: 7).offset(x: 79, y: -46)
        }
        .offset(x: -23)
    }

    @ViewBuilder private var shortcuts: some View {
        shortcut("orbit-quick-cloud", "Xbox Cloud Gaming", "Keine Xbox nötig", "cloud.fill") { go(.cloud) }
        shortcut("orbit-quick-home", "Meine Xbox", "Remote Play", "tv") { go(.console) }
        shortcut("orbit-quick-all", "Alle Anbieter", "Cloud & Remote Play", "square.grid.2x2") { go(.providers) }
    }

    @ViewBuilder private var quickControls: some View {
        quickControl("orbit-start-output", "Bildausgabe", outputName, "display") {
            let modes = StreamVideoOutput.allCases
            if let i = modes.firstIndex(of: videoOutput) { videoOutput = modes[(i + 1) % modes.count] }
        }
        quickControl("orbit-start-preset", "Spielprofil · Meine Xbox", orbitGamePreset.label, "slider.horizontal.3") {
            let presets = OrbitGamePreset.allCases
            if let i = presets.firstIndex(of: orbitGamePreset) { orbitGamePreset = presets[(i + 1) % presets.count] }
        }
    }

    private var outputName: String {
        switch videoOutput {
        case .automatic: "Auto"
        case .hdmi: "HDMI"
        case .airPlay: "AirPlay"
        }
    }

    private func quickControl(_ id: String, _ title: String, _ value: String, _ icon: String,
                              action: @escaping () -> Void) -> some View {
        orbitButton(id, corner: 12, action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(accent)
                Text(title).font(.caption.weight(.medium)).foregroundStyle(muted)
                Spacer(minLength: 2)
                Text(value).font(.caption.weight(.bold)).foregroundStyle(.white)
                Image(systemName: "arrow.clockwise").font(.caption2).foregroundStyle(accent)
            }
            .padding(.horizontal, 11).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(panel.opacity(0.70), in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityLabel(title).accessibilityValue(value)
        .accessibilityHint("Wechselt zur nächsten Option")
    }

    private func shortcut(_ id: String, _ title: String, _ detail: String, _ icon: String,
                          action: @escaping () -> Void) -> some View {
        orbitButton(id, corner: 13, action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.callout.weight(.semibold)).foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    Text(detail).font(.caption2).foregroundStyle(muted)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(muted)
                    .accessibilityHidden(true)
            }
            .padding(9).frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(panel, in: RoundedRectangle(cornerRadius: 13))
        }
        .accessibilityElement(children: .combine)
    }

    private var providerPage: some View {
        GeometryReader { geometry in
            let count = geometry.size.width >= 650 ? 3 : (geometry.size.width >= 455 ? 2 : 1)
            PadScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SPIELEN").font(.caption2.weight(.heavy)).tracking(2.2).foregroundStyle(accent)
                        Text("Wähle deinen Anbieter")
                            .font(.system(.title, design: .rounded, weight: .heavy)).foregroundStyle(.white)
                            .accessibilityAddTraits(.isHeader)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count), spacing: 12) {
                        providerCard("orbit-provider-cloud", "Xbox Cloud Gaming", "Spielt in der App",
                                     "Keine eigene Xbox nötig", "cloud.fill", priority: 2) { go(.cloud) }
                        providerCard("orbit-provider-console", "Meine Xbox", "Spielt in der App",
                                     "Remote Play von deiner Konsole", "tv", priority: 1) { go(.console) }
                        providerCard("orbit-provider-gfn", "GeForce NOW", "Öffnet im Browser",
                                     "Streaming läuft außerhalb von ORBIT Play", "bolt.fill", external: true) {
                            openBrowser("https://play.geforcenow.com")
                        }
                    }
                    Text("Anmeldung und Spieleverfügbarkeit hängen vom gewählten Dienst ab. ORBITs TV-Ausgabe gilt nicht für Browser-Streams.")
                        .font(.caption2).foregroundStyle(muted)
                }
                .padding(.horizontal, 22).padding(.vertical, 8)
            }
        }
    }

    private func providerCard(_ id: String, _ title: String, _ mode: String, _ detail: String,
                              _ symbol: String, priority: Int = 0, external: Bool = false,
                              action: @escaping () -> Void) -> some View {
        orbitButton(id, priority: priority, corner: 15, action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: symbol).font(.system(size: 24, weight: .semibold)).foregroundStyle(accent)
                        .frame(width: 43, height: 39)
                        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    Spacer(minLength: 3)
                    Image(systemName: external ? "arrow.up.right.square" : "chevron.right")
                        .font(.caption.weight(.bold)).foregroundStyle(muted)
                }.accessibilityHidden(true)
                Spacer(minLength: 2)
                Text(title).font(.headline.weight(.bold)).foregroundStyle(.white)
                Text(mode).font(.caption2.weight(.bold)).foregroundStyle(accent)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(accent.opacity(0.09), in: Capsule())
                Text(detail).font(.caption2).foregroundStyle(muted)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 142, alignment: .leading)
            .background(
                LinearGradient(colors: [Color(red: 0.12, green: 0.18, blue: 0.21), panel],
                               startPoint: .topTrailing, endPoint: .bottomLeading),
                in: RoundedRectangle(cornerRadius: 15))
        }
        .accessibilityElement(children: .combine)
    }

    private var consolePage: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Text("Bildausgabe").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                ForEach(StreamVideoOutput.allCases, id: \.self) { output in
                    PadButton(id: "orbit-output-\(output.rawValue)", corner: 10, scale: 1) {
                        videoOutput = output
                    } label: { focused in
                        Text(output == .automatic ? "Auto" : output == .hdmi ? "HDMI" : "AirPlay")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(videoOutput == output ? .black : .white)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(videoOutput == output ? accent : panel, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityLabel(output.label)
                }
            }
            .padding(.horizontal, 22)
            if videoOutput == .hdmi {
                Text("USB-C-HDMI verbinden. Controller bleibt am iPhone oder an der Xbox.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22)
            }
            XboxChoiceRow(id: "orbit-console-preset", title: "Spielprofil",
                          options: OrbitGamePreset.allCases, label: \.label, selection: $orbitGamePreset)
                .padding(.horizontal, 22)
            accountGate { ConsoleListView() }
        }
    }


    private var advancedSettingsPage: some View {
        VStack(spacing: 8) {
            XboxChoiceRow(id: "orbit-performance-mode", title: "Hardware-Leistung",
                          caution: "Maximale Dauerleistung erlaubt höheren Stromverbrauch. Temperatur, Stromsparmodus und Originalbilder behalten Vorrang.",
                          options: OrbitPerformanceMode.allCases, label: \.label, selection: $orbitPerformanceMode)
                .padding(.horizontal, 22)
            accountGate { SettingsView() }
        }
    }

    private var labSettingsPage: some View {
        PadScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Einfach spielen").font(.title2.bold()).foregroundStyle(.white)
                XboxChoiceRow(id: "orbit-default-preset", title: "Spielprofil", detail: "Für den nächsten Xbox-Remote-Play-Start",
                              options: OrbitGamePreset.allCases, label: \.label, selection: $orbitGamePreset)
                Text(orbitGamePreset == .direct ? "Originalbilder ohne Zwischenbildberechnung." : orbitGamePreset == .details ? "Adaptive Schärfung mit automatischen Zwischenbildern." : "Automatische Zwischenbilder, ausgewogene Bildkorrektur.")
                    .font(.caption).foregroundStyle(.secondary)
                XboxChoiceRow(id: "orbit-default-output", title: "Bildausgabe",
                              options: StreamVideoOutput.allCases, label: \.label, selection: $videoOutput)
                shortcut("orbit-advanced-settings", "Erweitert", "Klassische Streaming-Optionen", "slider.horizontal.3") { go(.advanced) }
                shortcut("orbit-hardware-lab", "Hardware-Labor", "ML, Metal 4 und Xbox Link testen", "cpu") { go(.hardware) }
                shortcut("orbit-reset-simple", "Standard wiederherstellen", "Ausgewogen · Auto-Ausgabe · Standard-Netzwerk · Automatisch", "arrow.counterclockwise") {
                    orbitGamePreset = .balanced
                    orbitPerformanceMode = .defaultMode
                    videoOutput = .automatic
                    orbitLinkProfile = .standard
                }
            }.padding(.horizontal, 22).padding(.vertical, 12)
        }
    }

    private var hardwarePage: some View {
        PadScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Hardware-Kalibrierung").font(.title2.bold()).foregroundStyle(.white)
                Text("Nur außerhalb des Spiels. Lokale Messung; keine Daten werden hochgeladen. CleanVision Live nutzt CPU + Neural Engine (GPU ausgeschlossen); die tatsächliche Hardwarezuordnung ist noch zu messen.")
                    .font(.caption).foregroundStyle(.secondary)
                if testingHardware {
                    ProgressView("Hardware-Test läuft …")
                    shortcut("orbit-cancel-lab", "Abbrechen", "Stoppt nach dem aktuellen API-Aufruf", "xmark.circle") {
                        labWorker?.cancel(); neuralWorker?.cancel()
                    }
                } else {
                    shortcut("orbit-coreml-lab", "CleanVision · 128 × 128", "CPU / CPU+ANE / CPU+GPU / Alle", "brain.head.profile") { startCoreMLLab() }
                    shortcut("orbit-coreml-live-lab", "CleanVision · 640 × 360", "Live-Modell · echte Inferenzgröße", "waveform.path") { startCoreMLLab(live: true) }
                    Text("ORBIT Neural Hub R10").font(.headline).foregroundStyle(.white)
                    Text("Ausgewogen und Feindetails haben Laborkandidaten. Direkt verwendet kein neuronales Modell. Keines der R10-Modelle verändert das Live-Bild.")
                        .font(.caption).foregroundStyle(.secondary)
                    XboxChoiceRow(id: "orbit-r10-source", title: "R10-Testbild",
                                  detail: "Xbox-Bildpaar: zuvor eine Bewegungsprobe aufnehmen. Verbleibt im RAM und wird einmalig verbraucht.",
                                  options: [false, true], label: { $0 ? "Xbox-Bildpaar" : "Synthetisch" },
                                  selection: $neuralCapture)
                    ForEach(OrbitNeuralCandidate.allCases, id: \.self) { candidate in
                        let asset = candidate.compiledURL != nil
                        let measured = neuralTested.contains(candidate)
                        shortcut("orbit-r10-\(candidate.rawValue)", candidate.title,
                                 "\(candidate.profile) · \(asset ? "Gebündelt" : "Nicht verfügbar") · \(measured ? "Auf diesem Gerät gemessen" : "Noch nicht gemessen") · Live: inaktiv",
                                 "brain.head.profile") { startNeuralLab(candidate) }
                    }
                    XboxChoiceRow(id: "orbit-link-preset", title: "Xbox Link · Transporttest",
                                  caution: "Gilt erst beim nächsten Streamstart. Auflösung bleibt unverändert.",
                                  options: OrbitLinkProfile.allCases, label: \.label, selection: $orbitLinkProfile)
                    shortcut("orbit-lan-lab", "Xbox lokal prüfen", "Erreichbarkeit und Messverlauf", "wifi") { orbitLANLabOpen = true }
                    shortcut("orbit-motion-synthetic", "Motion · Referenztest", "Metal · bekannte Verschiebung", "viewfinder") { startMotionLab(useCapture: false) }
                    shortcut("orbit-motion-captured", "Motion · Xbox-Bildpaar (HUD-Schutz)", OrbitMotionCapture.shared.status(), "film") { startMotionLab(useCapture: true) }
                    shortcut("orbit-motion-clear", "Bildpaar löschen", "Nur flüchtiger Speicher", "trash") { OrbitMotionCapture.shared.clear(); motionReport = "Bildpaar gelöscht." }
                    shortcut("orbit-metal4-lab", "Metal 4 testen", "Ergebnisvergleich mit klassischem Metal", "cpu") {
                        guard !StreamSession.hasActive else { labReport = "Bitte zuerst den Stream beenden."; return }
                        guard ProcessInfo.processInfo.thermalState == .nominal || ProcessInfo.processInfo.thermalState == .fair,
                              !ProcessInfo.processInfo.isLowPowerModeEnabled else { labReport = "Temperatur oder Stromsparmodus: Test nicht gestartet."; return }
                        labReport = OrbitMetal4Lab.run()
                    }
                }
                if !neuralReport.isEmpty {
                    Text("Letzte R10-Messung").font(.headline).foregroundStyle(.white)
                    Text(neuralReport).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    ShareLink(item: neuralReport) { Label("R10-Messung teilen", systemImage: "square.and.arrow.up") }
                    if let neuralImage, let image = UIImage(data: neuralImage) {
                        Text("Links: bilinear · rechts: ArtCNN. Von oben: Ecke unten links, Bildmitte, Ecke oben rechts.")
                            .font(.caption).foregroundStyle(.secondary)
                        Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                            .accessibilityLabel("Vergleich der drei lokalen Xbox-Bildausschnitte. Links bilinear, rechts ArtCNN.")
                    }
                }
                if !motionReport.isEmpty {
                    Text("Motion-Labor").font(.headline).foregroundStyle(.white)
                    Text(motionReport).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    ShareLink(item: motionReport) { Label("Motion-Messung teilen", systemImage: "square.and.arrow.up") }
                }
                if !coreMLMessage.isEmpty { Text(coreMLMessage).font(.caption).foregroundStyle(accent) }
                if !coreMLReport.isEmpty {
                    Text("Letzter Core-ML-Test").font(.headline).foregroundStyle(.white)
                    Text(coreMLReport).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !labReport.isEmpty { Text(labReport).font(.caption).foregroundStyle(.secondary) }
                Text("Live-Schutz: CleanVision nur bei stabiler Leistung und mindestens 28/30 rechtzeitigen Modellergebnissen. Kein Wechsel der Stream-Auflösung.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(16)
        }
    }

    private func startNeuralLab(_ candidate: OrbitNeuralCandidate) {
        guard !testingHardware, !StreamSession.hasActive else { return }
        neuralTested.remove(candidate)
        neuralImage = nil
        let useCapture = neuralCapture
        let worker = Task.detached(priority: .utility) {
            await OrbitNeuralR10Lab.shared.run(candidate, useCapture: useCapture)
        }
        neuralWorker = worker
        Task { @MainActor in
            let result = await worker.value
            if worker.isCancelled {
                neuralReport = "R10-Test abgebrochen."
            } else {
                if result.completed { neuralTested.insert(candidate) }
                neuralReport = result.text
                neuralImage = result.comparison
            }
            neuralWorker = nil
            nav.resetFocus()
        }
    }

    private func startMotionLab(useCapture: Bool) {
        guard !testingHardware, !StreamSession.hasActive else { return }
        let worker = Task.detached(priority: .utility) { await OrbitMotionLab.run(useCapture: useCapture) }
        labWorker = worker
        Task { @MainActor in
            let result = await worker.value
            motionReport = worker.isCancelled ? "Test abgebrochen." : result
            labWorker = nil; nav.resetFocus()
        }
    }

    private func startCoreMLLab(live: Bool = false) {
        guard !testingHardware, !StreamSession.hasActive else { return }
        coreMLMessage = ""
        let worker = Task.detached(priority: .utility) { await OrbitCoreMLLab.run(live: live) }
        labWorker = worker
        Task { @MainActor in
            let result = await worker.value
            if worker.isCancelled { coreMLMessage = "Test abgebrochen." }
            else {
                coreMLReport = Date().formatted(date: .abbreviated, time: .shortened) + "\n" + result
                log("OrbitCoreML", result)
            }
            labWorker = nil
            nav.resetFocus()
        }
    }

    private var cloudPage: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Nativer Xbox-Client").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                PadButton(id: "orbit-xbox-web", corner: 10, scale: 1) {
                    openBrowser("https://www.xbox.com/play")
                } label: { _ in
                    Label("Im Browser öffnen", systemImage: "arrow.up.right.square")
                        .font(.caption.weight(.semibold)).foregroundStyle(accent)
                        .padding(10).background(panel, in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(.horizontal, 22)
            Text("Nicht jeder Konsolen-Cloud-Titel ist für diesen Client freigegeben. Der Katalog und der Spielstart werden vom Dienst bestätigt.")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
            accountGate { CloudLibraryView() }
        }
    }

    @ViewBuilder private func accountGate<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if auth.state == .signedIn { content() }
        else { PadScrollView { SignInView() } }
    }

    private func openBrowser(_ address: String) {
        guard let url = URL(string: address) else { return }
        openURL(url) { accepted in
            if !accepted { externalError = true }
        }
    }
}

// Only a confirmed native cloud video session qualifies; don't store speculative
// clicks, browser hand-offs, demo titles, or the unknown game on a home console.
struct OrbitRecent: Codable {
    static let key = "orbit.lastConfirmedCloud.v1"
    let account: String
    let target: StreamTarget

    @MainActor static func record(target: StreamTarget, auth: AuthManager) {
        guard target.kind == .cloud, auth.state == .signedIn, !auth.demo,
              let account = auth.gamertag, !account.isEmpty,
              let data = try? JSONEncoder().encode(Self(account: account, target: target)) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
#endif

/// Page header: big title, optional trailing controls.
struct PageHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title).font(.system(size: 30, weight: .bold)).foregroundStyle(.white)
            Spacer(minLength: 8)
            trailing()
        }
    }
}

/// Settings → Show log.
struct LogView: View {
    let onClose: () -> Void
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                XboxButton(id: "log-back", title: "Zurück", systemImage: "chevron.left", prominent: false, action: onClose)
                XboxButton(id: "log-reload", title: "Neu laden", systemImage: "arrow.clockwise", prominent: false) { lines = Log.shared.snapshot() }
                #if os(iOS)
                ShareLink(item: Log.shared.logFileURL) { Label("Share", systemImage: "square.and.arrow.up") }
                    .padding(.leading, 6)
                #else
                XboxButton(id: "log-reveal", title: "Im Finder anzeigen", systemImage: "folder", prominent: false) { Platform.reveal(Log.shared.logFileURL) }
                #endif
                Spacer()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                            Text(l).font(.system(.caption, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id(i)
                        }
                    }
                    .padding(10)
                }
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: Xbox.corner))
                .onAppear {
                    lines = Log.shared.snapshot()
                    DispatchQueue.main.async { proxy.scrollTo(lines.count - 1) }
                }
            }
        }
        .padding(20)
        .padScope("log", onBack: onClose)
    }
}


#if os(iOS)
@MainActor
private enum OrbitMetal4Lab {
    // Keep resources alive if an unverified driver stalls. No repeated submissions after timeout.
    private static var retained: [AnyObject] = []
    static func run() -> String {
        #if targetEnvironment(simulator)
        return "Nur auf einem echten iPhone verfügbar."
        #else
        guard #available(iOS 26.0, *) else { return "Metal 4 benötigt iOS 26 oder neuer." }
        guard retained.isEmpty else { return "GPU-Test nach Timeout gesperrt. App neu starten." }
        do { return try execute() } catch { return "GPU-Test: \(error.localizedDescription)" }
        #endif
    }
    #if !targetEnvironment(simulator)
    @available(iOS 26.0, *)
    private static func execute() throws -> String {
        let count = 4096
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4),
              let oldQueue = device.makeCommandQueue(), let queue = device.makeMTL4CommandQueue(),
              let allocator = device.makeCommandAllocator(), let buffer = device.makeCommandBuffer(),
              let a = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let b = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let event = device.makeSharedEvent(), let oldEvent = device.makeSharedEvent() else {
            return "Metal 4 oder Testressourcen nicht verfügbar."
        }
        // A signaled event alone is not proof of kernel output. Sentinel both destinations.
        let first = a.contents().bindMemory(to: Float.self, capacity: count)
        let second = b.contents().bindMemory(to: Float.self, capacity: count)
        for i in 0..<count { first[i] = .nan; second[i] = .nan }
        let library = try device.makeDefaultLibrary(bundle: .main)
        guard let function = library.makeFunction(name: "orbit_neural_probe") else { return "ML-Testkernel fehlt." }
        let pipeline = try device.makeComputePipelineState(function: function)
        let desc = MTL4ArgumentTableDescriptor()
        desc.maxBufferBindCount = 1
        let table = try device.makeArgumentTable(descriptor: desc)
        table.setAddress(b.gpuAddress, index: 0)
        let residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocation(b)
        residency.commit()
        let grid = MTLSize(width: count, height: 1, depth: 1)
        let group = MTLSize(width: min(pipeline.threadExecutionWidth, pipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
        guard let old = oldQueue.makeCommandBuffer(), let enc = old.makeComputeCommandEncoder() else { return "Metal-Referenz nicht verfügbar." }
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(a, offset: 0, index: 0)
        enc.dispatchThreads(grid, threadsPerThreadgroup: group)
        enc.endEncoding()
        old.encodeSignalEvent(oldEvent, value: 1)
        old.commit()
        guard oldEvent.wait(untilSignaledValue: 1, timeoutMS: 750) else {
            retained = [oldQueue, old, a, oldEvent, pipeline]
            return "Metal-Referenz: Timeout. Kein Stream verändert."
        }
        buffer.beginCommandBuffer(allocator: allocator)
        buffer.useResidencySet(residency)
        guard let enc4 = buffer.makeComputeCommandEncoder() else { buffer.endCommandBuffer(); return "Metal-4-Encoder nicht verfügbar." }
        enc4.setComputePipelineState(pipeline)
        enc4.setArgumentTable(table)
        enc4.dispatchThreads(threadsPerGrid: grid, threadsPerThreadgroup: group)
        enc4.endEncoding()
        buffer.endCommandBuffer()
        queue.commit([buffer], options: nil)
        queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: 750) else {
            retained = [queue, buffer, allocator, table, residency, b, event, pipeline]
            return "Metal 4: Timeout. Kein Stream verändert."
        }
        let lhs = a.contents().bindMemory(to: Float.self, capacity: count)
        let rhs = b.contents().bindMemory(to: Float.self, capacity: count)
        var error: Float = 0
        for i in 0..<count {
            guard lhs[i].isFinite, rhs[i].isFinite else { return "GPU-Test: ungültiges Ergebnis." }
            error = max(error, abs(lhs[i] - rhs[i]))
        }
        let report = error <= 0.00001 ? "Metal 4: 4096 ML-Werte stimmen mit Metal überein." : "Metal 4: abweichendes Ergebnis (\(error))."
        log("OrbitLab", report)
        return report
    }
    #endif
}
#endif

#if os(iOS)
/// Offline hardware experiment. Runs only from Settings, never in the render loop.
/// The 128x128 model predicts a raw luminance residual multiplied by 16.
private enum OrbitCoreMLLab {
    private static let encodedModel = "CAMSjAEKFQoEbHVtYRoNKgsKBQGAAYABEKCABFIZCghyZXNpZHVhbBoNKgsKBQGAAYABEKCABKIGVwpQT1JCSVQgQ2xlYW5WaXNpb24gQ05OIHYxLCByYXcgcmVzaWR1YWwgbXVsdGlwbGllZCBieSAxNiwgc3ludGhldGljIHRyYWluaW5nIG9ubHkSAzEuMKIfkwYKggMKBWNvbnYxEgRsdW1hGghmZWF0dXJlc6IG5wIICBABUAGiAQIDA/IBAgEBwgICAQGaAwCwBAHSBaMCCqACsAouPvsEkT4Z80u9Gv6hPo/wgr47vjg6cBt6vK4kcz6QZkU+mgp7vln9sz4EWZw+0nI2Puqy2z1/Js8+Q9JsvoKeqj72QYA+GFkfvrYCrj3IQx2+1h0gvaiiCr4+bmI+HLiGvrNbHb6QxMC9BX1avuw1PDwgobi+FzmTPizcnL7cv3E+HFwYPSX5Bb45S0I+64SsPSMAjz5xJao9inIIvtyeGjwXWYS9s+dIPiw8rT79rmA+WqQLPuk+Az/oNZk+IaeCPupSor6WXbG+2okZvk+TCb+YiX8+ymmMPrt9tD71qJs9OB7lPU/rez5KlLG+XMCYvOYz676M4ZG9tKpaPlj5pD3ZjVu+rL0jP4okPL5OmAK/wCUhPgAkHT+ermc92gUiCiAFH4k+WIlOvrtHqb72ooy+oHFNvh3cmT2AjjY9xNlqPgofCgRyZWx1EghmZWF0dXJlcxoIcG9zaXRpdmWSCAJSAArqAgoFY29udjISCHBvc2l0aXZlGghyZXNpZHVhbKIGywIIARAIUAGiAQIDA/IBAgEBwgICAQGaAwCwBAHSBaMCCqACcElPvQT6fb238VU9Jrs8vdfzFz4MI9y7s6wbPPYFoL2ikoK8VVmRPfhlOj1mDue9iFpVPlBWcT5rA0q+WFoovRzNAj4w57O9rCErvayJ6b0cOIq9aSvxPK/cfrz/Mq+95io1OzLepL2txMy94I/qvXr+ML0VQZm93xMYPobCxLyDvww825imvdUpWb1FGYy7XS3gPCl1tL1I2rW9tdOQPJxs8z0yiAU9fQiovY2+Jr5iFdi9EwThvr46v76nYdS+wvHqPCCZWL2Vdp690uaHPPkg0z0ZW8s+cFwfvmRFBb6oXde9ErwGvmIMHT1LmSU+8/X9PV1kAT6xdLM+Pr8KvqiO5jyzGkw+VhEnvZCuTz4hs2o+2Ze9vnAYeb0tUUc92gUGCgSBkQc8"
    private static let probe: [(Int, Int, Float)] = [(0, 0, 0.120994613), (1, 3, 0.045838043), (7, 19, 0.071688108), (31, 31, -0.098281786), (49, 13, 0.086324252), (63, 63, -0.136965737), (77, 92, -0.019819044), (100, 7, 0.086129978), (126, 126, -1.050281525), (127, 127, -0.089525335)]
    private static let liveEncodedModel = "CAMSmQEKFQoEbHVtYRoNKgsKBQHoAoAFEKCABFIZCghyZXNpZHVhbBoNKgsKBQHoAoAFEKCABKIGZApdT1JCSVQgQ2xlYW5WaXNpb24gTGl2ZSBDTk4gdjEgNjQweDM2MCwgcmF3IHJlc2lkdWFsIG11bHRpcGxpZWQgYnkgMTYsIHN5bnRoZXRpYyB0cmFpbmluZyBvbmx5EgMxLjCiH5MGCoIDCgVjb252MRIEbHVtYRoIZmVhdHVyZXOiBucCCAgQAVABogECAwPyAQIBAcICAgEBmgMAsAQB0gWjAgqgArAKLj77BJE+GfNLvRr+oT6P8IK+O744OnAberyuJHM+kGZFPpoKe75Z/bM+BFmcPtJyNj7qsts9fybPPkPSbL6Cnqo+9kGAPhhZH762Aq49yEMdvtYdIL2oogq+Pm5iPhy4hr6zWx2+kMTAvQV9Wr7sNTw8IKG4vhc5kz4s3Jy+3L9xPhxcGD0l+QW+OUtCPuuErD0jAI8+cSWqPYpyCL7cnho8F1mEvbPnSD4sPK0+/a5gPlqkCz7pPgM/6DWZPiGngj7qUqK+ll2xvtqJGb5Pkwm/mIl/PsppjD67fbQ+9aibPTge5T1P63s+SpSxvlzAmLzmM+u+jOGRvbSqWj5Y+aQ92Y1bvqy9Iz+KJDy+TpgCv8AlIT4AJB0/nq5nPdoFIgogBR+JPliJTr67R6m+9qKMvqBxTb4d3Jk9gI42PcTZaj4KHwoEcmVsdRIIZmVhdHVyZXMaCHBvc2l0aXZlkggCUgAK6gIKBWNvbnYyEghwb3NpdGl2ZRoIcmVzaWR1YWyiBssCCAEQCFABogECAwPyAQIBAcICAgEBmgMAsAQB0gWjAgqgAnBJT70E+n29t/FVPSa7PL3X8xc+DCPcu7OsGzz2BaC9opKCvFVZkT34ZTo9Zg7nvYhaVT5QVnE+awNKvlhaKL0czQI+MOezvawhK72siem9HDiKvWkr8Tyv3H68/zKvveYqNTsy3qS9rcTMveCP6r16/jC9FUGZvd8TGD6GwsS8g78MPNuYpr3VKVm9RRmMu10t4DwpdbS9SNq1vbXTkDycbPM9MogFPX0IqL2Nvia+YhXYvRME4b6+Or++p2HUvsLx6jwgmVi9lXaevdLmhzz5INM9GVvLPnBcH75kRQW+qF3XvRK8Br5iDB09S5klPvP1/T1dZAE+sXSzPj6/Cr6ojuY8sxpMPlYRJ72Qrk8+IbNqPtmXvb5wGHm9LVFHPdoFBgoEgZEHPA=="
    private static let liveProbe: [(Int, Int, Float)] = [(0, 0, 0.120994613), (1, 3, 0.045838043), (7, 19, 0.071688108), (31, 31, -0.098281786), (49, 13, 0.086324252), (63, 63, -0.136965737), (77, 92, -0.019819044), (100, 7, 0.086129978), (180, 320, -1.022739172), (358, 638, 1.959194541), (359, 639, 0.186666876)]
    private static let side = 128
    private static let revision = "CleanVision CNN v1"

    private static func checkEnvironment() throws {
        try Task.checkCancellation()
        let info = ProcessInfo.processInfo
        guard info.thermalState == .nominal || info.thermalState == .fair,
              !info.isLowPowerModeEnabled else { throw LabError.pressure }
    }

    private enum LabError: LocalizedError {
        case pressure, model, invalidOutput, referenceMismatch
        var errorDescription: String? {
            switch self {
            case .pressure: "Abgebrochen: Temperatur oder Stromsparmodus."
            case .model: "Modell konnte nicht gelesen werden."
            case .invalidOutput: "Ungültige Modell-Ausgabe."
            case .referenceMismatch: "CPU-Ausgabe stimmt nicht mit der Trainingsreferenz überein."
            }
        }
    }

    private static func values(_ provider: MLFeatureProvider, width: Int, height: Int) throws -> [Float] {
        guard let a = provider.featureValue(for: "residual")?.multiArrayValue,
              a.shape.map(\.intValue) == [1, height, width] else { throw LabError.invalidOutput }
        var result = [Float](); result.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let value = a[[0, NSNumber(value: y), NSNumber(value: x)]].floatValue
                guard value.isFinite else { throw LabError.invalidOutput }
                result.append(value)
            }
        }
        return result
    }

    private static func preferredDevices(_ url: URL, _ config: MLModelConfiguration) async -> String {
        guard let plan = try? await MLComputePlan.load(contentsOf: url, configuration: config),
              case .neuralNetwork(let network) = plan.modelStructure else { return "Compute-Plan nicht verfügbar" }
        let labels = network.layers.map { layer -> String in
            guard let usage = plan.deviceUsage(for: layer) else { return "?" }
            switch usage.preferred {
            case .cpu: return "CPU"
            case .gpu: return "GPU"
            case .neuralEngine: return "ANE"
            @unknown default: return "?"
            }
        }
        return "Plan: " + labels.joined(separator: "/")
    }

    static func run(live: Bool = false) async -> String {
        #if targetEnvironment(simulator)
        return "Core-ML-Hardwarevergleich nur auf einem echten iPhone."
        #else
        do {
            try checkEnvironment()
            let width = live ? 640 : side, height = live ? 360 : side
            let expected = live ? liveProbe : probe
            guard let bytes = Data(base64Encoded: live ? liveEncodedModel : encodedModel) else { throw LabError.model }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let modelURL = folder.appendingPathComponent("OrbitCleanVision.mlmodel")
            try bytes.write(to: modelURL, options: .atomic)
            let compiled = try await MLModel.compileModel(at: modelURL)
            defer { try? FileManager.default.removeItem(at: compiled) }
            let input = try MLMultiArray(shape: [1, NSNumber(value: height), NSNumber(value: width)], dataType: .float32)
            for y in 0..<height { for x in 0..<width {
                input[[0, NSNumber(value: y), NSNumber(value: x)]] = NSNumber(value: Float((x * 17 + y * 13 + (x * y) % 31) % 251) / 250)
            } }
            let provider = try MLDictionaryFeatureProvider(dictionary: ["luma": MLFeatureValue(multiArray: input)])
            let modes: [(String, MLComputeUnits)] = [("CPU", .cpuOnly), ("CPU + ANE", .cpuAndNeuralEngine), ("CPU + GPU", .cpuAndGPU), ("Alle", .all)]
            var baseline: [Float]?
            var lines = ["\(revision) · \(width) × \(height) · 153 Gewichte/Bias", ProcessInfo.processInfo.operatingSystemVersionString]
            for (name, units) in modes {
                try checkEnvironment()
                do {
                    let config = MLModelConfiguration(); config.computeUnits = units
                    let model = try MLModel(contentsOf: compiled, configuration: config)
                    for _ in 0..<3 { try checkEnvironment(); _ = try await model.prediction(from: provider) }
                    let features = try await model.prediction(from: provider)
                    let output = try values(features, width: width, height: height)
                    if let reference = baseline {
                        let error = zip(reference, output).map { abs($0.0 - $0.1) }.max() ?? .infinity
                        guard error <= 0.025 else { lines.append("\(name): Abweichung \(error), verworfen"); continue }
                    } else {
                        let error = expected.map { abs(output[$0.0 * width + $0.1] - $0.2) }.max() ?? .infinity
                        guard error <= 0.002 else { throw LabError.referenceMismatch }
                        baseline = output
                    }
                    var times = [Double]()
                    for _ in 0..<20 {
                        try checkEnvironment()
                        let t = ProcessInfo.processInfo.systemUptime
                        _ = try await model.prediction(from: provider)
                        times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
                    }
                    times.sort()
                    let p50 = (times[9] + times[10]) / 2
                    let p95 = times[18]
                    let plan = await preferredDevices(compiled, config)
                    try checkEnvironment()
                    lines.append(String(format: "%@: p50 %.2f ms · p95 %.2f ms · %@", name, p50, p95, plan))
                } catch {
                    try checkEnvironment()
                    // No comparison or successful calibration without the training reference.
                    if baseline == nil { throw error }
                    lines.append("\(name): \(error.localizedDescription)")
                }
            }
            lines.append("Nur Modellinferenz, ohne Videotransfer. Plan = bevorzugte Zuordnung, kein Auslastungsnachweis. Kein vollständiger 1080p-Live-Pipeline-Benchmark.")
            return lines.joined(separator: "\n")
        } catch { return "Core ML: \(error.localizedDescription)" }
        #endif
    }
}
#endif

#if os(iOS)
@MainActor
private final class OrbitLANProbe: ObservableObject {
    @Published private(set) var status = "Xbox-IP eingeben. Nur eine gezielte lokale Statusabfrage."
    @Published private(set) var busy = false
    private var connection: NWConnection?
    private var timeout: Task<Void, Never>?
    private var generation = UUID()
    private var sent = false
    func cancel() {
        generation = UUID(); timeout?.cancel(); timeout = nil
        connection?.cancel(); connection = nil; busy = false; sent = false
    }
    func start(_ input: String) {
        cancel()
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OrbitLinkRoute.privateIPv4(address), let ip = IPv4Address(address) else { status = "Nur private IPv4-Adresse deiner Xbox eingeben."; return }
        let params = NWParameters.udp
        params.requiredInterfaceType = .wifi
        let c = NWConnection(host: .ipv4(ip), port: NWEndpoint.Port(rawValue: 5050)!, using: params)
        let ticket = generation
        connection = c; busy = true; status = "Warte auf lokale SmartGlass-Antwort …"
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                switch state {
                case .ready: self.send(ticket)
                case .failed: self.finish(ticket, "Verbindung nicht möglich. WLAN und iOS-Lokalnetzfreigabe prüfen.")
                default: break
                }
            }
        }
        c.start(queue: .main)
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            self?.finish(ticket, "Keine Antwort in 4 s. Xbox eingeschaltet, IP korrekt, gleiches WLAN und Lokalnetzfreigabe prüfen. Kein Beweis für Offline-Status.")
        }
    }
    private func send(_ ticket: UUID) {
        guard !sent, let c = connection, generation == ticket else { return }
        sent = true
        let started = ProcessInfo.processInfo.systemUptime
        c.send(content: OrbitDiscovery.request, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                if error != nil { self.finish(ticket, "Statusabfrage konnte nicht gesendet werden."); return }
                self.receive(ticket, started: started)
            }
        })
    }
    private func receive(_ ticket: UUID, started: Double) {
        connection?.receiveMessage { [weak self] data, _, _, error in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                if error != nil { self.finish(ticket, "Empfangsfehler."); return }
                guard let data, let reply = OrbitDiscovery.parse(data) else { self.finish(ticket, "Antwort erhalten, aber kein unterstütztes SmartGlass-Format."); return }
                let ms = (ProcessInfo.processInfo.systemUptime-started)*1000
                self.finish(ticket, String(format: "%@ antwortet auf SmartGlass · %.1f ms Antwortzeit. Identität nicht authentifiziert; kein Stream-RTT.", reply.name, ms))
            }
        }
    }
    private func finish(_ ticket: UUID, _ message: String) {
        guard generation == ticket else { return }; cancel(); status = message
    }
}

@MainActor
private struct OrbitLANLab: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var probe = OrbitLANProbe()
    @State private var address = ""
    @State private var route: OrbitLinkRoute = .localHosts
    @AppStorage(OrbitCalibrationStore.key) private var history = Data()
    @State private var confirmClear = false
    var body: some View {
        NavigationStack {
            Form {
                Section("Xbox im Heimnetz") {
                    Text("IP auf der Xbox unter Einstellungen → Allgemein → Netzwerkeinstellungen → Erweiterte Einstellungen ablesen. Xbox eingeschaltet lassen.")
                        .font(.caption)
                    TextField("Private IPv4-Adresse", text: $address)
                        .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button(probe.busy ? "Abfrage läuft …" : "Xbox lokal abfragen") { probe.start(address) }.disabled(probe.busy)
                    Text(probe.status).font(.caption)
                }
                Section("Gespeicherte Netzwerkvergleiche") {
                    Picker("Route", selection: $route) {
                        Text("Private Host-Route").tag(OrbitLinkRoute.localHosts)
                        Text("Direkte ICE-Route").tag(OrbitLinkRoute.direct)
                        Text("Relay").tag(OrbitLinkRoute.relay)
                    }
                    Text(OrbitCalibrationStore.summary(OrbitCalibrationStore.decode(history), route: route)).font(.caption.monospaced())
                    Text("Im GTA-Diagnosemenü nach mindestens 20 s Full-HD-Spielzeit eine Messung pro Sitzung speichern. Gleiche Konsole, Szene, Bildprofil und Ausgabe für alle Tests verwenden. Decoder-FPS sind keine echten Spiel-FPS.").font(.caption)
                    Button("Messhistorie löschen", role: .destructive) { confirmClear = true }.disabled(history.isEmpty)
                }
            }
            .navigationTitle("Xbox Link · Labor")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
            .confirmationDialog("Alle lokalen Messungen löschen?", isPresented: $confirmClear) {
                Button("Löschen", role: .destructive) { history = Data() }
            }
        }
        .onDisappear { probe.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { probe.cancel() } }
    }
}
#endif

#if os(iOS)
/// Independent Metal implementation; no assumption that a synthetic midpoint is suitable for live presentation.
private enum OrbitMotionLab {
    static let width=320, height=180
    static let cols=40, rows=23
    private static let timeoutLock=NSLock()
    private static var timedOut=false
    private static func checkDriver() throws {
        timeoutLock.lock(); defer { timeoutLock.unlock() }; if timedOut { throw Fault.timeout }
    }
    private static func tripDriver() { timeoutLock.lock(); timedOut=true; timeoutLock.unlock() }
    enum Fault: Error { case unavailable, allocation, capture, gpu, pressure, timeout }
    static func check() throws {
        try Task.checkCancellation()
        let info=ProcessInfo.processInfo
        guard info.thermalState == .nominal || info.thermalState == .fair, !info.isLowPowerModeEnabled else { throw Fault.pressure }
    }
    static func pattern(x: Int,y: Int) -> UInt8 {
        // Deterministic textured input with enough distinct features for exact translation.
        let n=(x*73+y*151+x*y*19) & 255
        return UInt8(32+n*3/4)
    }
    static func image(dx: Int,dy: Int) -> [UInt8] {
        (0..<height).flatMap { y in (0..<width).map { x in pattern(x:max(0,x-dx),y:max(0,y-dy)) } }
    }
    static func luma(_ pb: CVPixelBuffer) throws -> [UInt8] {
        guard CVPixelBufferLockBaseAddress(pb,.readOnly)==kCVReturnSuccess else { throw Fault.capture }
        defer { CVPixelBufferUnlockBaseAddress(pb,.readOnly) }
        guard CVPixelBufferGetWidthOfPlane(pb,0)==1920, CVPixelBufferGetHeightOfPlane(pb,0)==1080,
              let base=CVPixelBufferGetBaseAddressOfPlane(pb,0) else { throw Fault.capture }
        let stride=CVPixelBufferGetBytesPerRowOfPlane(pb,0)
        guard stride>=1920 else { throw Fault.capture }
        let ptr=base.assumingMemoryBound(to:UInt8.self)
        let limited=CVPixelBufferGetPixelFormatType(pb)==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var out=[UInt8](repeating:0,count:width*height)
        for y in 0..<height { for x in 0..<width {
            var sum=0
            for yy in 0..<6 { for xx in 0..<6 { sum += Int(ptr[(y*6+yy)*stride+x*6+xx]) } }
            let v=Float(sum)/36
            out[y*width+x]=UInt8(clamping:Int((limited ? (v-16)*255/219 : v).rounded()))
        }}
        return out
    }
    // Use one GPU batch at a time; no queued work after a timeout. Completion owns all encoded resources.
    private final class Engine {
        let queue: MTLCommandQueue, match: MTLComputePipelineState, middle: MTLComputePipelineState
        let a: MTLTexture, b: MTLTexture, output: MTLTexture, f: MTLBuffer, r: MTLBuffer
        init() throws {
            guard let d=MTLCreateSystemDefaultDevice(), let q=d.makeCommandQueue(),
                  let lib=try? d.makeDefaultLibrary(bundle:.main), let m=lib.makeFunction(name:"orbit_motion_match"),
                  let p=lib.makeFunction(name:"orbit_motion_midpoint") else { throw Fault.unavailable }
            queue=q; match=try d.makeComputePipelineState(function:m); middle=try d.makeComputePipelineState(function:p)
            let td=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:width,height:height,mipmapped:false)
            td.storageMode = .shared; td.usage=[.shaderRead,.shaderWrite]
            guard let a=d.makeTexture(descriptor:td),let b=d.makeTexture(descriptor:td),let out=d.makeTexture(descriptor:td),
                  let f=d.makeBuffer(length:cols*rows*MemoryLayout<SIMD4<Float>>.stride,options:.storageModeShared),
                  let r=d.makeBuffer(length:cols*rows*MemoryLayout<SIMD4<Float>>.stride,options:.storageModeShared) else { throw Fault.allocation }
            self.a=a;self.b=b;output=out;self.f=f;self.r=r
        }
        func load(_ x: [UInt8],_ y: [UInt8]) {
            let region=MTLRegionMake2D(0,0,width,height)
            x.withUnsafeBytes { a.replace(region:region,mipmapLevel:0,withBytes:$0.baseAddress!,bytesPerRow:width) }
            y.withUnsafeBytes { b.replace(region:region,mipmapLevel:0,withBytes:$0.baseAddress!,bytesPerRow:width) }
        }
        func run(protectHUD: Bool) throws -> (gpu:Double,wall:Double) {
            try check()
            let start=ProcessInfo.processInfo.systemUptime
            guard let cmd=queue.makeCommandBuffer() else { throw Fault.gpu }
            for (x,y,v) in [(a,b,f),(b,a,r)] {
                guard let e=cmd.makeComputeCommandEncoder() else { throw Fault.gpu }
                e.setComputePipelineState(match);e.setTexture(x,index:0);e.setTexture(y,index:1);e.setBuffer(v,offset:0,index:0)
                e.dispatchThreads(MTLSize(width:cols,height:rows,depth:1),threadsPerThreadgroup:MTLSize(width:8,height:4,depth:1));e.endEncoding()
            }
            guard let e=cmd.makeComputeCommandEncoder() else { throw Fault.gpu }
            e.setComputePipelineState(middle);e.setTexture(a,index:0);e.setTexture(b,index:1);e.setTexture(output,index:2)
            e.setBuffer(f,offset:0,index:0);e.setBuffer(r,offset:0,index:1)
            var hud: UInt32 = protectHUD ? 1 : 0
            e.setBytes(&hud,length:MemoryLayout<UInt32>.stride,index:2)
            e.dispatchThreads(MTLSize(width:width,height:height,depth:1),threadsPerThreadgroup:MTLSize(width:8,height:8,depth:1));e.endEncoding()
            let done=DispatchSemaphore(value:0)
            cmd.addCompletedHandler { [self] _ in withExtendedLifetime(self) { done.signal() } }
            cmd.commit()
            guard done.wait(timeout:.now()+2) == .success else { tripDriver(); throw Fault.timeout }
            guard cmd.status == .completed else { throw Fault.gpu }
            let gpu=(cmd.gpuEndTime-cmd.gpuStartTime)*1000
            guard gpu.isFinite,gpu>0 else { throw Fault.gpu }
            return (gpu,(ProcessInfo.processInfo.systemUptime-start)*1000)
        }
        func vectors() -> [SIMD4<Float>] {
            Array(UnsafeBufferPointer(start:f.contents().assumingMemoryBound(to:SIMD4<Float>.self),count:cols*rows))
        }
        func pixels() -> [UInt8] {
            var x=[UInt8](repeating:0,count:width*height)
            x.withUnsafeMutableBytes { output.getBytes($0.baseAddress!,bytesPerRow:width,from:MTLRegionMake2D(0,0,width,height),mipmapLevel:0) }
            return x
        }
    }
    static func run(useCapture: Bool) async -> String {
        #if targetEnvironment(simulator)
        return "Bewegungsanalyse nur auf echter Metal-Hardware testen."
        #else
        do {
            try check(); try checkDriver()
            let pair=useCapture ? OrbitMotionCapture.shared.take() : nil
            if useCapture && pair==nil { return "Kein frisches Bildpaar. Im GTA-Menü aufnehmen, dann Stream beenden." }
            let engine=try Engine()
            let a=try pair.map { try luma($0.a) } ?? image(dx:0,dy:0)
            let b=try pair.map { try luma($0.b) } ?? image(dx:4,dy:2)
            engine.load(a,b)
            _=try engine.run(protectHUD:useCapture) // warm-up excluded
            var gpu=[Double](),wall=[Double]()
            for _ in 0..<20 { let t=try engine.run(protectHUD:useCapture);gpu.append(t.gpu);wall.append(t.wall) }
            gpu.sort();wall.sort()
            let vectors=engine.vectors(), valid=vectors.filter { $0.z>0 }
            var lines=["Orbit Motion v2 · 320×180 · ±6 px Suchradius · 8×8 Blöcke",
                       String(format:"GPU p50 %.2f / p95 %.2f ms · CPU→fertig p95 %.2f ms",(gpu[9]+gpu[10])/2,gpu[18],wall[18]),
                       String(format:"Eindeutige Vorwärtsvektoren: %d/%d (%.1f %%)",valid.count,vectors.count,100*Double(valid.count)/Double(vectors.count))]
            if let pair {
                lines.append(String(format:"Echtes Bildpaar: %.1f ms. Kein Ground Truth; keine Qualitätsaussage.",Double(pair.ticks)/90))
                let pixels=engine.pixels()
                var protected=0, changed=0
                for y in 0..<height { for x in 0..<width {
                    let u=(Double(x)+0.5)/Double(width), v=(Double(y)+0.5)/Double(height)
                    if (u<0.30 && v>0.70) || (u>0.70 && v<0.23) || (u<0.30 && v<0.20) || (u>0.72 && v>0.77) {
                        protected+=1; if pixels[y*width+x] != b[y*width+x] { changed+=1 }
                    }
                }}
                lines.append("HUD-Eckzonen: \(protected) Pixel geprüft, \(changed) verändert. " + (changed==0 ? "Kopierschutz OK." : "Schutztest fehlgeschlagen."))
                lines.append("Feste Eckzonen, keine echte HUD-Erkennung; ausschließlich Labortest.")
            }
            else {
                let correct=valid.filter { abs($0.x-4)<0.1 && abs($0.y-2)<0.1 }.count
                let pixels=engine.pixels(), truth=image(dx:2,dy:1)
                var mse=0.0,base=0.0,n=0.0
                for y in 16..<height-16 { for x in 16..<width-16 {
                    let i=y*width+x;let d=Double(Int(pixels[i])-Int(truth[i])), e=Double(Int(b[i])-Int(truth[i]));mse+=d*d;base+=e*e;n+=1
                }}
                lines.append(String(format:"Bekannte Verschiebung: %d/%d gültige Vektoren korrekt. MSE %.1f vs. Original %.1f",correct,valid.count,mse/n,base/n))
                lines.append(correct>=600 && mse<base*0.5 ? "Synthetischer GPU-Test bestanden." : "GPU-Test nicht bestanden; keine Live-Freigabe.")
            }
            lines.append("Nur Luminanz und Labormaße. Kein Live-Framegen, keine Änderung der Stream-Auflösung.")
            return lines.joined(separator:"\n")
        } catch { return "Motion-Labor abgebrochen: \(error). Bei GPU-Timeout App neu starten." }
        #endif
    }
}
#endif

#if os(iOS)
/// The registry selects candidates to measure, not models to enable. There is intentionally no
/// renderer call into R10 until representative game quality, deadline, and hardware traces qualify.
private enum OrbitNeuralCandidate: String, CaseIterable, Hashable, Sendable {
    case c4f16 = "ArtCNN_C4F16"
    case c4f16DS = "ArtCNN_C4F16_DS"
    case c4f32 = "ArtCNN_C4F32"

    var title: String {
        switch self {
        case .c4f16: "ArtCNN C4F16"
        case .c4f16DS: "ArtCNN C4F16 DS"
        case .c4f32: "ArtCNN C4F32"
        }
    }

    var profile: String {
        switch self {
        case .c4f16: "Kandidat für Ausgewogen"
        case .c4f16DS: "Kandidat für Feindetails"
        case .c4f32: "Nur Hardware-Labor"
        }
    }

    static func candidate(for preset: OrbitGamePreset) -> Self? {
        switch preset {
        case .balanced: .c4f16
        case .details: .c4f16DS
        case .direct: nil
        }
    }

    var compiledURL: URL? {
        Bundle.main.url(forResource: rawValue, withExtension: "mlmodelc", subdirectory: "OrbitNeural")
    }
}

/// Serial across scenes and across model choices. Re-entrancy is guarded over every async prediction.
private actor OrbitNeuralR10Lab {
    static let shared = OrbitNeuralR10Lab()
    private static let trace = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "app.igreenlight.turbo", category: "OrbitNeuralR10")
    private var running = false

    struct Report: Sendable {
        let completed: Bool
        let text: String
        var comparison: Data? = nil
    }

    private enum LabError: LocalizedError {
        case streaming, pressure, contract, nonFinite, deadline, noCapture, image
        var errorDescription: String? {
            switch self {
            case .streaming: "Laufender Stream: Offline-Test gestoppt."
            case .pressure: "Temperatur oder Stromsparmodus: Offline-Test gestoppt."
            case .contract: "Unerwarteter Modelleingang oder -ausgang. Test abgebrochen."
            case .nonFinite: "Die Ausgabe enthält ungültige Werte."
            case .deadline: "Die Inferenz hat das Zeitlimit der Labormessung überschritten."
            case .noCapture: "Kein gültiges Xbox-Bildpaar im RAM. Erst im Stream unter Erweitert eine Bewegungsprobe aufnehmen."
            case .image: "Das lokale Vergleichsbild konnte nicht erstellt werden."
            }
        }
    }

    private func checkEnvironment() async throws {
        try Task.checkCancellation()
        if await MainActor.run(body: { StreamSession.hasActive }) { throw LabError.streaming }
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled, info.thermalState == .nominal || info.thermalState == .fair else {
            throw LabError.pressure
        }
    }

    private func planDescription(url: URL, configuration: MLModelConfiguration) async -> String {
        guard let plan = try? await MLComputePlan.load(contentsOf: url, configuration: configuration),
              case .program(let program) = plan.modelStructure,
              let function = program.functions["main"]
        else { return "Core-ML-Plan nicht verfügbar; tatsächliche Ausführung nicht nachgewiesen." }
        var cpu = 0, ane = 0, gpu = 0, unknown = 0
        for operation in function.block.operations {
            guard let usage = plan.deviceUsage(for: operation) else { unknown += 1; continue }
            switch usage.preferred {
            case .cpu: cpu += 1
            case .neuralEngine: ane += 1
            case .gpu: gpu += 1
            @unknown default: unknown += 1
            }
        }
        return "Core-ML-Plan (bevorzugte Geräte, oberste Operationen): ANE \(ane), CPU \(cpu), GPU \(gpu), unbekannt \(unknown). Kein Laufzeitnachweis."
    }

    private func prediction(_ model: MLModel, from provider: MLFeatureProvider, traced: Bool) async throws -> MLFeatureProvider {
        let id = OSSignpostID(log: Self.trace)
        if traced { os_signpost(.begin, log: Self.trace, name: "R10-Prediction", signpostID: id) }
        defer {
            if traced { os_signpost(.end, log: Self.trace, name: "R10-Prediction", signpostID: id) }
        }
        return try await model.prediction(from: provider)
    }

    private func provider(_ luma: [Float]) throws -> MLDictionaryFeatureProvider {
        let input = try MLMultiArray(shape: [1, 1, 128, 128], dataType: .float32)
        for y in 0..<128 {
            for x in 0..<128 {
                input[[0, 0, NSNumber(value: y), NSNumber(value: x)]] = NSNumber(value: luma[y * 128 + x])
            }
        }
        return try MLDictionaryFeatureProvider(dictionary: ["luma": MLFeatureValue(multiArray: input)])
    }

    private func values(_ result: MLFeatureProvider) throws -> [Float] {
        guard let output = result.featureValue(for: "upscaled")?.multiArrayValue,
              output.shape.map(\.intValue) == [1, 1, 256, 256] else { throw LabError.contract }
        var values: [Float] = []
        values.reserveCapacity(256 * 256)
        for y in 0..<256 {
            if y % 32 == 0 { try Task.checkCancellation() }
            for x in 0..<256 {
                let v = output[[0, 0, NSNumber(value: y), NSNumber(value: x)]].floatValue
                guard v.isFinite else { throw LabError.nonFinite }
                values.append(v)
            }
        }
        return values
    }

    private func capturedCrops() throws -> [[Float]] {
        guard let pair = OrbitMotionCapture.shared.take() else { throw LabError.noCapture }
        let pixel = pair.b
        let fmt = CVPixelBufferGetPixelFormatType(pixel)
        guard (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
               fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
              CVPixelBufferGetPlaneCount(pixel) >= 1,
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess
        else { throw LabError.noCapture }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddressOfPlane(pixel, 0) else { throw LabError.noCapture }
        let width = CVPixelBufferGetWidthOfPlane(pixel, 0), height = CVPixelBufferGetHeightOfPlane(pixel, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
        guard width >= 128, height >= 128, stride >= width else { throw LabError.noCapture }
        let bytes = raw.assumingMemoryBound(to: UInt8.self)
        let full = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let locations: [(Double, Double)] = [(0.12, 0.87), (0.50, 0.50), (0.87, 0.13)]
        return locations.map { fx, fy in
            let x0 = min(width - 128, max(0, Int(Double(width) * fx) - 64))
            let y0 = min(height - 128, max(0, Int(Double(height) * fy) - 64))
            var crop: [Float] = []
            crop.reserveCapacity(128 * 128)
            for y in y0..<y0 + 128 {
                for x in x0..<x0 + 128 {
                    let v = Float(bytes[y * stride + x])
                    crop.append(full ? v / 255 : min(1, max(0, (v - 16) / 219)))
                }
            }
            return crop
        }
    }

    private func comparisonPNG(_ crops: [[Float]], outputs: [[Float]]) throws -> Data {
        guard crops.count == 3, outputs.count == 3 else { throw LabError.image }
        let gutter = 4, side = 256, width = 516, height = 776
        var pixels = [UInt8](repeating: 22, count: width * height)
        for i in 0..<3 {
            let crop = crops[i], output = outputs[i]
            for y in 0..<side {
                if y % 32 == 0 { try Task.checkCancellation() }
                let sy = min(127, max(0, (Float(y) + 0.5) * 0.5 - 0.5))
                let y0 = Int(sy), y1 = min(127, y0 + 1), dy = sy - Float(y0)
                for x in 0..<side {
                    let sx = min(127, max(0, (Float(x) + 0.5) * 0.5 - 0.5))
                    let x0 = Int(sx), x1 = min(127, x0 + 1), dx = sx - Float(x0)
                    let a = crop[y0 * 128 + x0] * (1 - dx) + crop[y0 * 128 + x1] * dx
                    let b = crop[y1 * 128 + x0] * (1 - dx) + crop[y1 * 128 + x1] * dx
                    let start = (i * (side + gutter) + y) * width + x
                    pixels[start] = UInt8((min(1, max(0, a * (1 - dy) + b * dy)) * 255).rounded())
                    pixels[start + side + gutter] = UInt8((min(1, max(0, output[y * side + x])) * 255).rounded())
                }
            }
        }
        let encoded = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithData(encoded as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { throw LabError.image }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw LabError.image }
        return encoded as Data
    }

    func run(_ candidate: OrbitNeuralCandidate, useCapture: Bool) async -> Report {
        #if targetEnvironment(simulator)
        return Report(completed: false, text: "Simulator: kein Hardwaretest. Für ANE und Laufzeit auf dem iPhone messen.")
        #else
        guard !running else { return Report(completed: false, text: "Ein R10-Modell wird bereits geprüft.") }
        guard let url = candidate.compiledURL else {
            return Report(completed: false, text: "\(candidate.title) ist nicht in diesem Build gebündelt.")
        }
        running = true
        defer { running = false }
        do {
            try await checkEnvironment()
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            let modelStart = ProcessInfo.processInfo.systemUptime
            let model = try MLModel(contentsOf: url, configuration: configuration)
            let loadMS = (ProcessInfo.processInfo.systemUptime - modelStart) * 1000
            let inputShape = [1, 1, 128, 128]
            let outputShape = [1, 1, 256, 256]
            guard let inputDescription = model.modelDescription.inputDescriptionsByName["luma"]?.multiArrayConstraint,
                  inputDescription.shape.map(\.intValue) == inputShape,
                  inputDescription.dataType == .float32,
                  let outputDescription = model.modelDescription.outputDescriptionsByName["upscaled"]?.multiArrayConstraint,
                  outputDescription.shape.map(\.intValue) == outputShape,
                  outputDescription.dataType == .float32
            else { throw LabError.contract }

            // Gradient, hard edges and a deterministic micro-pattern. This is input validation,
            // not GTA footage and not evidence that the image looks better in a real stream.
            let crops = useCapture ? try capturedCrops() : nil
            let synthetic: [Float] = (0..<(128 * 128)).map { index in
                let x = index % 128, y = index / 128
                let step: Float = x < 64 ? 0.17 : 0.61
                let gradient = Float(y) * (0.15 / 127)
                let detail: Float = (x + y) % 7 == 0 ? 0.03 : 0
                return step + gradient + detail
            }
            let frame = try provider(crops?[1] ?? synthetic)
            for index in 0..<3 {
                try await checkEnvironment()
                let result = try await prediction(model, from: frame, traced: false)
                if index == 0 { _ = try values(result) }
            }
            var milliseconds: [Double] = []
            let benchmarkStart = ProcessInfo.processInfo.systemUptime
            for _ in 0..<20 {
                try await checkEnvironment()
                let before = ProcessInfo.processInfo.systemUptime
                guard before - benchmarkStart < 15 else { throw LabError.deadline }
                let result = try await prediction(model, from: frame, traced: true)
                let elapsed = (ProcessInfo.processInfo.systemUptime - before) * 1000
                try await checkEnvironment()
                guard elapsed < 2000, result.featureValue(for: "upscaled") != nil else { throw LabError.deadline }
                milliseconds.append(elapsed)
            }
            milliseconds.sort()
            let p50 = (milliseconds[9] + milliseconds[10]) * 0.5
            let p95 = milliseconds[18]
            let timing = String(format: "Laden %.1f ms · Inferenz p50 %.2f ms · p95 %.2f ms · Maximum %.2f ms",
                                loadMS, p50, p95, milliseconds[19])
            var comparison: Data?
            if let crops {
                var outputs: [[Float]] = []
                for crop in crops {
                    try await checkEnvironment()
                    let frame = try provider(crop)
                    let output = try await prediction(model, from: frame, traced: false)
                    outputs.append(try values(output))
                }
                comparison = try comparisonPNG(crops, outputs: outputs)
            }
            let plan = await planDescription(url: url, configuration: configuration)
            try await checkEnvironment()
            return Report(completed: true, text: [
                "\(candidate.title) · \(candidate.profile)",
                machineID() + " · " + ProcessInfo.processInfo.operatingSystemVersionString,
                "CPU + Neural Engine erlaubt · kein GPU-Einsatz konfiguriert.",
                timing + " (20 Läufe, 3 Aufwärmläufe; 128 × 128 → 256 × 256)",
                plan,
                "Tatsächliche Zuordnung: in Instruments Core ML / Neural Engine mit R10-Prediction korrelieren.",
                useCapture
                    ? "Lokale Xbox-Helligkeitsausschnitte: bei feinen Strukturen, Minimap und Schrift manuell auf Halos und Unschärfe achten. Bilinear ist nicht der ORBIT-Renderer."
                    : "Synthetischer Offline-Test: kein GTA-Qualitätsvergleich.",
                "Kein vollständiges Stream-Zeitbudget. Live: inaktiv."
            ].joined(separator: "\n"), comparison: comparison)
        } catch {
            return Report(completed: false, text: "\(candidate.title): \(error.localizedDescription) Live: inaktiv.")
        }
        #endif
    }

    private func machineID() -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return "Hardware unbekannt" }
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
#endif
