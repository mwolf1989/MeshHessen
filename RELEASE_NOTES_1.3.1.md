# MeshHessen 1.3.1 – Abstürze und hängende Verbindungen behoben

Release date: 2026-12-21

> [English version below](#english)

MeshHessen 1.3.1 ist ein Bugfix-Release. Es behebt zwei Abstürze, hängende
Verbindungen über TCP und MQTT und überlappende Kacheln im Dashboard.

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

---

## English

MeshHessen 1.3.1 is a bugfix release. It fixes two crashes, hanging TCP and
MQTT connections, and overlapping dashboard tiles.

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
