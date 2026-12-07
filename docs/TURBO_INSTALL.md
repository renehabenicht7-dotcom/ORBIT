# iGreenLight Turbo: iPhone-Build und Installation

## Build ohne Xcode auf dem alten iMac

Der Workflow **Turbo iOS (unsigned)** ist in R02 auf manuellen Start beschränkt. Ein Upload oder Push erzeugt **keine IPA**. Erst nach ausdrücklicher Freigabe den Build im Fork starten. GitHub zeigt den manuellen Workflow an, sobald er auf dem Default-Branch verfügbar ist; die Entwicklungsfassung muss dafür nicht vorab gemergt werden. Der Runner `xcode-27` prüft das iOS-27-SDK für die HDMI-Szenen-API. Keine Apple-Zugangsdaten in GitHub hinterlegen.

Nach einem grünen Lauf findest du unten unter **Artifacts** den Download **iGreenLight-Turbo-unsigned**. GitHub packt ihn als ZIP; darin liegen die einzelne `.ipa` und `SHA256SUMS.txt`. Die Bundle-ID `app.igreenlight.turbo` trennt Turbo von der Originalvariante. Verwende beim Signieren nicht die Bundle-ID der Original-App.

## Auf dem iPhone installieren

Die IPA ist absichtlich **unsigniert**. Sie lässt sich nicht durch Antippen installieren. Lokal mit der eigenen Apple-ID signieren, nie Apple-Zugangsdaten oder Zertifikate in GitHub hinterlegen. [SideStore](https://docs.sidestore.io/docs/installation/prerequisites) ist eine Option, wenn der Mac den Signier-Client unterstützt: Die Ersteinrichtung braucht einen Computer, danach kann SideStore auf dem iPhone erneuern. Alternativ unterstützt [Sideloadly](https://sideloadly.io/faq) das lokale Signieren einer IPA am Computer. Prüfe bei beiden vorab die aktuelle Kompatibilität mit deiner macOS- und iOS-Version. Kostenlose Apple-Personal-Team-Profile [laufen nach sieben Tagen ab](https://developer.apple.com/help/account/basics/about-your-developer-account) und müssen erneuert werden. Falls iOS beim Start danach fragt, den Entwicklermodus auf dem iPhone bestätigen.

Wer einen kompatiblen Mac mit Xcode hat, kann alternativ das Projekt öffnen, das Schema `iGreenLight-iOS` und das verbundene iPhone auswählen und mit dem eigenen Development Team direkt bauen und starten.

**Starten:** Auf dem iPhone in **GTA VI TV Mode** die Xbox wählen und **Verbinden & spielen** drücken. Der erkannte TV bekommt das Spielbild automatisch; nach Ausstecken bleibt das iPhone als Anzeige. **Diagnose & Vergleich** im Spielmenü bietet dieselbe Streaming-Kette ohne Zwischenbilder und einen exportierbaren Kurzbericht.

**Geräteabnahme:** Die Workflow-Prüfung validiert das Buildpaket, nicht die Installation oder Leistung auf einem iPhone. Vor Nutzung mit Xbox und TV einmal iPhone-Start, Controller, HDMI-Hotplug und Ton prüfen. Vor einem Kauf von Hardware oder kostenpflichtigen Diensten zuerst mit vorhandener Ausrüstung testen.
