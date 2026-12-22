# MeshHessen 1.3.2 – Abstürze und hängende Verbindungen behoben

Release date: 2026-12-22

> [English version below](#english)

MeshHessen 1.3.2 ist ein Bugfix-Release. Es behebt zwei Abstürze, hängende
Verbindungen über TCP und MQTT, überlappende Kacheln im Dashboard und viele
kleinere Fehler. Außerdem ist die Toolbar ruhiger. Die Version 1.3.1 war nur
kurz online und ist vollständig enthalten.

## Das ändert sich

- **Toolbar**: Die Statusanzeigen haben den gleichen Stil wie die Schaltflächen
  daneben. Ein kleiner farbiger Punkt zeigt den Zustand; ohne Daten ist das
  Symbol abgedunkelt. Punkt und Text der Verbindungsanzeige halten Abstand zum
  Rand, und in schmalen Fenstern verschwinden zuerst die Statusanzeigen statt der
  Schaltflächen.
- **Virtual Node**: „Admin-Befehle von Clients blockieren“ ist jetzt an, solange
  du es nicht selbst eingestellt hast. Dann sehen verbundene Apps auch keine
  privaten Schlüssel und Passwörter. Wer den Knoten über den Virtual Node
  konfiguriert, schaltet die Sperre in den Einstellungen aus. Eine Anmeldung
  gibt es weiterhin nicht: Nutze den Virtual Node nur in einem Netz, dem du
  vertraust.
- **MQTT-Proxy**: Abonniert werden nur noch Kanäle mit eingeschaltetem Downlink
  und nicht mehr der gesamte Verkehr des Brokers.
- **CSV-Export**: Texte, die mit `=`, `+`, `-` oder `@` beginnen, bekommen ein
  Hochkomma vorangestellt. Sonst führt eine Tabellen-App sie als Formel aus.
- **Kartenstil als Ersatz**: Die Einstellung hatte keine Wirkung und ist entfernt.

## Korrigiert

- **Absturz durch Funkpakete**: Ein fehlerhaftes Routing-Paket aus dem Mesh
  konnte die App abstürzen lassen. Solche Pakete gelten jetzt als unbekannter
  Fehler und nie als zugestellt.
- **Absturz durch Links**: Ein `meshhessen://`-Link mit einem doppelten
  Parameter ließ die App abstürzen.
- **TCP/WiFi**: War der Knoten nicht erreichbar, blieb die App beim Verbinden
  hängen, und die automatische Wiederverbindung lief nicht weiter. Ein Versuch
  endet jetzt nach spätestens 10 Sekunden.
- **MQTT-Proxy**: War der Broker nicht erreichbar, hing der Proxy ohne neuen
  Versuch. Er versucht es jetzt erneut und lässt sich jederzeit beenden.
- **Bluetooth**: Der Timer einer abgeschlossenen Übertragung konnte die nächste
  mit einer falschen Zeitüberschreitung abbrechen.
- **Knoten speichern**: Knotendaten konnten während einer Änderung gelesen und
  dadurch falsch gespeichert werden.
- **Dashboard**: Kacheln überlappen sich nicht mehr, und die oberste rutscht
  nicht mehr unter die Toolbar (#105).
- **Verbindungen**: Ein abgebrochener oder überholter Verbindungsversuch stört
  die nächste Verbindung nicht mehr. Bluetooth verbindet sich nur noch mit dem
  gewählten Gerät.
- **Start**: Ein langer Nachrichtenverlauf und viele Knoten laden deutlich
  schneller.
- **Karte**: Unmögliche Positionen werden ignoriert, fehlende Kacheln nach einer
  Woche neu angefragt, und die Vektorkarte lädt nach einem Absturz neu. Pakete
  mit mehr als 65.535 Kacheln oder 4 GB lassen sich exportieren und importieren.
- **Wegpunkte**: Gelöschte Wegpunkte kommen nicht zurück, und eine beschädigte
  Datei verhindert das Speichern nicht mehr.
- **Signalverlauf**: Werte weitergeleiteter Pakete und aus MQTT zählen nicht mehr
  als Signal des Knotens. Vorhandene falsche Werte werden einmalig entfernt.
- **Gerätekonfiguration**: Schlägt das Speichern fehl, bleibt der Knoten nicht im
  Bearbeitungsmodus.
- **Firmware-Update**: Sind mehrere Geräte im DFU-Modus in Reichweite, bricht das
  Update ab, statt das stärkste Signal zu nehmen. Ein abgebrochenes WLAN-Update
  verbindet sich nicht mehr zu früh neu.
- **Kioskmodus**: Ein verweigerter Schlüsselbund-Zugriff öffnet die Sperre nicht
  mehr. Nach fünf falschen Passwörtern gibt es eine Wartezeit, und ein gesperrtes
  SOS gilt auch für Kurzbefehle.
- **Nachrichten**: „Alle Kanäle“ zählt sichtbare Nachrichten nicht als ungelesen.
  Mehrzeilige Nachrichten bleiben im Protokoll zusammen, und mehrere Fenster
  spielen den Ton nur einmal.
- **Fehlermeldungen**: Die App meldet eine Datenbank, die sich nicht öffnen lässt,
  und eine fehlgeschlagene Update-Prüfung.

## Qualitätssicherung

- 1224 erfolgreiche Swift-Package-Tests in 166 Test-Suites
- Mit Developer ID signierter und von Apple notarisierter Release-Build

## Hinweis

Die Korrekturen sind durch automatische Tests abgedeckt, aber noch nicht auf
echten Geräten getestet. Das gilt besonders für Bluetooth, USB und
Firmware-Updates. Bitte Probleme melden.

---

## English

MeshHessen 1.3.2 is a bugfix release. It fixes two crashes, hanging TCP and MQTT
connections, overlapping dashboard tiles and many smaller problems. The toolbar is
also calmer. Version 1.3.1 was online only briefly and is fully included.

## What changes

- **Toolbar**: the status indicators have the same style as the buttons next to
  them. A small coloured dot shows the state; without data the symbol is dimmed.
  The connection status keeps a distance from the edge, and in narrow windows the
  status indicators disappear first, not the buttons.
- **Virtual Node**: "Block admin commands from clients" is now on unless you have set it
  yourself. Connected apps then cannot see private keys and passwords either.
  To configure the node through the Virtual Node, turn the block off in the
  settings. There is still no login: use the Virtual Node only in a network you
  trust.
- **MQTT proxy**: it subscribes only to channels with downlink enabled and no
  longer to all traffic of the broker.
- **CSV export**: text starting with `=`, `+`, `-` or `@` gets a leading
  apostrophe. Otherwise a spreadsheet app runs it as a formula.
- **Fallback map style**: the setting had no effect and is gone.

## Fixed

- **Crash caused by radio packets**: a malformed routing packet from the mesh
  could crash the app. Such packets now count as an unknown error and never as
  delivered.
- **Crash caused by links**: a `meshhessen://` link with a repeated parameter
  crashed the app.
- **TCP/WiFi**: when the node was unreachable, the app got stuck connecting and
  automatic reconnect stopped. An attempt now ends after 10 seconds at most.
- **MQTT proxy**: when the broker was unreachable, the proxy hung without
  trying again. It now retries and can be stopped at any time.
- **Bluetooth**: the timer of a finished transfer could end the next one with a
  false timeout.
- **Saving nodes**: node data could be read during a change and therefore be
  stored incorrectly.
- **Dashboard**: tiles no longer overlap, and the top one no longer slides
  under the toolbar (#105).
- **Connections**: a cancelled or outdated attempt no longer disturbs the next
  connection. Bluetooth connects only to the chosen device.
- **Start-up**: a long message history and many nodes load much faster.
- **Map**: impossible positions are ignored, missing tiles are requested again
  after a week, and the vector map reloads after a crash. Packages with more than
  65,535 tiles or 4 GB can be exported and imported.
- **Waypoints**: deleted waypoints stay deleted, and a damaged file no longer
  prevents saving.
- **Signal history**: values of relayed packets and from MQTT no longer count as
  the node's signal. Wrong values already stored are removed once.
- **Device configuration**: when saving fails, the node no longer stays in edit
  mode.
- **Firmware update**: with several devices in DFU mode in range, the update stops
  instead of taking the strongest signal. A cancelled Wi-Fi update no longer
  reconnects too early.
- **Kiosk mode**: refusing Keychain access no longer opens the lock. After five
  wrong passwords there is a delay, and a locked SOS also applies to Shortcuts.
- **Messages**: "All Channels" no longer counts visible messages as unread.
  Messages with several lines stay together in the log, and several windows play
  the sound only once.
- **Error messages**: the app reports a database that cannot be opened and a
  failed update check.

## Quality assurance

- 1224 passing Swift package tests in 166 test suites
- Release build signed with Developer ID and notarized by Apple

## Note

The fixes are covered by automated tests but not yet tested on real devices.
This applies especially to Bluetooth, USB and firmware updates. Please report
any problems.
