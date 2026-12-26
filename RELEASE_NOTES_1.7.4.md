# MeshHessen 1.7.4 – Mesh Observatory und neue Bewertung des Netzes

Release date: 2026-12-26

> [English version below](#english)

MeshHessen 1.7.4 bringt den ersten Teil des Mesh Observatory, eine neue
Berechnung für den Zustand des Netzes und viele Korrekturen. Die Nummer springt
von 1.3.2 auf 1.7.4, damit sie zur Zählung des Windows-Clients passt. Versionen
dazwischen gab es für macOS nicht.

## Bitte beachten

- **Feste IP-Adresse neu eingeben**: Frühere Versionen haben eine feste
  IPv4-Adresse, Gateway, Netzmaske und DNS mit vertauschter Reihenfolge an den
  Knoten geschickt. Wer dort mit MeshHessen eine feste IP gespeichert hat, sieht
  sie jetzt verdreht und muss sie einmal neu eingeben.
- **Offline-Karten werden größer**: Vektorkarten enthalten jetzt auch Relief und
  Detail-Ebenen. Ganz Hessen bis Zoom 14 mit Topografie braucht etwa 274.000
  statt 77.000 Kacheln, und für ganz Hessen ist Zoom 15 das Maximum.

## Neu

- **Mesh Observatory**: Ein eigenes Fenster zeigt das beobachtete Netz auf der
  Karte, mit Funkstrecken aus eigenem Empfang, Traceroutes und
  Nachbarschaftsdaten der letzten 24 Stunden bis 90 Tage. Es zeigt Knoten, von
  denen andere abhängen, getrennte Gruppen und Knoten außerhalb des Hop-Limits.
  Du kannst den Ausfall einzelner oder mehrerer Knoten simulieren, und eine Liste
  nennt, wo Handlungsbedarf besteht. Du öffnest es mit einem Klick auf das
  Symbol für die Mesh-Gesundheit oder über das Menü „Darstellung“.
- **Mesh-Gesundheit**: Der Wert folgt jetzt der Berechnung des Windows-Clients und
  besteht aus sechs gewichteten Teilen, etwa Pfadqualität, Empfangsrate und
  Kanalauslastung. Teile ohne Daten zählen nicht mit; die Datenabdeckung steht
  daneben. Ein kritischer Zustand bestimmt die Farbe allein. Direkt nach dem
  Update beruht der Wert auf wenigen Daten.
- **Karte**: Mehrere Knoten am selben Ort sind jetzt ein Pin, etwa „Name +3“. Ein
  Rechtsklick listet sie auf.

## Korrigiert

- **Absturz durch MQTT**: Eine sehr große Nachricht des Brokers ließ die App
  abstürzen.
- **Absturz auf der Umweltkarte**: Ein unsinniger Sensorwert ließ die App
  abstürzen.
- **SOS und Kurzbefehle**: Kurzbefehle meldeten „gesendet“, auch wenn nichts beim
  Funkgerät ankam. Jetzt melden sie einen Fehler.
- **Gelöschter Verlauf**: Gelöschte Nachrichten kamen aus den Textprotokollen
  zurück. Bei ausgeschaltetem Verlauf schreibt die App auch keine Protokolle mehr.
- **Kanäle**: Ein neuer Kanal konnte einen vorhandenen samt Schlüssel
  überschreiben, solange die Kanalliste noch lud.
- **Zustellung**: Eine Bestätigung mit ungültigem Nachweis gilt nicht mehr als
  zugestellt.
- **Nachrichtenlänge**: Direktnachrichten erlauben 220 statt 228 Bytes, bei einer
  Antwort 215. Längere hat der Knoten abgelehnt.
- **Ältere Nachrichten**: Beim Nachladen konnten Nachrichten fehlen.
- **Traceroute**: MQTT steht nur noch an der betroffenen Strecke und nicht mehr an
  jedem Knoten, der einmal über MQTT zu hören war.
- **Neustart des Knotens**: Nach dem Speichern einer Einstellung verbindet sich
  die App über WLAN und USB schneller neu.
- **Offline-Karten**: Fehlen beim Herunterladen Kacheln, zeigt die App das an. Ein
  Abbruch speichert keine unvollständige Karte mehr.
- **Firmware-Update (ESP32)**: Die Hinweise sagen jetzt richtig, dass nach einem
  abgebrochenen Update ein Flashen über USB nötig ist.
- **Aufgeräumt**: Mehrere tausend Zeilen ungenutzter und doppelter Code sind
  entfernt.

## Qualitätssicherung

- 1213 erfolgreiche Swift-Package-Tests in 176 Test-Suites
- Mit Developer ID signierter und von Apple notarisierter Release-Build

## Hinweis

Die Änderungen sind durch automatische Tests abgedeckt, aber noch nicht mit
echten Funkgeräten getestet. Das Observatory ist ganz neu: Rückmeldungen zu
Fenster, Karte und Pins helfen sehr. Der Import der Community-Karte und die
Reichweitenplanung sind noch nicht enthalten.

---

## English

MeshHessen 1.7.4 brings the first part of the Mesh Observatory, a new calculation
of the state of the mesh, and many fixes. The number jumps from 1.3.2 to 1.7.4 to
match the numbering of the Windows client. There were no macOS versions in
between.

## Please note

- **Enter a static IP address again**: earlier versions sent a static IPv4
  address, gateway, netmask and DNS to the node with the bytes reversed. If you
  saved a static IP with MeshHessen, it now shows up reversed and has to be
  entered once more.
- **Offline maps get larger**: vector maps now also contain relief and detail
  layers. All of Hessen up to zoom 14 with topography needs about 274,000 instead
  of 77,000 tiles, and zoom 15 is the maximum for all of Hessen.

## New

- **Mesh Observatory**: a separate window shows the observed network on the map,
  with radio links from your own reception, traceroutes and neighbour data of the
  last 24 hours to 90 days. It shows nodes that others depend on, separate groups
  and nodes beyond the hop limit. You can simulate the failure of one or several
  nodes, and a list names what needs attention. Open it with a click on the mesh
  health symbol or from the View menu.
- **Mesh health**: the score now follows the calculation of the Windows client. It
  has six weighted parts, such as path quality, reception rate and channel
  utilization. Parts without data do not count; the data coverage is shown next to
  the score. A critical condition sets the colour on its own. Right after the
  update the score is based on little data.
- **Map**: several nodes at the same place are now one pin, such as "Name +3". A
  right click lists them.

## Fixed

- **Crash caused by MQTT**: a very large message from the broker crashed the app.
- **Crash on the environment map**: an absurd sensor value crashed the app.
- **SOS and Shortcuts**: shortcuts reported "sent" even when nothing reached the
  radio. They now report an error.
- **Deleted history**: deleted messages came back from the plain-text logs. With
  the history turned off, the app no longer writes logs either.
- **Channels**: a new channel could overwrite an existing one and its key while
  the channel list was still loading.
- **Delivery**: a receipt with an invalid proof no longer counts as delivered.
- **Message length**: direct messages allow 220 instead of 228 bytes, 215 for a
  reply. The node refused longer ones.
- **Older messages**: messages could be missing when loading older ones.
- **Traceroute**: MQTT is marked only on the link concerned, no longer on every
  node that was once heard over MQTT.
- **Node restart**: after saving a setting, the app reconnects faster over Wi-Fi
  and USB.
- **Offline maps**: the app shows when tiles are missing after a download.
  Cancelling no longer saves an incomplete map.
- **Firmware update (ESP32)**: the texts now say correctly that a flash over USB is
  needed after an interrupted update.
- **Cleaned up**: several thousand lines of unused and duplicate code are gone.

## Quality assurance

- 1213 passing Swift package tests in 176 test suites
- Release build signed with Developer ID and notarized by Apple

## Note

The changes are covered by automated tests but not yet tested with real radios.
The Observatory is brand new: feedback on the window, the map and the pins helps a
lot. Import of the community map and coverage planning are not included yet.
