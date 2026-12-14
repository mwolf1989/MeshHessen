# MeshHessen 1.3.0 – Firmware 2.8.4, Knotenverwaltung und Lagebild

Release date: 2026-12-14

> [English version below](#english)

MeshHessen 1.3.0 schließt wieder zum Windows-Client auf (Stand 1.7.4). Die App
unterstützt Meshtastic-Firmware 2.8.4, behält Knoten über einen Nummernwechsel
hinweg, kann Knoten verwalten und bringt viele Verbesserungen für Chat,
Verbindung, Karte und Funk-Echo.

## Neu

- **Knotenverwaltung**: Knoten aus der Node-DB des Funkgeräts löschen,
  ignorieren und den Schlüssel eines Knotens gemeinsam prüfen
  („Schlüssel prüfen“, 🔐).
- **Knoten-Identität**: Namen werden lokal gemerkt. Bekommt ein Knoten mit
  Firmware 2.8 eine neue, schlüsselbasierte Nummer, ziehen Verlauf,
  Einstellungen, Dashboards und Favorit mit.
- **Gerätemeldungen** der Firmware erscheinen in der App, in 49 Arten übersetzt.
- **Nachrichten**: Zeit aus dem Empfangszeitpunkt, Verlauf mit Kontext,
  🔒/🔓 für verschlüsselte Direktnachrichten, 🔏 für signierte und 🤖 für
  automatische Nachrichten. Store-&-Forward-Wiederholungen werden angezeigt,
  doppelte Nachrichten (Funk und MQTT) nur einmal.
- **Chat**: @-Erwähnungen mit Vorschlägen, Emoji-Auswahl mit zuletzt benutzten
  Reaktionen, Chats ausblenden oder löschen, Sprung zur zitierten Nachricht.
- **Knotenliste**: Link-Klasse (direkt, Funk, nur MQTT; 48 Stunden Gedächtnis),
  Spalten für Rolle, SNR und RSSI, Sortierung über die Tabellenköpfe, Filter
  bleiben nach einem Neustart erhalten.
- **Traceroute** mit Rückweg, Abfrage der Nachbartabelle, Kartenebene mit allen
  Funkverbindungen, Richtung zu einem Knoten, eigene Position optional vom
  verbundenen Knoten.
- **Verbindung**: TCP-Favoriten und zuletzt benutzte Adressen, Suche nach
  Knoten im lokalen Netz, Auto-Connect beim Start (abschaltbar), Akku und
  Bluetooth-Signal in der Toolbar, Knoten-Log über Bluetooth.
- **Geräte-Display**: Button in der Toolbar und Fernsteuerung mit Tasten und
  Klicks.
- **Funk-Echo-Lagebild**: Radaransicht der gehörten Pakete auf einer
  abgedunkelten Karte; Anfragen aus dem Rückstau beim Verbinden landen mit
  der richtigen Zeit im Journal.
- **Firmware-Assistent**: zeigt die Version des nRF52-Bootloaders; ESP32-
  Bluetooth-OTA auch bei Verbindung über USB oder TCP (ab Firmware 2.8.4).
- Karte in einem eigenen Fenster, Luftqualitätsebenen auf der Karte, neue Texte
  zur Signatur-Richtlinie, veraltete Modem-Presets gekennzeichnet.

## Verbessert und korrigiert

- Protobufs auf Meshtastic 2.8.4 aktualisiert.
- Hop-Zahl „unbekannt“ wird nicht mehr als 0 gezählt; NodeInfo-Pakete löschen
  keine Namen mehr.
- Beim Trennen bekommt das Gerät ein sauberes `disconnect`; die automatische
  Wiederverbindung gibt nach 15 Versuchen (etwa 7 Minuten) auf.
- Einstellungen an entfernten Knoten gelten erst nach Bestätigung des Knotens
  als gespeichert; eine Zeitüberschreitung ist kein Erfolg mehr.
- Direktnachrichten: Kontakt wird vorher angelegt, Status „weitergeleitet“,
  Längenbudget für PKI-Nachrichten.

## Qualitätssicherung

- 1191 erfolgreiche Swift-Package-Tests in 157 Test-Suites
- Mit Developer ID signierter und von Apple notarisierter Release-Build

## Hinweis

Die neuen Funktionen sind durch Unit-Tests abgedeckt, aber noch nicht auf
echten Geräten getestet. Das gilt besonders für den Nummernwechsel beim Update
auf Firmware 2.8, die Schlüsselprüfung zwischen zwei Geräten und das neue
ESP32-Bluetooth-OTA über USB oder TCP (das Gerät muss dafür in
Bluetooth-Reichweite des Macs sein). Bitte vorher eine Sicherung behalten und
Rückmeldungen melden.

---

## English

MeshHessen 1.3.0 catches up with the Windows client again (as of 1.7.4). The
app supports Meshtastic firmware 2.8.4, keeps nodes across a number change,
can manage nodes and brings many improvements to chat, connection, map and
Funk-Echo.

## New

- **Node management**: delete nodes from the radio's NodeDB, ignore them and
  verify a node's key together ("Verify Key", 🔐).
- **Node identity**: names are remembered locally. When a node gets a new,
  key-based number with firmware 2.8, its history, settings, dashboards and
  favourite move along.
- **Device notifications** from the firmware are shown in the app, 49 types
  translated.
- **Messages**: time from when the packet was received, history with context,
  🔒/🔓 for encrypted direct messages, 🔏 for signed and 🤖 for automated
  messages. Store & Forward replays are shown, and duplicate messages (radio
  and MQTT) only once.
- **Chat**: @-mentions with suggestions, emoji picker with recent reactions,
  hide or delete chats, jump to the quoted message.
- **Node list**: link class (direct, radio, MQTT only; 48-hour memory), role,
  SNR and RSSI columns, sorting by table header, filters kept across restarts.
- **Traceroute** with the return path, neighbour-table request, a map layer
  with all radio links, bearing to a node, own position optionally from the
  connected node.
- **Connection**: TCP favourites and recent hosts, search for nodes on the
  local network, auto-connect at launch (optional), battery and Bluetooth
  signal in the toolbar, node log over Bluetooth.
- **Device display**: toolbar button and remote control with keys and clicks.
- **Funk-Echo situation map**: radar view of heard packets on a dimmed map;
  requests from the backlog at connect are journalled with their real time.
- **Firmware assistant**: shows the nRF52 bootloader version; ESP32 Bluetooth
  OTA also over a USB or TCP connection (firmware 2.8.4 or newer).
- Map in its own window, air-quality map layers, new signature-policy texts,
  deprecated modem presets marked.

## Improved and fixed

- Protobufs updated to Meshtastic 2.8.4.
- An unknown hop count is no longer counted as 0; NodeInfo packets no longer
  erase names.
- Disconnecting sends the device a proper `disconnect`; automatic reconnect
  gives up after 15 attempts (about 7 minutes).
- Remote node settings only count as saved once the node confirms them; a
  timeout is no longer a success.
- Direct messages: the contact is added first, a "forwarded" state, and a
  length budget for PKI messages.

## Quality assurance

- 1191 passing Swift package tests in 157 test suites
- Release build signed with Developer ID and notarized by Apple

## Note

The new features are covered by unit tests but not yet tested on real devices.
This applies especially to the number change when updating to firmware 2.8,
key verification between two devices and the new ESP32 Bluetooth OTA over USB
or TCP (the device must be within Bluetooth range of the Mac). Please keep a
backup and report any problems.
