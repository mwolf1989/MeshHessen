# MeshHessen 1.2.1 – USB-Verbindung repariert

Release date: 2026-12-01

> [English version below](#english)

MeshHessen 1.2.1 ist ein Bugfix-Release. Die Verbindung über Seriell/USB
funktioniert wieder.

## Korrigiert

- **USB-Verbindung**: Die App wurde ohne die Berechtigung für serielle
  Schnittstellen signiert. Dadurch scheiterte jede Verbindung über Seriell/USB
  mit „Zugriff auf den seriellen Port verweigert“, unabhängig vom Gerät.
- **Absturz beim Verbinden**: Schreibt ein Gerät Log-Text auf die serielle
  Schnittstelle, stürzte die App direkt nach dem Verbinden ab. Betroffen war
  z. B. der LilyGo T5 E-Paper S3 Pro mit InkHUD.
- Die App fordert keinen Zugriff mehr auf den Downloads-Ordner und `/tmp` an.

## Qualitätssicherung

- 793 erfolgreiche Swift-Package-Tests in 102 Test-Suites, darunter neue
  Tests für Datenpakete nach Log-Text
- Verbindung über USB mit einem LilyGo T5 E-Paper S3 Pro (Firmware 2.8.3)
  getestet

---

## English

MeshHessen 1.2.1 is a bugfix release. Serial/USB connections work again.

## Fixed

- **USB connection**: the app was signed without the serial port entitlement,
  so every Serial/USB connection failed with "access to the serial port
  denied", whatever the device.
- **Crash on connect**: a device that writes log text to its serial port
  crashed the app right after connecting, for example the LilyGo T5 E-Paper
  S3 Pro running InkHUD.
- The app no longer requests access to the Downloads folder and `/tmp`.

## Quality assurance

- 793 passing Swift package tests in 102 test suites, including new tests for
  frames that follow log text
- USB connection tested with a LilyGo T5 E-Paper S3 Pro (firmware 2.8.3)
