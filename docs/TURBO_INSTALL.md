# iGreenLight Turbo: iPhone-Build und Installation

## Build ohne Xcode auf dem alten iMac

Der Workflow **Turbo iOS (unsigned)** baut auf einem GitHub-Runner `xcode-27` den iPhone-Gerätebuild mit dem vorhandenen Skript `scripts/make-ipa.sh`. Er läuft beim Push auf einen `turbo/…`-Branch und, sobald der Workflow auf dem Default-Branch des eigenen Repositories liegt, manuell über **Actions → Turbo iOS (unsigned) → Run workflow**. Auf dem eigenen Fork gegebenenfalls zuerst Actions aktivieren. Der Workflow erstellt keinen öffentlichen Release und braucht keine Apple-Zugangsdaten. Der Build prüft das iOS-27-SDK, weil erst dieses die neue HDMI-Szenen-API enthält. Die eingesetzte Xcode- und SDK-Version steht im Buildlog.

Nach einem grünen Lauf findest du unten unter **Artifacts** den Download **iGreenLight-Turbo-unsigned**. GitHub packt ihn als ZIP; darin liegen die einzelne `.ipa` und `SHA256SUMS.txt`. Die Bundle-ID `app.igreenlight.turbo` trennt Turbo von der Originalvariante. Verwende beim Signieren nicht die Bundle-ID der Original-App.

## Auf dem iPhone installieren

Die IPA ist absichtlich **unsigniert**. Sie lässt sich nicht durch Antippen installieren. Lokal mit der eigenen Apple-ID signieren, nie Apple-Zugangsdaten oder Zertifikate in GitHub hinterlegen. [SideStore](https://docs.sidestore.io/docs/installation/prerequisites) ist eine Option, wenn der Mac den Signier-Client unterstützt: Die Ersteinrichtung braucht einen Computer, danach kann SideStore auf dem iPhone erneuern. Alternativ unterstützt [Sideloadly](https://sideloadly.io/faq) das lokale Signieren einer IPA am Computer. Prüfe bei beiden vorab die aktuelle Kompatibilität mit deiner macOS- und iOS-Version. Kostenlose Apple-Personal-Team-Profile [laufen nach sieben Tagen ab](https://developer.apple.com/help/account/basics/about-your-developer-account) und müssen erneuert werden. Falls iOS beim Start danach fragt, den Entwicklermodus auf dem iPhone bestätigen.

Wer einen kompatiblen Mac mit Xcode hat, kann alternativ das Projekt öffnen, das Schema `iGreenLight-iOS` und das verbundene iPhone auswählen und mit dem eigenen Development Team direkt bauen und starten.

**Starten:** In den Einstellungen unter **Turbo & frame generation** das Profil **GTA VI · Xbox Series S** anwenden. Es wählt 1080p und Turbo; auf der Konsole bleibt das Spiel unverändert. Für einen direkten Vergleich **Latency** wählen. Während des Spiels ist der HDMI-Schalter unter **Stream Options → Game picture on external display** zu finden.

**Geräteabnahme:** Die Workflow-Prüfung validiert das Buildpaket, nicht die Installation oder Leistung auf einem iPhone. Vor Nutzung mit Xbox und TV einmal iPhone-Start, Controller, HDMI-Hotplug und Ton prüfen. Vor einem Kauf von Hardware oder kostenpflichtigen Diensten zuerst mit vorhandener Ausrüstung testen.
