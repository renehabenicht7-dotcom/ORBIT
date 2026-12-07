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

## R02: GTA VI TV Mode (Quellcode-Stand, kein IPA-Build)

- **Einfacher Einstieg:** Remote Play auf dem iPhone startet standardmäßig mit der GTA-TV-Policy. „Verbinden & spielen“ öffnet eine Konsolensitzung. Expertenmodus und Cloud Gaming bleiben separat; die Automatik überschreibt keine gespeicherten Expertenwerte.
- **Session:** 1080p anfragen, H.264 bevorzugen mit Codec-Fallback, keine Transportexperimente, kein erzwungenes Pacing zusätzlich zu Turbo. Vorhandenes Debanding, Chroma-Rekonstruktion, moderate adaptive Schärfe und MetalFX Spatial beim Vergrößern. Kein HDR-Trick und keine neuen Modelle. Controller bevorzugt direkt an der Xbox, bereits am iPhone verbundene Pads bleiben nutzbar; Wechsel im Spielmenü.
- **Bildausgabe:** automatisch zum erkannten externen Display und zurück. Ein Renderer. Der externe Renderpuffer wird im Seitenverhältnis auf maximal 1920×1080 begrenzt; der HDMI-Link selbst wird nicht umgeschaltet. iOS meldet Größe und maximale Bildrate, nicht den gemessenen HDMI-Takt.
- **Diagnose:** bewusster Aufruf mit exportierbarer Kurzstatistik (keine Netzwerkadresse und kein Accountname), Turbo/ohne Zwischenbilder unter gleicher Streaming-Kette, bestätigte echte und erzeugte Präsentationen getrennt, P95 der Präsentationsabstände und App Pipeline Delay, beobachtete Thermik-Wechsel. App Pipeline Delay ist nicht Input-to-Photon.
- **Geprüft:** Swift-Prüfungen für adaptive Engine-Policy, GTA-Sessionwerte und Diagnosemessung unter Linux, plus Swift-Syntaxchecks für iOS-Gerät, Simulator und macOS. Nicht mit Xcode kompiliert. Keine IPA, kein Test am iPhone/Xbox/Sharp. HUD-Masken und aggressivere Interpolation werden ohne Messdaten nicht aktiviert.
- **Build-Sperre:** kein IPA-Workflow auf Push in R02. Der R01-Lauf wurde ohne Artefakt beendet. Nächster Hardwarevergleich: Xbox direkt am TV, dann auf gleicher iPhone-HDMI-Kette ohne und mit Turbo; danach 20–30 Minuten mit Turbo. Erst nach Freigabe den ersten IPA-Build auslösen.

## R02-Stabilität (ohne R03-HUD-Experiment)
- Korrigiert eine Reihenfolge-Lücke beim Abschalten von Turbo, beim Profilwechsel und beim Wechsel der App in den Hintergrund: bereits begonnene GPU-Arbeit kann fertig werden, aber ihre Bilder und Statusmeldungen dürfen nicht mehr in den neuen Ausgabepfad gelangen. Der Rücksetzschritt wird vor neuen Bildern auf derselben Warteschlange eingeordnet.
- Wenn der Decoder den Moduswechsel genau zwischen der Abfrage und Übergabe erwischt, nimmt der Renderer das betroffene Originalbild direkt an, statt es als Zwischenbildarbeit zu verlieren. Keine neuen Modi, keine Änderung an Bildaufbereitung, Netzwerk oder HDMI.
- 14 Swift-Checks für die vorhandene Turbo-Policy und Bildübergabe, 8 für die GTA-Policy, Diagnose-Checks sowie Swift-Parsing für Geräte-, Simulator- und Mac-Ziel unter Linux bestanden. Die neue Branch-Prüfung kompiliert ausschließlich den Gerätecode mit Xcode 27, ohne Signierung, IPA-Paketierung oder Release. Ein Start dieser Prüfung ist kein Nachweis eines erfolgreichen Xcode-Laufs oder eines Tests am iPhone.

### Zweite Stabilitätskorrektur: laufende VideoToolbox-Sitzungen
- Ein überholter Modellstart kann nach einer Neuinitialisierung, einem Formatwechsel oder einer Rückkehr zu einer schon geladenen Qualität nicht mehr die aktuelle Sitzung ersetzen. Auch zwei Anforderungen für dasselbe Format werden zeitlich unterschieden.
- Eine ersetzt gewordene Sitzung wird erst beendet, wenn der laufende Verarbeitungsschritt sie nicht mehr benutzt. Abschalten und Fehlerbereinigung warten nicht auf dem Renderpfad auf `endSession()`. Die Probe beim Modellstart fängt denselben VideoToolbox-Ausnahmeweg ab wie die laufende Interpolation.
- Keine neue Bildverarbeitung. Drei zusätzliche Swift-Prüfungen zur Start-/Reset-Reihenfolge; GPU-Verhalten unverändert am Gerät zu prüfen. Der vorhandene Xcode-Workflow ist weiterhin nur eine Kompilierprüfung, ohne Signierung oder IPA.

### R02 vor dem ersten Gerätetest
- Ein ausbleibender VideoToolbox-Callback kann die Frame-Warteschlange nicht unbegrenzt blockieren: 120 ms für eine Interpolation, insgesamt 2 s für die Modellprobe. Nach Ablauf wird der betroffene Interpolator verworfen; Originalbilder laufen weiter. Erneute Modellversuche erst nach explizitem Reset, alte Callbacks bleiben in ihrem alten Auftrag.
- Callback-Selbsttests prüfen Erfolg, Fehler, doppelte, verspätete und fehlende Antworten. Der bestehende Epoch-Test sichert den Moduswechsel und Suspend/Resume ab. Der Paketcheck verlangt ein iOS-arm64-Executable mit Deployment Target 18 und prüft das eingebettete WebRTC-Framework.
- Die frühe unsignierte Test-IPA wurde mit dem iOS-26-SDK gebaut. Sie enthält diese Korrektur nicht. Eine Freigabe als Release Candidate setzt Mac-Tests, den Simulator-Build und den Geräte-Compile mit dem iOS-27-SDK voraus. Der iOS-27-HDMI-Pfad, Hotplug und Audio sind weiterhin auf dem Gerät zu prüfen.

### Notfallpfad bei festhängender Turbo-Warteschlange
- Wenn weiter Originalbilder ankommen, aber die Turbo-Warteschlange 250 ms keinen Frame abgeschlossen hat, nimmt der Renderer Originalbilder über seinen direkten Decoder-Pfad an. Es wird nicht auf eine Rückkehr der blockierten Warteschlange gewartet.
- Ausstehende Zwischenbilder werden beim Umschalten verworfen; verspätete Ergebnisse der alten Ausgabegeneration bleiben ungültig. Für diese Renderer-Instanz bleibt Interpolation nach dem Notfallwechsel aus. Das schützt nicht vor einem systemweiten GPU-Ausfall oder fehlenden Decoderbildern.
- Ein Swift-Test hält die serielle Arbeitswarteschlange absichtlich an und prüft Erkennung, Direktpfad-Entscheidung und Ablehnung alter Ergebnisse. Hardware-Ausgabe weiterhin separat zu prüfen.
