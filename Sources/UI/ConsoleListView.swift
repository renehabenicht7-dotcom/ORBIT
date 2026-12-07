import SwiftUI

struct ConsoleListView: View {
    @EnvironmentObject var auth: AuthManager
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var settings: AppSettings
    @Environment(\.startStream) private var startStream

    private var playButtonLabel: String {
        #if os(iOS)
        "Spielen"
        #else
        settings.gtaTVMode ? "Verbinden & spielen" : "Remote Play starten"
        #endif
    }

    var body: some View {
        PadScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Meine Xbox-Konsolen") {
                    XboxButton(id: "consoles-refresh", title: "Aktualisieren", systemImage: "arrow.clockwise", prominent: false) {
                        Task { await library.loadConsoles(auth) }
                    }
                    .opacity(library.loadingConsoles ? 0.5 : 1)
                }
                if library.loadingConsoles && library.consoles.isEmpty {
                    ProgressView("Suche nach Xbox-Konsolen …").frame(maxWidth: .infinity).padding(60)
                } else if let err = library.consolesError {
                    ContentUnavailableView("Konsolen konnten nicht geladen werden", systemImage: "exclamationmark.triangle", description: Text(err))
                } else if library.consoles.isEmpty {
                    ContentUnavailableView("Keine Konsole gefunden", systemImage: "tv.slash",
                                           description: Text("Aktiviere auf der Xbox unter Einstellungen → Geräte und Verbindungen die Remotefunktionen."))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 18, alignment: .top)], spacing: 18) {
                        ForEach(library.consoles) { c in
                            ConsoleCard(console: c, playLabel: playButtonLabel) { startStream(StreamTarget(kind: .home, id: c.id, name: c.name)) }
                        }
                    }
                }
                #if os(iOS)
                if !library.consoles.isEmpty, library.consolesError == nil {
                    SimpleGTAControls()
                }
                #endif
            }
            .padding(24)
        }
        .task { if library.consoles.isEmpty { await library.loadConsoles(auth) } }
    }
}

struct ConsoleCard: View {
    let console: XboxConsole
    var playLabel = "Remote Play starten"
    let onPlay: () -> Void

    var body: some View {
        PadButton(id: "console-\(console.id)", priority: 1, action: onPlay) { focused in
            HStack(spacing: 12) {
                Image(systemName: "tv")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Xbox.brightGreen)
                    .frame(width: 44, height: 44)
                    .background(Xbox.green.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(console.name).font(.headline).foregroundStyle(.white).lineLimit(1)
                    Text("\(console.typeLabel) · \(germanOption(console.powerLabel))")
                        .font(.caption).foregroundStyle(Xbox.secondaryText)
                    Text(playLabel).font(.caption.weight(.semibold)).foregroundStyle(Xbox.brightGreen)
                }
                Spacer(minLength: 4)
                Image(systemName: "play.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Xbox.brightGreen)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(focused ? Xbox.surfaceRaised : Xbox.surface, in: RoundedRectangle(cornerRadius: Xbox.corner))
        }
    }
}
