# iGreenLight Turbo R01

**Status: Entwicklungsstand mit lokalen Prüfungen. Noch keine installierbare IPA.**

Basis: iGreenLight v0.6.7, `d7ac3cee02d98fccf7348b06fdaf6fbee9ac5443`, MIT.
Die Entwicklung liegt auf dem separaten Zweig `turbo/r01`. Upstream blieb unverändert. Der mitgelieferte Python-Patch passte exakt zu den beiden Originaldateien und wurde als Ausgangspunkt übernommen, nicht unverändert ausgeliefert.

## Umgesetzt
- **Turbo:** reduziert die Interpolationsauflösung bei anhaltender Last, längerer Verarbeitung, Stromsparmodus oder Hitze. Kritische Hitze und über mehrere Bilder erkannte 60-FPS-Quellen schalten auf Durchreichen. Vor dem Hochstufen wartet Turbo auf stabile Erholung. Der Modus verwirft veraltete Zwischenbilder und begrenzt die geplante Zusatzwartezeit ab Decoderzustellung; das ist keine Input-to-Photon-Garantie. Die ursprünglichen festen Modi bleiben verfügbar.
- **HDMI:** optionaler Vollbildausgang für das Spiel, Telefon behält Bedienung und Statistik. Ein Renderer und ein Decoder; beim Abziehen soll derselbe Stream aufs iPhone zurückwechseln. iOS entscheidet über tatsächliches HDMI-Signal und Audio. iOS 27 verwendet den neuen Scene-Accessory-Weg, ältere Systeme das externe Scene-Manifest.
- **Bedienung:** Latency, Balanced, Quality und Turbo; ein manuelles 1080p/Turbo-Profil für GTA VI auf Series S. Eine Remote-Play-Sitzung identifiziert die Konsole, nicht zuverlässig das gerade laufende Spiel. Turbo passt sich dem Bildsignal an, erkennt aber nicht automatisch den Spieltitel.
- **Bildaufbereitung:** vorhandene MetalFX-, VideoToolbox-Super-Resolution-, Debanding-, adaptive Schärfe- und Szenenschnitt-Pfade weiterverwendet. Kein zweiter Shader- oder ML-Stack. Ein eigener HUD-Schutz für interpolierte Bilder und zusätzliche ML-Modelle sind nicht Teil von R01.
- **Build:** unabhängige iOS-Bundle-ID `app.igreenlight.turbo`. GitHub Actions mit `xcode-27` soll eine unsignierte IPA bauen und prüfen. Keine Apple-Zugangsdaten oder externe KI-API.

## Geänderte Bereiche
- Interpolation: `Sources/Render/FrameGeneration.swift`, `Sources/Render/FrameGenerator.swift`.
- Bedienung und HDMI: `Sources/App/{Settings,iGreenLightApp}.swift`, `Sources/UI/{SettingsView,StreamView}.swift`.
- iOS-Konfiguration: `Platforms/iOS/Info.plist`, `project.yml`, `iGreenLight.xcodeproj/project.pbxproj`.
- Tests und Auslieferung: `scripts/test-turbo-policy.sh`, `.github/workflows/turbo-ios.yml`, `docs/TURBO_INSTALL.md`.

## Geprüft und offen
- 11 Swift-Prüfungen der Produktions-Entscheidungslogik, u. a. Überlastung, Erholung, kritische Hitze, RTP-Überlauf und Wechsel zwischen 60-FPS- und Wiederholungsfolge.
- Swift-Syntaxchecks unter Linux für die geänderten Dateien und die lokalen iOS-/Simulator-/macOS-Ziele sowie Plist-, Workflow- und Paketstruktur. Der iOS-27-spezifische Zweig setzt Xcode 27 voraus; die Linux-Prüfung ersetzt weder Apple-Framework-Typprüfung noch einen Gerätebuild.
- Nächster Schritt: Xcode-Workflow im eigenen Repository starten und die IPA lokal signieren. Dann auf iPhone 16 am Sharp Aquos mit vorhandenem HDMI-Adapter A/B testen: Latency gegen Turbo, gleiche Szene, gleiche Netzwerkverbindung und TV-Einstellung. Bild, Ton, Controller und Umstecken vor dem längeren Lauf prüfen. Erst danach Aussagen zu Fluss, Wärme oder tatsächlicher Verzögerung machen. Der Konsolen-Renderloop bleibt unverändert.

Siehe [Build und Installation](docs/TURBO_INSTALL.md).
