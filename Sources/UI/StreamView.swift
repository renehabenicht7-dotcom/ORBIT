import SwiftUI
import MetalKit
#if os(macOS)
import AppKit

enum StreamWindow {
    nonisolated(unsafe) static weak var current: NSWindow?
}
#else
import GameController
import UIKit

/// An output preference, not the system's current AirPlay or HDMI connection state.
enum StreamVideoOutput: String, CaseIterable {
    case automatic, hdmi, airPlay

    var label: String {
        switch self {
        case .automatic: "Auto"
        case .hdmi: "HDMI"
        case .airPlay: "AirPlay"
        }
    }

    func usesExternalScene(usesGTAAuto: Bool, legacyHDMI: Bool, isTerminal: Bool) -> Bool {
        guard !isTerminal else { return false }
        switch self {
        case .automatic: return usesGTAAuto || legacyHDMI
        case .hdmi: return true
        case .airPlay: return false
        }
    }
}
#endif

/// Owns a StreamSession for the lifetime of the stream window.
struct StreamContainer: View {
    let target: StreamTarget
    @EnvironmentObject var auth: AuthManager
    @State private var session: StreamSession?
    @State private var retryTask: Task<Void, Never>?
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    var body: some View {
        Group {
            if let session {
                StreamView(session: session, onRetry: retrySession, isRetrying: retryTask != nil,
                           onVideoConfirmed: recordConfirmedVideo)
                    .id(ObjectIdentifier(session))
            } else {
                Color.black
            }
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            // Key and button releases don't arrive while the app isn't in front.
            if phase != .active { session?.releaseKeyboardAndMouse() }
            if phase == .background { StreamScreen.appEnteredBackground() } else if phase == .active { StreamScreen.appBecameActive() }
        }
        #endif
        .onAppear { if session == nil { startSession() } }
        .onDisappear {
            retryTask?.cancel()
            retryTask = nil
            session?.stop()
        }
        .navigationTitle(target.name)
    }

    private func recordConfirmedVideo() {
        #if os(iOS)
        OrbitRecent.record(target: target, auth: auth)
        #endif
    }

    private func startSession() {
        let next = StreamSession(target: target, auth: auth)
        session = next
        next.start()
    }

    private func retrySession() {
        guard retryTask == nil, case .failed = session?.phase else { return }
        retryTask = Task { @MainActor in
            await StreamSession.finishPendingDeletes()
            guard !Task.isCancelled else { return }
            retryTask = nil
            startSession()
        }
    }
}

struct StreamView: View {
    @ObservedObject var session: StreamSession
    var onRetry: (() -> Void)? = nil
    var isRetrying = false
    var onVideoConfirmed: (() -> Void)? = nil
    @State private var diagnosis: ConnectionDiagnosis?
    @State private var showConnectionHelp = false

    private func openConnectionHelp() {
        diagnosis = session.connectionDiagnosis()
        showConnectionHelp = true
    }
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var showStats = AppSettings.shared.showStats
    #if os(iOS)
    @ObservedObject private var externalOutput = TurboExternalVideo.shared
    #endif
    @State private var isFullScreen = false
    /// The options panel (sliders button, or both sticks clicked on a controller).
    @State private var menuOpen = false
    #if os(macOS)
    @StateObject private var autoHide = ControlsAutoHide()
    #endif
    #if os(iOS)
    @AppStorage(TurboExternalVideo.settingKey) private var externalVideo = false
    @AppStorage("turbo.videoOutput") private var videoOutput: StreamVideoOutput = .automatic
    /// On-screen gamepad: on while no controller is connected (if the setting allows), or toggled from the controls.
    @State private var touchControls = AppSettings.shared.touchControls && !GamepadInput.anyConnected
    @State private var controllerConnected = GamepadInput.anyConnected
    /// The stream area is at least as wide as it is tall. The app asks for landscape, but a window can still be
    /// tall: the inner display of iPhone Duo doesn't honour the request, nor does an iPad window in Split View.
    @State private var wide = true
    /// The top of the device (Dynamic Island) is on the right.
    @State private var cameraOnRight = false
    #endif

    // The body is split into `layers` and three groups of modifiers: as one expression it is more than the Swift
    // compiler in Xcode 26 will type-check.
    var body: some View {
        platformBehaviour(pictureSettingsBehaviour(settingsBehaviour(inputBehaviour(layers))))
            .sheet(isPresented: $showConnectionHelp) {
                if let diagnosis {
                    ConnectionDiagnosisView(report: diagnosis, close: { showConnectionHelp = false })
                }
            }
    }

    private var layers: some View {
        ZStack {
            // The picture runs edge to edge; on the iPhone the overlays stay inside the safe area
            // (clear of the Dynamic Island and the rounded corners).
            Group {
                Color.black
                if let renderer = session.renderer {
                    #if os(macOS)
                    MetalVideoView(renderer: renderer, onClick: { session.mouse.capture() })
                    #else
                    MetalVideoView(renderer: renderer,
                                   externalVideo: videoOutput.usesExternalScene(usesGTAAuto: session.usesGTAAuto,
                                                                               legacyHDMI: externalVideo,
                                                                               isTerminal: session.phase.isTerminal),
                                   pinToTop: !wide && touchControls && !passive)
                    #endif
                }
            }
            .ignoresSafeArea()
            #if os(iOS)
            if touchControls, !passive, session.phase == .streaming { TouchGamepadOverlay() }
            #endif
            statusOverlay
            #if os(iOS)
            if controlsOnSide { sideControls } else { floatingControls }
            #else
            floatingControls
            #endif
            if session.usesGTAAuto, session.phase == .streaming {
                gtaStatus
            } else {
                if showStats, session.phase == .streaming { statsOverlay }
                if settings.frameCounter, session.phase == .streaming { frameCounterOverlay }
                if settings.diagnosticsEnabled, settings.diagnosticsOverlay, session.phase == .streaming, !session.diagnosticsLines.isEmpty { diagnosticsOverlay }
            }
            if menuOpen { streamMenu }
            if let d = session.dialog { dialogCard(d) }
        }
        .preferredColorScheme(.dark)
    }

    /// Before and after the stream the controller drives these screens (B cancels / closes). During it the
    /// controller is the game's, except while the menu or a console dialog is up.
    private func inputBehaviour(_ view: some View) -> some View {
        view
            .padScope("stream", onBack: { if session.phase != .streaming { session.stop(); dismiss() } })
            .padKeyboard()
            .onAppear {
                PadNavigator.shared.onMenuChord = { if session.phase == .streaming { menuOpen.toggle() } }
                syncInputOwner()
            }
            .onDisappear {
                PadNavigator.shared.onMenuChord = nil
                PadNavigator.shared.suspended = false
                GamepadInput.shared.uiOwnsInput = false
            }
            .onChange(of: session.phase) { syncInputOwner() }
            .onChange(of: session.decodedSize != nil && session.phase == .streaming, initial: true) { _, confirmed in
                if confirmed { onVideoConfirmed?() }
            }
            .onChange(of: menuOpen) { syncInputOwner() }
            .onChange(of: session.dialog?.id) { syncInputOwner() }
    }

    private func settingsBehaviour(_ view: some View) -> some View {
        view
            .onChange(of: settings.quality) { session.applyQuality() }
            .onChange(of: settings.mouseKeyboard) { session.applyInputMode() }
            .onChange(of: settings.mouseAim) { session.applyInputMode() }
            .onChange(of: settings.controllerOnConsole) { session.applyInputMode() }
            .onChange(of: settings.scaling) { session.applySettings() }
            .onChange(of: settings.upscaler) { session.applySettings() }
            .onChange(of: settings.deband) { session.applySettings() }
            .onChange(of: settings.sharpness) { session.applySettings() }
            .onChange(of: settings.ambientBars) { session.applySettings() }
    }

    /// Apart from `settingsBehaviour`: one chain of all of them takes the compiler too long to type-check.
    private func pictureSettingsBehaviour(_ view: some View) -> some View {
        view
            .onChange(of: settings.spatialFill) { session.applySettings() }
            .onChange(of: settings.frameGeneration) { session.applySettings() }
            .onChange(of: settings.frameGenerationKeepAwake) { session.applySettings() }
            .onChange(of: settings.frameCounter) { session.applySettings() }
            .onChange(of: settings.spatialFillStyle) { session.applySettings() }
            .onChange(of: settings.spatialFillHUD) { session.applySettings() }
            .onChange(of: settings.spatialFillGeneratedHUD) { session.applySettings() }
            .onChange(of: settings.edrExpansion) { session.applySettings() }
            .onChange(of: settings.framePacing) { session.applySettings() }
            .onChange(of: settings.chromaUpsampling) { session.applySettings() }
            .onChange(of: settings.adaptiveSharpening) { session.applySettings() }
            .onChange(of: settings.protectFrameRate) { session.applySettings() }
            #if os(macOS)
            .onChange(of: settings.awdlOffWhileStreaming) { session.applyAWDLHold() }
            #endif
    }

    #if os(macOS)
    // No window toolbar: in full screen the system gives it an opaque strip that covers the top of the
    // picture. The controls float over the video instead (`floatingControls`).
    private func platformBehaviour(_ view: some View) -> some View {
        view
            .ignoresSafeArea()
            .background(WindowAccessor())
            .onAppear {
                autoHide.pointerCaptured = { [weak session] in session?.mouse.captured ?? false }
                autoHide.start()
            }
            .onDisappear { autoHide.stop() }
            .onChange(of: controlsShown) { autoHide.showWindowButtons(controlsShown) }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { n in
                if (n.object as? NSWindow) === StreamWindow.current { isFullScreen = true; StreamWindow.current?.toolbar?.isVisible = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { n in
                if (n.object as? NSWindow) === StreamWindow.current { isFullScreen = false }
            }
    }
    #else
    private func platformBehaviour(_ view: some View) -> some View {
        screenBehaviour(view)
            .onGeometryChange(for: Bool.self) { $0.size.width >= $0.size.height } action: { wide = $0 }
            .background(SceneOrientationReader { cameraOnRight = $0 == .landscapeLeft })
            .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
                controllerConnected = true
                touchControls = false
            }
            .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
                controllerConnected = GamepadInput.anyConnected
                touchControls = settings.touchControls && !controllerConnected
            }
    }

    private func screenBehaviour(_ view: some View) -> some View {
        view
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .onAppear { StreamScreen.enter() }
            // Ended or failed: the card may rotate, and the screen may dim and lock again.
            .onChange(of: session.phase.isTerminal) { _, over in if over { StreamScreen.leave() } }
            .onDisappear { StreamScreen.leave() }
    }
    #endif

    private func syncInputOwner() {
        let ui = menuOpen || session.dialog != nil
        GamepadInput.shared.uiOwnsInput = ui
        if ui || session.phase != .streaming { session.releaseKeyboardAndMouse() } else { session.mouse.autoCapture() }
        PadNavigator.shared.suspended = session.phase == .streaming && !ui
        if session.phase != .streaming, menuOpen { menuOpen = false }
    }

    /// The controller is paired to the console itself: nothing here is sent to the game. Reads the setting so
    /// the view follows it when it is changed from the stream menu.
    private var passive: Bool { session.sendsNoInput }

    private var streamMenu: StreamMenu {
        #if os(iOS)
        StreamMenu(session: session, isOpen: $menuOpen, showStats: $showStats, gtaReport: gtaDiagnosticReport, openConnectionHelp: openConnectionHelp, touchControls: $touchControls)
        #else
        StreamMenu(session: session, isOpen: $menuOpen, showStats: $showStats, gtaReport: gtaDiagnosticReport, openConnectionHelp: openConnectionHelp)
        #endif
    }

    /// A message from the console (e.g. "someone else wants to play").
    private func dialogCard(_ d: StreamSession.Dialog) -> some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) {
                Text(d.title).font(.title2.bold()).foregroundStyle(.white)
                Text(d.text).multilineTextAlignment(.center).foregroundStyle(Xbox.secondaryText).frame(maxWidth: 420)
                HStack(spacing: 12) {
                    ForEach(Array((d.buttons.isEmpty ? ["OK"] : d.buttons).enumerated()), id: \.offset) { i, b in
                        XboxButton(id: "dialog-\(i)", title: b, prominent: i == 0) { session.answerDialog(d, result: i) }
                    }
                }
            }
            .padding(28)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
            .padScope("stream-dialog", onBack: { session.answerDialog(d, result: d.buttons.count > 1 ? 1 : 0) })
        }
    }

    #if os(iOS)
    /// With a controller in hand the buttons go where iPhone Duo puts an app's controls: a column of symbols on the
    /// right-hand edge, Close first. With the on-screen gamepad up that edge belongs to the face buttons and the
    /// right stick, so they stay in the row at the top. A tall window keeps the row as well, as iPhone Duo keeps
    /// horizontal bars on its inner display in portrait.
    private var controlsOnSide: Bool { controllerConnected && (!touchControls || passive) && wide }

    /// The column, placed in the black bar beside the picture when there is one (a 16:9 picture on a wider phone),
    /// so it doesn't sit on the picture's edge.
    private var sideControls: some View {
        GeometryReader { g in
            let width: CGFloat = 40
            VStack(spacing: 20) { streamControls }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .fixedSize()
                .focusable(false)
                .foregroundStyle(.white)
                .font(.system(size: 17))
                .frame(width: width)
                .padding(.vertical, 16)
                .streamControlsGlass()
                .environment(\.colorScheme, .dark)
                .position(x: sideColumnCentre(in: g.size, trailingInset: g.safeAreaInsets.trailing, width: width), y: g.size.height / 2)
        }
        .ignoresSafeArea()
        // The column is tied to the hardware, so it stays on the right in right-to-left languages too.
        .environment(\.layoutDirection, .leftToRight)
    }

    /// `size` is the whole screen. Returns the x of the column's centre.
    private func sideColumnCentre(in size: CGSize, trailingInset: CGFloat, width: CGFloat) -> CGFloat {
        let aspect = session.decodedSize.map { CGFloat($0.0) / CGFloat(max($0.1, 1)) } ?? 16.0 / 9
        // Spatial Fill covers the whole width of a screen wider than the picture.
        let picture = (settings.scaling == .fit && settings.spatialFill == .off) || settings.spatialFill.isGenerated ? min(size.width, size.height * aspect) : size.width
        let bar = (size.width - picture) / 2
        // No bar to speak of (the picture fills the width): inside the safe area, over the picture's edge.
        guard bar >= 24 else { return size.width - trailingInset - 6 - width / 2 }
        // Free strip of the bar: from just past the picture to the screen edge, less the Dynamic Island when the
        // top of the phone is on this side (a phone with one has a wide side inset in landscape).
        let islandHere = cameraOnRight && trailingInset >= 40
        let left = size.width - bar + 4, right = size.width - (islandHere ? 50 : 10)
        // Centred in the strip; where the strip is narrower than the column, against its outer end.
        return right - left >= width ? (left + right) / 2 : right - width / 2
    }
    #endif

    private var gtaDisplayLabel: String {
        #if os(iOS)
        if videoOutput == .airPlay { return "iPhone · AirPlay über Kontrollzentrum" }
        switch externalOutput.status {
        case .active(let display):
            let resolution = display.width.flatMap { w in display.height.map { h in "\(w)×\(h)" } } ?? "Auflösung unbekannt"
            let rate = display.maximumFPS.map { " · bis \($0) Hz laut iOS" } ?? ""
            return "Externe App-Ausgabe · \(resolution)\(rate)"
        case .waitingForDisplay: return "iPhone · keine externe App-Ausgabe"
        case .disabled: return "iPhone"
        }
        #else
        return "Mac"
        #endif
    }

    private var gtaDiagnosticReport: String {
        let decoded = session.decodedSize.map { "\($0.0)×\($0.1)" } ?? "unbekannt"
        let render = session.renderer?.turboDiagnosticsSummary ?? "Noch keine Messdaten"
        let output: String
        #if os(iOS)
        if videoOutput == .airPlay {
            output = "AirPlay-Spiegelung gewählt; Verbindung über iOS nicht geprüft"
        } else if case .active(let display) = externalOutput.status {
            let buffer = display.renderWidth.flatMap { w in display.renderHeight.map { h in "\(w)×\(h)" } } ?? "unbekannt"
            output = "Separate externe App-Ansicht aktiv (keine Systemspiegelung). Renderpuffer: \(buffer); App-Taktziel: \(display.requestedFPS) Hz"
        } else {
            output = "Keine separate externe App-Ansicht. Systemspiegelung wird nicht geprüft."
        }
        #else
        output = "Externer iPhone-Ausgabemodus nicht aktiv"
        #endif
        return """
        GTA VI TV Mode
        Status: \(session.gtaModeLabel)
        Anzeige: \(gtaDisplayLabel)
        \(output)
        Video empfangen: \(decoded)
        Netzwerk: \(session.gtaNetworkLabel)
        Controller: \(passive ? "an Xbox" : "über App")
        Thermik: \(session.gtaThermalLabel), \(session.gtaThermalTransitionCount) beobachtete Wechsel
        Interpolation: \(session.renderer?.frameGenerationStatus ?? "unbekannt")
        Skalierungstest: \(session.renderer?.scaleTestProfile.label ?? "unbekannt")
        \(session.renderer?.scaleTestReport ?? "Noch keine Messdaten")
        \(render)
        App Pipeline Delay beginnt nach dem Decoding, keine Input-to-Photon-Messung.
        """
    }

    private var gtaStatus: some View {
        VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 5) {
                Text("\(gtaDisplayLabel) · \(session.gtaModeLabel)")
                    .font(.caption.weight(.semibold))
                Text("\(session.gtaNetworkLabel) · \(passive ? "Controller an Xbox" : "Controller über App")")
                    .font(.caption2)
            }
            .foregroundStyle(.white)
            .padding(8)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 9))
            .allowsHitTesting(false)
        }
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
    }

    private var streamControls: StreamControls {
        #if os(iOS)
        StreamControls(session: session, showStats: $showStats, menuOpen: $menuOpen, touchControls: $touchControls, passive: passive, closeFirst: controlsOnSide)
        #else
        StreamControls(session: session, showStats: $showStats, menuOpen: $menuOpen, passive: passive)
        #endif
    }

    var floatingControls: some View {
        HStack(spacing: 14) { streamControls }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .focusable(false)
            .foregroundStyle(.white)
            #if os(macOS)
            .font(.system(size: 15))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .streamControlsGlass()
            .environment(\.colorScheme, .dark)
            .onHover { autoHide.hovering = $0 }
            .opacity(controlsShown ? 1 : 0)
            .allowsHitTesting(controlsShown)
            .animation(.easeInOut(duration: 0.35), value: controlsShown)
            .padding(10)
            // Windowed, the traffic lights sit in this corner (hidden title bar); start to their right.
            .padding(.leading, isFullScreen ? 0 : 70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            #else
            // Top centre: between the bumpers of the on-screen gamepad, away from the Dynamic Island.
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .streamControlsGlass()
            .environment(\.colorScheme, .dark)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #endif
    }

    #if os(macOS)
    /// The bar is there until the stream runs, while the options are open, and for a while after the mouse moved.
    private var controlsShown: Bool { autoHide.visible || menuOpen || session.phase != .streaming }
    private let overlayTop: CGFloat = 44, overlayFont: CGFloat = 11
    #else
    private let overlayTop: CGFloat = 40, overlayFont: CGFloat = 9
    #endif

    @ViewBuilder var statusOverlay: some View {
        switch session.phase {
        case .streaming: EmptyView()
        case .starting: StatusCard(title: session.target.name, detail: "Verbindung wird aufgebaut …", spinner: true) { cancelButton }
        case .provisioning(let s), .connecting(let s), .queued(let s):
            StatusCard(title: session.target.name, detail: s, spinner: true) { cancelButton }
        case .ended(let s):
            StatusCard(title: "Stream beendet", detail: s, spinner: false) { XboxButton(id: "stream-close", title: "Schließen") { dismiss() } }
        case .failed(let s):
            StatusCard(title: "Verbindung fehlgeschlagen", detail: s, spinner: false) {
                if isRetrying {
                    ProgressView("Vorherige Sitzung wird geschlossen …").controlSize(.small)
                } else if let onRetry {
                    XboxButton(id: "stream-retry", title: "Erneut versuchen", systemImage: "arrow.clockwise", action: onRetry)
                }
                HStack {
                    XboxButton(id: "stream-connection-help", title: "Verbindungshilfe", prominent: false) {
                        openConnectionHelp()
                    }
                    XboxButton(id: "stream-close", title: "Schließen", prominent: false) { dismiss() }
                }
            }
        }
    }

    private var cancelButton: some View {
        VStack(spacing: 10) {
            XboxButton(id: "stream-cancel", title: "Abbrechen", prominent: false) { session.stop(); dismiss() }
            if PadNavigator.shared.padConnected {
                HStack(spacing: 6) {
                    PadGlyph(kind: .sticks)
                    Text("öffnet das Menü während des Streams").font(.footnote).foregroundStyle(Xbox.secondaryText)
                }
            }
        }
    }

    var diagnosticsOverlay: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("DIAGNOSE").bold()
            ForEach(Array(session.diagnosticsLines.enumerated()), id: \.offset) { Text($0.element) }
        }
        .font(.system(size: overlayFont, design: .monospaced))
        .foregroundStyle(.yellow)
        .padding(8)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        .padding(12)
        .padding(.top, overlayTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .allowsHitTesting(false)
    }

    /// The game's own frames a second and, with frame generation on, those shown. Asks the renderer twice a second.
    var frameCounterOverlay: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let r = session.renderer?.frameCounter.reading(at: CACurrentMediaTime()) ?? (real: 0, shown: 0)
            VStack(alignment: .trailing, spacing: 1) {
                Text("Original \(r.real)")
                if settings.frameGeneration != .off { Text("Original + generated \(r.shown)") }
            }
            .font(.system(size: overlayFont, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .allowsHitTesting(false)
    }

    var statsOverlay: some View {
        let s = session.stats
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(s.resolution) @ \(Int(s.fps)) fps  \(s.codec)")
            Text(String(format: "%.1f Mbit/s · RTT %@ · Jitter %.1f ms · %d verloren", s.bitrateMbps, s.rttMs.map { String(format: "%.0f ms", $0) } ?? "-", s.jitterMs, s.packetsLost))
            if let d = s.decodeMs { Text(String(format: "Decodierung %.1f ms", d)) }
            Text("Verbindungsweg: \(s.path)")
            Text("Serverbild: \(s.serverSize ?? "-") · angefragt: \(settings.requestedSize.width)x\(settings.requestedSize.height)")
            Text("Hochskalierung: \(s.upscale)  [\(settings.scaling.rawValue)]")
            if settings.spatialFill.isSmart || settings.spatialFill.isGenerated || (settings.spatialFill == .panoramic && settings.spatialFillHUD) { Text("Bildfüllung: \(session.renderer?.spatialFillStatus ?? "-")") }
            if settings.frameGeneration != .off { Text("Zwischenbilder: \(session.renderer?.frameGenerationStatus ?? "-")") }
            if let note = s.frameRateNote { Text("Bildratenschutz: \(note)").foregroundStyle(.orange) }
            if let note = s.sharpenNote { Text("Automatische Anpassung: \(note)") }
            Text("Renderzeit: \(session.renderer?.timingSummary ?? "-")")
            Text("Bildrhythmus: \(session.renderer?.pacingSummary ?? "-")")
            Text(s.freezeLine).foregroundStyle(s.freezeIsRecent ? .orange : .white)
            Text("Controller: \(GamepadInput.shared.controllerNames.joined(separator: ", ").isEmpty ? "Tastatur" : GamepadInput.shared.controllerNames.joined(separator: ", "))")
        }
        .font(.system(size: overlayFont, design: .monospaced))
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .padding(12)
        .padding(.top, overlayTop)   // clear the controls
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

extension View {
    /// Backing of the floating stream controls: Liquid Glass on iOS / macOS 26 and later, the frosted blur before that.
    @ViewBuilder func streamControlsGlass() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            glassEffect(.regular.interactive(), in: .capsule)
        } else {
            background(.ultraThinMaterial, in: Capsule())
        }
    }
}

/// The stream's floating buttons.
///
/// A view of its own that doesn't observe the session, so the once-a-second stats redraw of `StreamView` leaves it alone.
struct StreamControls: View {
    let session: StreamSession
    @Binding var showStats: Bool
    @Binding var menuOpen: Bool
    #if os(iOS)
    @Binding var touchControls: Bool
    #endif
    /// The controller is paired to the console itself: the buttons that send input to the game are left out.
    var passive = false
    /// Disconnect leads instead of trailing (the vertical column, where Close belongs at the top).
    var closeFirst = false
    @Environment(\.dismiss) private var dismiss

    private var disconnect: some View {
        Button("Verbindung trennen", systemImage: "xmark.circle") { session.stop(); dismiss() }
    }

    var body: some View {
        if closeFirst { disconnect }
        #if os(macOS)
        Button("Vollbild", systemImage: "arrow.up.left.and.arrow.down.right") { StreamWindow.current?.toggleFullScreen(nil) }
            .help("Toggle full screen (⌃⌘F)")
        #else
        if !passive {
            Button("Touch-Steuerung", systemImage: touchControls ? "gamecontroller.fill" : "gamecontroller") { touchControls.toggle() }
        }
        #endif
        if !passive {
            Button("Xbox-Menü", systemImage: "xbox.logo") { session.sendGuideButton() }.help("Xbox-Taste drücken")
        }
        Button("Statistik", systemImage: "chart.bar") { showStats.toggle() }.help("Statistik ein- oder ausblenden")
        Button("Menü", systemImage: "slider.horizontal.3") { menuOpen.toggle() }.help("Stream-Optionen")
        if !closeFirst { disconnect }
    }
}

/// Options panel over the stream, in the console's style. Works by touch, mouse and controller
/// (D-pad to move, A / left / right to change, B to close). Doesn't observe the session, for the same reason as `StreamControls`.
struct StreamMenu: View {
    let session: StreamSession
    @Binding var isOpen: Bool
    @Binding var showStats: Bool
    let gtaReport: String
    let openConnectionHelp: () -> Void
    @State private var gtaDiagnosticsOpen = false
    @State private var scaleTestProfile: TurboScaleTestProfile = .automatic
    #if os(iOS)
    @State private var advancedControls = false
    @Binding var touchControls: Bool
    @AppStorage("turbo.videoOutput") private var videoOutput: StreamVideoOutput = .automatic
    #endif
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    private var passive: Bool { session.sendsNoInput }
    @State private var captureLabel = "Testbild speichern"

    /// Saves the next decoded frame for the Spatial Fill harness; the row says where it went.
    private func captureTestFrame() {
        guard let renderer = session.renderer else { return }
        captureLabel = "Wird gespeichert …"
        renderer.captureTestFrame(into: AppSettings.spatialFillFramesURL) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let url): captureLabel = "Gespeichert: \(url.lastPathComponent)"
                case .failure: captureLabel = "Speichern fehlgeschlagen (siehe Protokoll)"
                }
            }
        }
    }

    @ViewBuilder private var manualOptions: some View {
        if !passive {
            XboxRow(id: "menu-guide", title: "Xbox-Taste drücken", action: { isOpen = false; session.sendGuideButton() }) { Image(systemName: "xbox.logo").foregroundStyle(Xbox.secondaryText) }
        }
        XboxChoiceRow(id: "menu-quality", title: session.target.kind == .home ? "Videoqualität" : "Videoqualität (nächster Stream)", caution: "Bei Rucklern eine Auflösungsstufe zurück. Mehr Auflösung braucht oft mehr Bandbreite.",
                      options: StreamQuality.allCases, label: { germanOption($0.label) }, selection: $settings.quality)
        XboxChoiceRow(id: "menu-scaling", title: "Bildformat", options: ScalingMode.allCases, label: { germanOption($0.label) }, selection: $settings.scaling)
        XboxChoiceRow(id: "menu-upscaler", title: "Hochskalierung", caution: "Bei Hitze oder Rucklern eine Stufe herunter oder ausschalten.", options: Upscaler.allCases, label: { germanOption($0.label) }, selection: $settings.upscaler)
        XboxToggleRow(id: "menu-deband", title: "Farbverläufe glätten", isOn: $settings.deband)
        XboxChoiceRow(id: "menu-sharpness", title: "Schärfe", caution: "Erst eine Stufe mehr ausprobieren. Flimmern oder helle Kanten? Wieder runter.", options: Array(0...10), label: { $0 == 0 ? "Aus" : "\($0)" }, selection: $settings.sharpness)
        if settings.scaling == .fit || settings.spatialFill.isGenerated {
            XboxToggleRow(id: "menu-ambient", title: "Leuchtende Bildränder", isOn: $settings.ambientBars)
        }
        XboxChoiceRow(id: "menu-spatialfill", title: "Bildfüllung (experimentell)", options: SpatialFillMode.allCases, label: { germanOption($0.label) }, selection: $settings.spatialFill)
        if settings.spatialFill.isSmart {
            XboxChoiceRow(id: "menu-spatialfill-style", title: "Art der Bildfüllung", options: SpatialFillStyle.allCases, label: { germanOption($0.label) }, selection: $settings.spatialFillStyle)
        }
        if settings.spatialFill.isSmart || settings.spatialFill == .panoramic {
            XboxToggleRow(id: "menu-spatialfill-hud", title: "Spielanzeigen unverzerrt lassen", isOn: $settings.spatialFillHUD)
        }
        if settings.spatialFill.isGenerated {
            XboxToggleRow(id: "menu-spatialfill-genhud", title: "Spielanzeigen nicht in Bildränder übernehmen", isOn: $settings.spatialFillGeneratedHUD)
        }
        if settings.spatialFillCapture {
            XboxRow(id: "menu-capture", title: captureLabel, action: captureTestFrame) { Image(systemName: "camera").foregroundStyle(Xbox.secondaryText) }
        }
        XboxChoiceRow(id: "menu-framegen", title: "Zwischenbilder (experimentell)", caution: "Kann Bewegung glätten, erhöht aber nicht die Bildrate des Spiels. Bei Schlieren oder träger Steuerung ausschalten.", options: FrameGeneration.allCases, label: { germanOption($0.label) }, selection: $settings.frameGeneration)
        XboxChoiceRow(id: "menu-edr", title: "Helle Bildbereiche verstärken (HDR)", options: EDRExpansion.allCases, label: { germanOption($0.label) }, selection: $settings.edrExpansion)
        XboxToggleRow(id: "menu-pacing", title: "Bildrhythmus glätten", caution: "Kostet bei 60 Bildern/s etwa 8 ms. Wenn die Steuerung träger wirkt, ausschalten.", disabled: settings.frameGeneration != .off, isOn: $settings.framePacing)
        XboxToggleRow(id: "menu-stats", title: "Statistik einblenden", isOn: $showStats)
        XboxToggleRow(id: "menu-framecounter", title: "Bildrate einblenden", isOn: $settings.frameCounter)
        if session.target.kind == .home {
            XboxToggleRow(id: "menu-onconsole", title: "Controller direkt an der Xbox", isOn: $settings.controllerOnConsole)
        }
        if !passive {
            XboxChoiceRow(id: "menu-kbm", title: "Tastatur und Maus", options: KeyboardMouseMode.allCases, label: { germanOption($0.label) }, selection: $settings.keyboardMouse)
        }
        if !passive, settings.keyboardMouse == .mouseAim {
        XboxChoiceRow(id: "menu-mouseaim-sens", title: "Mausempfindlichkeit", options: Array(1...10), label: { "\($0)" }, selection: $settings.mouseAimSensitivity)
        XboxChoiceRow(id: "menu-mouseaim-curve", title: "Feine Mausbewegungen", options: [0, 1, 2], label: { ["Linear", "Verstärkt", "Stark"][$0] }, selection: $settings.mouseAimCurve)
        XboxChoiceRow(id: "menu-mouseaim-vertical", title: "Vertikale Mausgeschwindigkeit", options: [50, 75, 100, 125, 150, 175, 200], label: { "\($0)%" }, selection: $settings.mouseAimVertical)
        XboxChoiceRow(id: "menu-mouseaim-aiming", title: "Mausgeschwindigkeit beim Zielen", options: [50, 60, 70, 80, 90, 100, 125, 150], label: { "\($0)%" }, selection: $settings.mouseAimAiming)
        }
        #if os(iOS)
        XboxToggleRow(id: "menu-touch", title: "Touch-Steuerung", disabled: passive, isOn: $touchControls)
        #endif
        XboxRow(id: "menu-keyframe", title: "Neues Vollbild anfordern", action: { session.requestKeyframe() }) { Image(systemName: "arrow.clockwise").foregroundStyle(Xbox.secondaryText) }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.35).ignoresSafeArea().onTapGesture { isOpen = false }
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Stream-Menü").font(.title3.bold())
                        Text(session.target.name).font(.caption).foregroundStyle(Xbox.secondaryText).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    Button { isOpen = false } label: {
                        Image(systemName: "xmark").font(.headline)
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Weiterspielen")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 8)
                PadScrollView {
                    VStack(spacing: 6) {
                        #if os(iOS)
                        XboxChoiceRow(id: "menu-external-video", title: "Bildausgabe",
                                      options: StreamVideoOutput.allCases, label: \.label, selection: $videoOutput)
                        #endif
                        if session.usesGTAAuto {
                            XboxChoiceRow<OrbitGamePreset?>(id: "gta-game-preset", title: "Spielprofil",
                                          options: OrbitGamePreset.allCases.map { Optional.some($0) },
                                          label: { $0?.label ?? "Individuell" },
                                          selection: Binding(get: { session.orbitGamePreset },
                                                             set: { if let p = $0 { session.selectOrbitGamePreset(p) } }))
                            XboxChoiceRow(id: "gta-compare", title: "Zwischenbilder",
                                          options: [false, true], label: { $0 ? "Aus" : "Ein (Auto)" },
                                          selection: Binding(get: { session.gtaComparisonBypass },
                                                             set: { session.setGTAComparisonBypass($0) }))
                            XboxRow(id: "gta-diagnostics", title: gtaDiagnosticsOpen ? "Erweitert ausblenden" : "Erweitert", action: { gtaDiagnosticsOpen.toggle() }) {
                                Image(systemName: "waveform.path").foregroundStyle(Xbox.secondaryText)
                            }
                            if gtaDiagnosticsOpen {
#if os(iOS)
                                XboxToggleRow(id: "orbit-neural-live", title: "ArtCNN im Live-Stream",
                                              detail: "Aus · noch nicht freigegeben. Lokale Modelle im Hardware-Labor testen.",
                                              disabled: true, isOn: .constant(false))
                        if videoOutput == .airPlay {
                            Text("AirPlay-Empfänger am Fire TV öffnen. Dann am iPhone unter „Bildschirmsynchronisierung“ auswählen. HDMI-Kabel ggf. trennen.")
                                .font(.caption)
                                .foregroundStyle(Xbox.secondaryText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
#endif
                        if session.phase == .streaming {
                            XboxRow(id: "menu-connection-check", title: "Verbindung prüfen", action: {
                                isOpen = false
                                openConnectionHelp()
                            }) { Image(systemName: "waveform.path").foregroundStyle(Xbox.secondaryText) }
                        }
                            XboxRow(id: "gta-controller-route", title: passive ? "Controller über App nutzen" : "Controller an Xbox nutzen", action: {
                                session.setGTAControllerOnPhone(passive)
                                #if os(iOS)
                                touchControls = passive && !GamepadInput.anyConnected
                                #endif
                            }) { Image(systemName: "gamecontroller").foregroundStyle(Xbox.secondaryText) }

                                XboxChoiceRow(id: "gta-performance-mode", title: "Hardware-Leistung",
                                              options: OrbitPerformanceMode.allCases, label: \.label,
                                              selection: Binding(get: { session.orbitPerformanceMode },
                                                                 set: { session.selectOrbitPerformanceMode($0) }))
                                #if os(iOS)
                                if session.phase == .streaming, let renderer = session.renderer {
                                    XboxRow(id: "orbit-motion-capture", title: "Bewegungsprobe aufnehmen", action: {
                                        OrbitMotionCapture.shared.arm(owner: ObjectIdentifier(renderer))
                                    }) { Image(systemName: "camera").foregroundStyle(Xbox.secondaryText) }
                                    Text(OrbitMotionCapture.shared.status()).font(.caption2).foregroundStyle(Xbox.secondaryText)
                                    Text("Zwei Originalbilder im RAM, max. 10 Minuten. Danach Stream beenden und Hardware-Labor öffnen.")
                                        .font(.caption2).foregroundStyle(Xbox.secondaryText)
                                }
                                #endif
                                Text("Xbox Link · \(session.orbitLinkProfile.label)")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(session.orbitLinkReport)
                                    .font(.caption.monospaced()).foregroundStyle(Xbox.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                ShareLink(item: session.orbitLinkProfile.label + "\n" + session.orbitLinkReport) {
                                    Label("Xbox-Link-Messung teilen", systemImage: "square.and.arrow.up")
                                }
                                XboxRow(id: "orbit-calibration-save", title: session.orbitCalibrationSaved ? "Messung gespeichert" : "Netzwerkmessung speichern", action: { session.saveOrbitCalibration() }) {
                                    Image(systemName: session.orbitCalibrationSaved ? "checkmark.circle" : "square.and.arrow.down").foregroundStyle(Xbox.secondaryText)
                                }
                                Text(session.orbitCalibrationStatus).font(.caption2).foregroundStyle(Xbox.secondaryText)
                                Text("Transporttests unter Einstellungen → Hardware-Labor ändern. Wirksam beim nächsten Streamstart.")
                                    .font(.caption2).foregroundStyle(Xbox.secondaryText)
                                XboxChoiceRow(id: "gta-picture-profile", title: "Bildfilter (Test)",
                                              caution: "CleanVision benötigt Originalbilder ohne Zwischenbilder. ML pausiert bei Last. Tests ändern die Stream-Auflösung nicht.",
                                              options: OrbitPictureProfile.availableProfiles, label: \.label,
                                              selection: Binding(get: { session.orbitPictureProfile },
                                                                 set: { session.setOrbitPictureProfile($0) }))
                                if let renderer = session.renderer {
                                    XboxChoiceRow(id: "gta-scale-test", title: "Skalierungstest",
                                                  options: TurboScaleTestProfile.allCases, label: \.label,
                                                  selection: Binding(get: { scaleTestProfile }, set: {
                                                      scaleTestProfile = $0
                                                      renderer.selectScaleTestProfile($0)
                                                  }))
                                    Text("Nur die Bildskalierung ändert sich. Der Stream bleibt verbunden; die Auswahl gilt bis zum Ende der Sitzung.")
                                        .font(.caption)
                                        .foregroundStyle(Xbox.secondaryText)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .onAppear {
                                            scaleTestProfile = renderer.scaleTestProfile
                                            renderer.selectScaleTestProfile(scaleTestProfile)
                                        }
                                }
                                Text(gtaReport)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Xbox.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                ShareLink(item: gtaReport) { Label("Diagnose teilen", systemImage: "square.and.arrow.up") }
                            }
                        } else {
                            #if os(iOS)
                            XboxChoiceRow(id: "orbit-standard-profile", title: "Spielprofil",
                                          options: OrbitGamePreset.allCases, label: \.label,
                                          selection: Binding(get: { session.orbitStandardPreset },
                                                             set: { session.selectOrbitStandardPreset($0) }))
                            XboxChoiceRow(id: "orbit-standard-interpolation", title: "Zwischenbilder",
                                          options: [false, true], label: { $0 ? "Ein (Auto)" : "Aus" },
                                          selection: Binding(get: { session.orbitStandardInterpolation },
                                                             set: { session.setOrbitStandardInterpolation($0) }))
                            XboxRow(id: "menu-advanced", title: advancedControls ? "Erweitert ausblenden" : "Erweitert", action: { advancedControls.toggle() }) {
                                Image(systemName: advancedControls ? "chevron.up" : "chevron.down").foregroundStyle(Xbox.secondaryText)
                            }
                            if advancedControls {
                                XboxToggleRow(id: "orbit-neural-live", title: "ArtCNN im Live-Stream",
                                              detail: "Aus · noch nicht freigegeben. Lokale Modelle im Hardware-Labor testen.",
                                              disabled: true, isOn: .constant(false))
                        if videoOutput == .airPlay {
                            Text("AirPlay-Empfänger am Fire TV öffnen. Dann am iPhone unter „Bildschirmsynchronisierung“ auswählen. HDMI-Kabel ggf. trennen.")
                                .font(.caption)
                                .foregroundStyle(Xbox.secondaryText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if session.phase == .streaming {
                            XboxRow(id: "menu-connection-check", title: "Verbindung prüfen", action: {
                                isOpen = false
                                openConnectionHelp()
                            }) { Image(systemName: "waveform.path").foregroundStyle(Xbox.secondaryText) }
                        }
                                manualOptions
                            }
                            #else
                            manualOptions
                            #endif
                        }
                        XboxRow(id: "menu-disconnect", title: "Verbindung trennen", action: { session.stop(); dismiss() }) { Image(systemName: "xmark.circle").foregroundStyle(Color(red: 1, green: 0.45, blue: 0.42)) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
                PadHints(hints: [(.a, "Ändern"), (.b, "Schließen")])
            }
            .frame(maxWidth: 390)
            .background(Color(white: 0.08).opacity(0.94))
            .padScope("stream-menu", onBack: { isOpen = false })
        }
        .transition(.opacity)
    }
}

struct StatusCard<Actions: View>: View {
    let title: String
    let detail: String
    let spinner: Bool
    @ViewBuilder var actions: () -> Actions

    init(title: String, detail: String, spinner: Bool, @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.title = title; self.detail = detail; self.spinner = spinner; self.actions = actions
    }

    var body: some View {
        VStack(spacing: 14) {
            if spinner { ProgressView().controlSize(.large) }
            Text(title).font(.title2.bold()).foregroundStyle(.white)
            Text(detail).multilineTextAlignment(.center).foregroundStyle(Xbox.secondaryText).frame(maxWidth: 420)
            actions()
        }
        .padding(28)
        .background(Color(white: 0.12).opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
    }
}

#if os(iOS)
/// The phone hosts the one MTKView until the external output is enabled and connected.
struct MetalVideoView: UIViewControllerRepresentable {
    let renderer: MetalVideoRenderer
    let externalVideo: Bool
    let pinToTop: Bool

    func makeUIViewController(context: Context) -> TurboVideoHostController {
        TurboVideoHostController()
    }

    func updateUIViewController(_ controller: TurboVideoHostController, context: Context) {
        TurboExternalVideo.shared.bind(controller, renderer: renderer, enabled: externalVideo, pinToTop: pinToTop)
        controller.setExternalAccessoryEnabled(externalVideo)
    }

    static func dismantleUIViewController(_ controller: TurboVideoHostController, coordinator: ()) {
        TurboExternalVideo.shared.unbind(controller)
        controller.releaseExternalAccessory()
    }
}
#else
/// MTKView host for the Metal renderer.
struct MetalVideoView: NSViewRepresentable {
    let renderer: MetalVideoRenderer
    /// A click on the picture (mouse-and-keyboard mode captures the pointer with it).
    var onClick: () -> Void = {}
    func makeNSView(context: Context) -> MTKView {
        let v = StreamMTKView()
        v.onClick = onClick
        renderer.configure(v)
        return v
    }
    func updateNSView(_ nsView: MTKView, context: Context) { (nsView as? StreamMTKView)?.onClick = onClick }
}

final class StreamMTKView: MTKView {
    var onClick: () -> Void = {}
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
    override func mouseMoved(with event: NSEvent) { NSCursor.setHiddenUntilMouseMoves(true) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
}

/// Fades the controls over the stream out when the mouse hasn't moved for a while (the "Hide the controls over
/// the stream" setting) and brings them back when it moves. A pointer the game has captured doesn't count:
/// there the mouse is the game's.
final class ControlsAutoHide: ObservableObject {
    @Published private(set) var visible = true
    /// The pointer is on the bar: it stays.
    var hovering = false { didSet { if hovering { show() } else { schedule() } } }
    var pointerCaptured: () -> Bool = { false }
    private var monitor: Any?
    private var pending: DispatchWorkItem?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] event in
            if let self, event.window === StreamWindow.current, !self.pointerCaptured(), abs(event.deltaX) + abs(event.deltaY) >= 1 {
                self.show()
                self.schedule()
            }
            return event
        }
        schedule()
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pending?.cancel()
        showWindowButtons(true)
    }

    /// The close, minimise and zoom buttons of a windowed stream go with the bar.
    func showWindowButtons(_ shown: Bool) {
        StreamWindow.current?.standardWindowButton(.closeButton)?.superview?.animator().alphaValue = shown ? 1 : 0
    }

    private func show() { if !visible { visible = true } }

    private func schedule() {
        pending?.cancel()
        let seconds = AppSettings.shared.controlsHideAfter
        guard seconds > 0 else { show(); return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.hovering else { return }
            self.visible = false
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(seconds), execute: work)
    }
}

/// Registers the hosting window as the stream window (for keyboard capture) and sets a 16:9 content aspect.
struct WindowAccessor: NSViewRepresentable {
    /// Configures the window once the view is actually in one (it often isn't yet on the next runloop turn).
    final class Probe: NSView {
        private var configured = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, !configured else { return }
            configured = true
            StreamWindow.current = w
            w.collectionBehavior.insert(.fullScreenPrimary)
            w.backgroundColor = .black
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            DispatchQueue.main.async {
                if AppSettings.shared.startFullscreen, !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            }
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
