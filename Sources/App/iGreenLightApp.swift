import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import AVFAudio
import MetalKit
import UIKit
#endif

@main
struct iGreenLightApp: App {
    @StateObject private var auth = AuthManager()
    @StateObject private var library = LibraryModel()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    private func bootstrap() {
        // Hosting the unit tests: no sign-in, no network, no controllers.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        #if DEBUG
        // `--ui-demo`: signed-in screens with made-up consoles and games, for checking the interface without an account.
        if CommandLine.arguments.contains("--ui-demo") {
            auth.gamertag = "Player One"
            auth.demo = true
            auth.state = .signedIn
            library.consoles = [
                XboxConsole(id: "F4001A2B3C4D5E6F", name: "Living room Xbox", consoleType: "XboxSeriesX", powerState: "On", playPath: nil, outOfHomeWarning: false, wirelessWarning: false),
                XboxConsole(id: "F4001A2B3C4D5E70", name: "Bedroom", consoleType: "XboxSeriesS", powerState: "ConnectedStandby", playPath: nil, outOfHomeWarning: false, wirelessWarning: true),
            ]
            library.cloudTitles = (1...36).map { CloudTitle(id: "demo\($0)", productId: "P\($0)", name: "Demo Game \($0)", supportsMKB: $0 % 7 == 0) }
            library.recentTitles = Array(library.cloudTitles.prefix(6))
            _ = GamepadInput.shared
            return
        }
        #endif
        #if DEBUG
        // Developer tools (debug builds only). The self-test is fully offline: don't touch the Microsoft services.
        if SmartGlass.requested {
            // Headless LAN SmartGlass probe (scripts/smartglass.sh): connects to the console, logs, exits.
            if !SmartGlass.started { SmartGlass.started = true; Task { await SmartGlass.run(auth: auth); exit(0) } }
        } else if Probe.requested {
            // Headless hypothesis runner (scripts/probe.sh): signs in from the Keychain, runs the spec, exits.
            if !Probe.started { Probe.started = true; Task { await Probe.run(auth: auth); exit(0) } }
        } else if auth.state == .checking, !SelfTest.requested { auth.bootstrap() }
        #else
        if auth.state == .checking { auth.bootstrap() }
        #endif
        _ = GamepadInput.shared
    }

    #if os(iOS)
    // One window: the stream is a full-screen cover and Settings is a tab (see RootView).
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(auth)
                .environmentObject(library)
                .environmentObject(AppSettings.shared)
                .onAppear { bootstrap() }
                .task {
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
                    await Task.yield()
                    StreamScreen.preferHandheldLandscape()
                }
        }
    }
    #else
    var body: some Scene {
        WindowGroup("iGreenLight", id: "main") {
            RootView()
                .environmentObject(auth)
                .environmentObject(library)
                .environmentObject(AppSettings.shared)
                .frame(minWidth: 820, minHeight: 520)
                .onAppear { bootstrap() }
        }
        .commands {
            // Settings is a tab of the main window (reachable with the controller), not a separate window.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { NotificationCenter.default.post(name: .showSettingsTab, object: nil) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                Button("Show Log") { Platform.reveal(Log.shared.logFileURL) }
            }
        }

        WindowGroup("Stream", id: "stream", for: StreamTarget.self) { $target in
            if let target {
                StreamContainer(target: target)
                    .environmentObject(auth)
                    .environmentObject(AppSettings.shared)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720)
        // Don't reopen (and silently start) a stream session on relaunch.
        .restorationBehavior(.disabled)

    }
    #endif
}

#if os(macOS)
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// End running streams on the server before exiting; give the requests up to 2 s.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let deletes = MainActor.assumeIsolated { StreamSession.stopAllForTermination() }
        guard !deletes.isEmpty else { return .terminateNow }
        // Two independent tasks, whichever comes first replies. (A task group would wait for the deletes even
        // after the timeout: awaiting another task's value doesn't end when the waiter is cancelled.)
        let reply = TerminationReply(sender)
        Task { @MainActor in
            for d in deletes { await d.value }
            reply.send()
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            reply.send()
        }
        return .terminateLater
    }

    @MainActor
    private final class TerminationReply {
        private let app: NSApplication
        private var sent = false
        nonisolated init(_ app: NSApplication) { self.app = app }
        func send() {
            guard !sent else { return }
            sent = true
            app.reply(toApplicationShouldTerminate: true)
        }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        log("App", "iGreenLight launched, log at \(Log.shared.logFileURL.path)")
        #if DEBUG
        if SelfTest.requested {
            Task { @MainActor in
                await SelfTest.run()
                exit(0)
            }
        }
        #endif
    }
}
#endif

/// Consoles + xCloud library state.
@MainActor
final class LibraryModel: ObservableObject {
    @Published var consoles: [XboxConsole] = []
    @Published var consolesError: String?
    @Published var loadingConsoles = false
    @Published var cloudTitles: [CloudTitle] = []
    @Published var recentTitles: [CloudTitle] = []
    @Published var cloudError: String?
    @Published var loadingCloud = false
    /// Bumped by `clear()`: a load that was running for the account that signed out must not publish its results.
    private var generation = 0

    /// Signed out: the next account must not see this one's consoles and games.
    func clear() {
        generation += 1
        consoles = []; consolesError = nil
        cloudTitles = []; recentTitles = []; cloudError = nil
    }

    func loadConsoles(_ auth: AuthManager) async {
        let gen = generation
        loadingConsoles = true; defer { loadingConsoles = false }
        consolesError = nil
        do {
            let t = try await auth.streamToken(cloud: false)
            var list = try await ConsoleAPI.homeServers(baseURL: auth.baseURL(cloud: false, token: t), gsToken: t.gsToken)
            if list.isEmpty, let web = auth.webToken {
                log("Consoles", "no servers from /v6/servers/home, trying smartglass")
                list = (try? await ConsoleAPI.smartglass(web: web)) ?? []
            }
            guard gen == generation else { return }
            consoles = list
            log("Consoles", "found \(list.count) console(s): \(list.map { "\($0.name) [\($0.powerState)]" })")
        } catch {
            log("Consoles", "load failed: \(error)")
            if gen == generation { consolesError = error.localizedDescription }
        }
    }

    func loadCloud(_ auth: AuthManager) async {
        guard auth.hasXCloud else { return }
        let gen = generation
        loadingCloud = true; defer { loadingCloud = false }
        cloudError = nil
        do {
            let t = try await auth.streamToken(cloud: true)
            let base = auth.baseURL(cloud: true, token: t)
            let all = try await GamePassAPI.titles(baseURL: base, gsToken: t.gsToken)
            let lang = AppSettings.shared.locale
            let hydrated = await GamePassAPI.hydrate(all, market: t.market, language: lang)
            let recent = (try? await GamePassAPI.titles(baseURL: base, gsToken: t.gsToken, recent: true)) ?? []
            guard gen == generation else { return }
            cloudTitles = hydrated
            let byId = Dictionary(cloudTitles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            recentTitles = recent.compactMap { byId[$0.id] }
            log("GamePass", "\(cloudTitles.count) cloud titles, \(recentTitles.count) recent")
        } catch {
            log("GamePass", "load failed: \(error)")
            if gen == generation { cloudError = error.localizedDescription }
        }
    }
}


#if os(iOS)
/// Routes the one stream drawable between the phone and the noninteractive external window.
@MainActor
final class TurboExternalVideo: ObservableObject {
    struct DisplayInfo: Equatable {
        /// System-reported screen mode in pixels. Not a measurement of the actual HDMI link timing.
        let width: Int?
        let height: Int?
        /// Maximum reported by UIScreen, not the current link refresh.
        let maximumFPS: Int?
        /// Tick preference requested on the active Metal drawable.
        let requestedFPS: Int
        let renderWidth: Int?
        let renderHeight: Int?
        let audioOutputs: [String]
    }

    enum Status: Equatable {
        case disabled
        case waitingForDisplay
        case active(DisplayInfo)
    }

    static let shared = TurboExternalVideo()
    nonisolated static let settingKey = "turbo.externalVideo"
    private weak var phone: TurboVideoHostController?
    private weak var externalWindow: UIWindow?
    private var videoView: TurboOutputMetalView?
    private weak var renderer: MetalVideoRenderer?
    private var enabled = false
    private var phoneAnchorY: Double = 0.5
    @Published private(set) var status = Status.disabled
    private var pendingStatus = Status.disabled
    private var statusQueued = false
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        for name in [UIScreen.modeDidChangeNotification, AVAudioSession.routeChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.route() }
            })
        }
    }

    private func enqueueStatus(_ next: Status) {
        pendingStatus = next
        // Route changes also run from SwiftUI updateUIViewController; don't publish synchronously there.
        guard !statusQueued && status != next else { return }
        statusQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.statusQueued = false
            if self.status != self.pendingStatus { self.status = self.pendingStatus }
        }
    }


    func bind(_ controller: TurboVideoHostController, renderer: MetalVideoRenderer, enabled: Bool, pinToTop: Bool) {
        if self.renderer !== renderer || phone !== controller {
            self.videoView?.isPaused = true
            self.videoView?.delegate = nil
            self.videoView?.removeFromSuperview()
            let metalView = TurboOutputMetalView()
            metalView.onDrawableSizeChange = { [weak self] in self?.reportCurrentStatus() }
            self.videoView = metalView
            self.renderer = renderer
            self.phone = controller
        }
        self.enabled = enabled
        self.phoneAnchorY = pinToTop ? 0 : 0.5
        route()
    }

    func unbind(_ controller: TurboVideoHostController) {
        guard phone === controller else { return }
        videoView?.isPaused = true
        videoView?.delegate = nil
        videoView?.removeFromSuperview()
        videoView = nil
        renderer = nil
        phone = nil
        enabled = false
        route()
    }

    func connect(_ window: UIWindow) {
        if externalWindow !== window { externalWindow?.isHidden = true }
        externalWindow = window
        route()
    }

    func disconnect(_ window: UIWindow) {
        guard externalWindow === window else { return }
        externalWindow = nil
        route()
    }

    private var externalDestination: UIView? {
        guard enabled, phone != nil, videoView != nil else { return nil }
        return externalWindow?.rootViewController?.view
    }

    private func route() {
        let local = phone?.view
        let external = externalDestination
        if let externalWindow, external == nil { externalWindow.isHidden = true }
        phone?.externalIndicator.isHidden = external == nil
        guard let renderer, let videoView, let destination = external ?? local else {
            reportCurrentStatus()
            return
        }
        let isExternal = destination === external
        renderer.pictureAnchorY = isExternal ? 0.5 : phoneAnchorY
        if videoView.superview !== destination {
            videoView.isPaused = true
            videoView.removeFromSuperview()
            videoView.frame = destination.bounds
            videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoView.isUserInteractionEnabled = false
            destination.insertSubview(videoView, at: 0)
            renderer.configure(videoView)
            videoView.limitToHD = isExternal
            videoView.autoResizeDrawable = !isExternal
            videoView.isPaused = false
        }
        if isExternal, let externalWindow {
            externalWindow.isHidden = false
            let maximum = externalWindow.windowScene?.screen.maximumFramesPerSecond ?? 0
            let preferred = maximum > 0 ? min(maximum, 60) : 60
            if videoView.preferredFramesPerSecond != preferred { videoView.preferredFramesPerSecond = preferred }
            videoView.refreshDrawableForExternalScreen()
        }
        reportCurrentStatus()
    }

    private func reportCurrentStatus() {
        guard enabled else { enqueueStatus(.disabled); return }
        guard let externalDestination, let videoView, videoView.superview === externalDestination,
              let screen = externalWindow?.windowScene?.screen else {
            enqueueStatus(.waitingForDisplay)
            return
        }
        let systemPixels = screen.currentMode?.size ?? screen.nativeBounds.size
        let limit = screen.maximumFramesPerSecond
        let rendered = videoView.drawableSize
        let reported = DisplayInfo(width: Self.pixels(systemPixels.width), height: Self.pixels(systemPixels.height),
                                   maximumFPS: limit > 0 ? limit : nil,
                                   requestedFPS: videoView.preferredFramesPerSecond,
                                   renderWidth: Self.pixels(rendered.width), renderHeight: Self.pixels(rendered.height),
                                   audioOutputs: AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName))
        enqueueStatus(.active(reported))
    }

    private static func pixels(_ value: CGFloat) -> Int? {
        value.isFinite && value >= 1 ? Int(value.rounded()) : nil
    }
}

/// Keep negotiated display timing intact. Resolution-only UIScreenMode cannot tell us whether switching
/// system modes would silently drop a 60 Hz link to 30 Hz. Instead size the one drawable to fit 1080p.
@MainActor
private final class TurboOutputMetalView: MTKView {
    var limitToHD = false
    var onDrawableSizeChange: (() -> Void)?

    override func layoutSubviews() {
        let before = drawableSize
        super.layoutSubviews()
        refreshDrawableForExternalScreen()
        if drawableSize != before { onDrawableSizeChange?() }
    }

    func refreshDrawableForExternalScreen() {
        guard limitToHD, let screen = window?.windowScene?.screen else { return }
        let width = bounds.width * screen.scale
        let height = bounds.height * screen.scale
        guard width >= 1, height >= 1 else { return }
        let scale = min(1, min(1920 / width, 1080 / height))
        let target = CGSize(width: (width * scale).rounded(.down), height: (height * scale).rounded(.down))
        if drawableSize != target { drawableSize = target }
    }
}

@MainActor
final class TurboExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard session.role == .windowExternalDisplayNonInteractive, let screenScene = scene as? UIWindowScene else { return }
        let root = UIViewController()
        root.view.backgroundColor = .black
        let window = UIWindow(windowScene: screenScene)
        window.rootViewController = root
        self.window = window
        // Never make this window key: controller and touch input belong to the phone.
        TurboExternalVideo.shared.connect(window)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        guard let window else { return }
        TurboExternalVideo.shared.disconnect(window)
        window.isHidden = true
        self.window = nil
    }
}

@MainActor
final class TurboVideoHostController: UIViewController {
    let externalIndicator = UILabel()

    #if compiler(>=6.4)
    // Xcode 27 ships Swift 6.4 and the new scene-accessory API. Older SDKs use the scene manifest.
    private var accessoryRegistration: AnyObject?
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        view.isUserInteractionEnabled = false
        externalIndicator.text = NSLocalizedString("Game picture on external display", comment: "External game display status")
        externalIndicator.textColor = .lightGray
        externalIndicator.textAlignment = .center
        externalIndicator.numberOfLines = 0
        externalIndicator.isHidden = true
        externalIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(externalIndicator)
        NSLayoutConstraint.activate([
            externalIndicator.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            externalIndicator.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            externalIndicator.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            externalIndicator.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        ])
    }

    func setExternalAccessoryEnabled(_ enabled: Bool) {
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            if let registration = accessoryRegistration as? UISceneAccessoryRegistration {
                registration.isEnabled = enabled
            } else if enabled {
                let configuration = UISceneConfiguration()
                configuration.delegateClass = TurboExternalDisplaySceneDelegate.self
                accessoryRegistration = registerSceneAccessory(.externalNonInteractive(sceneConfiguration: configuration))
            }
        }
        #endif
    }

    func releaseExternalAccessory() {
        #if compiler(>=6.4)
        if #available(iOS 27, *), let registration = accessoryRegistration as? UISceneAccessoryRegistration {
            unregisterSceneAccessory(registration)
            accessoryRegistration = nil
        }
        #endif
    }
}
#endif
