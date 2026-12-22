import Foundation
import Testing

@testable import MeshHessen

private func hardware(_ architecture: String, supported: Bool = true, target: String = "board") -> DeviceHardware {
    DeviceHardware(
        hwModel: 1,
        hwModelSlug: target.uppercased(),
        platformioTarget: target,
        architecture: architecture,
        activelySupported: supported,
        displayName: target,
        requiresDfu: nil,
        requiresBootloaderUpgradeForOta: nil,
        supportLevel: nil
    )
}

private func facts(
    connected: Bool = true,
    firmware: String? = "2.7.17.abc",
    wifi: Bool = false,
    type: ConnectionType = .serial,
    battery: UInt32? = nil,
    bleAddress: String? = nil
) -> FirmwareDeviceFacts {
    var facts = FirmwareDeviceFacts()
    facts.isConnected = connected
    facts.firmwareVersion = firmware
    facts.wifiConfigured = wifi
    facts.connectionType = type
    facts.batteryLevel = battery
    facts.bleAddress = bleAddress
    return facts
}

private func availability(
    _ method: FirmwareUpdateMethod,
    _ facts: FirmwareDeviceFacts,
    _ hardware: DeviceHardware?
) -> FirmwareMethodAvailability? {
    FirmwareWizardLogic.availableMethods(facts: facts, hardware: hardware).first { $0.method == method }?.availability
}

private func inspection(_ items: [FirmwareInspection.Item]) -> FirmwareInspection {
    FirmwareInspection(items: items, detectedVersion: nil, detectedChip: nil)
}

private let sampleArtifact = FirmwareArtifact(
    url: URL(fileURLWithPath: "/tmp/firmware-board-2.7.26.bin"),
    size: 2_000_000,
    sha256: Data(repeating: 0xAB, count: 32)
)

@Suite("Firmware wizard logic")
struct FirmwareWizardLogicTests {
    // MARK: Method gating

    @Test("ESP32 with firmware 2.7.16 gets no Wi-Fi OTA")
    func espTooOld() {
        let result = availability(.wifiOta, facts(firmware: "2.7.16.1234", wifi: true), hardware("esp32-s3"))
        #expect(result?.isAvailable == false)
        #expect(result?.reason?.contains("2.7.17") == true)
    }

    @Test("ESP32 with 2.7.17 and Wi-Fi configured gets Wi-Fi OTA")
    func espWifi() {
        #expect(availability(.wifiOta, facts(wifi: true), hardware("esp32-s3")) == .available)
        #expect(availability(.uf2, facts(wifi: true), hardware("esp32-s3"))?.isAvailable == false)
    }

    @Test("ESP32 without Wi-Fi config is refused unless the link itself is TCP")
    func espNeedsWifi() {
        #expect(availability(.wifiOta, facts(wifi: false), hardware("esp32"))?.isAvailable == false)
        #expect(availability(.wifiOta, facts(wifi: false, type: .tcp), hardware("esp32")) == .available)
        #expect(FirmwareWizardLogic.showsWebFlasherHint(facts: facts(wifi: false), hardware: hardware("esp32")))
        #expect(!FirmwareWizardLogic.showsWebFlasherHint(facts: facts(wifi: true), hardware: hardware("esp32")))
    }

    @Test("nRF52 gets UF2, not Wi-Fi OTA")
    func nrf52() {
        let options = FirmwareWizardLogic.availableMethods(facts: facts(wifi: true), hardware: hardware("nrf52840"))
        #expect(options.first { $0.method == .uf2 }?.availability == .available)
        #expect(options.first { $0.method == .wifiOta }?.availability.isAvailable == false)
        #expect(FirmwareWizardLogic.defaultMethod(options) == .uf2)
    }

    @Test("RP2040 gets UF2 only")
    func rp2040() {
        let options = FirmwareWizardLogic.availableMethods(facts: facts(wifi: true), hardware: hardware("rp2040"))
        #expect(options.filter { $0.availability.isAvailable }.map(\.method) == [.uf2])
    }

    @Test("Bluetooth OTA: ESP32, Bluetooth connection, firmware 2.7.17 or newer")
    func bluetoothOta() {
        #expect(availability(.bleOta, facts(type: .bluetooth), hardware("esp32-s3")) == .available)
        #expect(availability(.bleOta, facts(firmware: nil, type: .bluetooth), hardware("esp32")) == .available)
        #expect(availability(.bleOta, facts(type: .serial), hardware("esp32"))?.isAvailable == false)
        #expect(availability(.bleOta, facts(wifi: true, type: .tcp), hardware("esp32"))?.isAvailable == false)
        #expect(availability(.bleOta, facts(firmware: "2.7.16.1", type: .bluetooth), hardware("esp32"))?.reason?.contains("2.7.17") == true)
        #expect(availability(.bleOta, facts(type: .bluetooth), hardware("nrf52840"))?.isAvailable == false)
        #expect(availability(.bleOta, facts(connected: false, type: .bluetooth), hardware("esp32"))?.isAvailable == false)
    }

    @Test("Bluetooth OTA over USB or TCP needs the Bluetooth address firmware 2.8.4 reports")
    func bluetoothOtaWithoutBluetoothLink() {
        let address = "AA:BB:CC:DD:EE:12"
        #expect(availability(.bleOta, facts(firmware: "2.8.4.abc", type: .serial, bleAddress: address), hardware("esp32-s3")) == .available)
        #expect(availability(.bleOta, facts(firmware: "2.8.4.abc", type: .tcp, bleAddress: address), hardware("esp32")) == .available)
        let serial = availability(.bleOta, facts(firmware: "2.8.2.abc", type: .serial), hardware("esp32-s3"))
        #expect(serial?.isAvailable == false)
        #expect(serial?.reason?.contains("2.8.4") == true)
        #expect(availability(.bleOta, facts(firmware: "2.8.2.abc", type: .tcp), hardware("esp32"))?.isAvailable == false)
        #expect(availability(.bleOta, facts(type: .serial, bleAddress: address), hardware("nrf52840"))?.isAvailable == false)
        #expect(availability(.bleOta, facts(connected: false, type: .serial, bleAddress: address), hardware("esp32"))?.isAvailable == false)

        // nRF52 Bluetooth DFU stays bound to a Bluetooth link (bonded trigger); USB has UF2.
        let dfu = availability(.bleDfu, facts(firmware: "2.8.4.abc", type: .serial, bleAddress: address), hardware("nrf52840"))
        #expect(dfu?.isAvailable == false)
        #expect(dfu?.reason?.contains("UF2") == true)

        // ESP32 on USB without Wi-Fi: Bluetooth OTA replaces the web-flasher hint and becomes the default.
        let usb = facts(firmware: "2.8.4.abc", type: .serial, bleAddress: address)
        #expect(!FirmwareWizardLogic.showsWebFlasherHint(facts: usb, hardware: hardware("esp32-s3")))
        #expect(FirmwareWizardLogic.showsWebFlasherHint(facts: facts(firmware: "2.8.4.abc", type: .serial), hardware: hardware("esp32-s3")))
        let options = FirmwareWizardLogic.availableMethods(facts: usb, hardware: hardware("esp32-s3"))
        #expect(FirmwareWizardLogic.defaultMethod(options) == .bleOta)
    }

    @Test("Bluetooth DFU: nRF52 over Bluetooth, or recovery without a connection")
    func bluetoothDfu() {
        #expect(availability(.bleDfu, facts(type: .bluetooth), hardware("nrf52840")) == .available)
        #expect(availability(.bleDfu, facts(type: .serial), hardware("nrf52840"))?.isAvailable == false)
        #expect(availability(.bleDfu, facts(type: .bluetooth), hardware("esp32"))?.isAvailable == false)
        #expect(availability(.bleDfu, facts(connected: false), nil) == .available)
        let options = FirmwareWizardLogic.availableMethods(facts: facts(type: .bluetooth), hardware: hardware("nrf52840"))
        #expect(FirmwareWizardLogic.defaultMethod(options) == .bleDfu)
    }

    @Test("ESP32 over Bluetooth defaults to Bluetooth OTA when Wi-Fi is not configured")
    func espBluetoothDefault() {
        let options = FirmwareWizardLogic.availableMethods(facts: facts(type: .bluetooth), hardware: hardware("esp32-s3"))
        #expect(FirmwareWizardLogic.defaultMethod(options) == .bleOta)
        let wifiOptions = FirmwareWizardLogic.availableMethods(facts: facts(wifi: true, type: .bluetooth), hardware: hardware("esp32-s3"))
        #expect(FirmwareWizardLogic.defaultMethod(wifiOptions) == .wifiOta)
    }

    @Test("Not connected: Bluetooth DFU and UF2 (recovery mode)")
    func recovery() {
        let options = FirmwareWizardLogic.availableMethods(facts: facts(connected: false), hardware: nil)
        #expect(options.filter { $0.availability.isAvailable }.map(\.method) == [.bleDfu, .uf2])
    }

    private static let flagged = DeviceHardware(
        hwModel: 1,
        hwModelSlug: "T_ECHO",
        platformioTarget: "t-echo",
        architecture: "nrf52840",
        activelySupported: true,
        displayName: "T-Echo",
        requiresDfu: true,
        requiresBootloaderUpgradeForOta: true,
        supportLevel: nil
    )

    @Test("Bootloader-upgrade warning only for flagged hardware and Bluetooth DFU")
    func bootloaderWarning() {
        let flagged = Self.flagged
        #expect(FirmwareWizardLogic.needsBootloaderUpgradeWarning(hardware: flagged, method: .bleDfu, bootloader: nil))
        #expect(!FirmwareWizardLogic.needsBootloaderUpgradeWarning(hardware: flagged, method: .uf2, bootloader: nil))
        #expect(!FirmwareWizardLogic.needsBootloaderUpgradeWarning(
            hardware: hardware("nrf52840"),
            method: .bleDfu,
            bootloader: nil
        ))

        var input = FirmwarePreflightInput()
        input.hardware = flagged
        input.method = .bleDfu
        input.facts = facts(type: .bluetooth)
        let items = FirmwareWizardLogic.preflightItems(input)
        #expect(items.contains { $0.level == .warning && $0.text.contains("bootloader") })
        // A warning never blocks; the missing file does.
        #expect(!FirmwareWizardLogic.canStart(items: items, artifact: nil, inspection: nil))
    }

    @Test("The reported bootloader lifts the warning from 2.6.0 on, not for 0.9.2")
    func bootloaderWarningFollowsReportedVersion() throws {
        let shared = try #require(BootloaderStatus.from(packed: 0x000902, latestTag: "2.6.3"))
        let numbered = try #require(BootloaderStatus.from(packed: 0x020600, latestTag: "2.6.3"))
        let current = try #require(BootloaderStatus.from(packed: 0x020603, latestTag: "2.6.3"))
        let flagged = Self.flagged

        #expect(FirmwareWizardLogic.needsBootloaderUpgradeWarning(hardware: flagged, method: .bleDfu, bootloader: shared))
        #expect(!FirmwareWizardLogic.needsBootloaderUpgradeWarning(hardware: flagged, method: .bleDfu, bootloader: numbered))

        // Device page: warning over Bluetooth while the flag applies, else the offer when one exists.
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: flagged, connectionType: .bluetooth, bootloader: nil) == .warning)
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: flagged, connectionType: .bluetooth, bootloader: shared) == .warning)
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: flagged, connectionType: .bluetooth, bootloader: numbered) == .offer)
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: flagged, connectionType: .bluetooth, bootloader: current) == nil)
        // Over USB the warning does not apply, but a 0.9.2 device still gets the offer.
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: flagged, connectionType: .serial, bootloader: shared) == .offer)
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: flagged, connectionType: .serial, bootloader: nil) == nil)
        #expect(FirmwareWizardLogic.bootloaderNotice(hardware: hardware("esp32"), connectionType: .bluetooth, bootloader: nil) == nil)

        // Pre-flight: the warning row follows the reported bootloader.
        var input = FirmwarePreflightInput()
        input.hardware = flagged
        input.method = .bleDfu
        input.facts = facts(type: .bluetooth)
        input.bootloader = numbered
        #expect(!FirmwareWizardLogic.preflightItems(input).contains { $0.level == .warning && $0.text.contains("bootloader") })
        input.bootloader = shared
        #expect(FirmwareWizardLogic.preflightItems(input).contains { $0.level == .warning && $0.text.contains("bootloader") })
    }

    @Test("Version verdicts")
    func verdicts() {
        #expect(FirmwareWizardLogic.versionVerdict(current: "2.7.15.aaa", selected: "2.7.26.bbb") == .upgrade)
        #expect(FirmwareWizardLogic.versionVerdict(current: "2.7.26.aaa", selected: "2.7.26.bbb") == .same)
        #expect(FirmwareWizardLogic.versionVerdict(current: "2.7.26", selected: "2.6.11") == .downgrade)
        #expect(FirmwareWizardLogic.versionVerdict(current: nil, selected: "2.6.11") == .unknown)
    }

    @Test("Prefetch kinds per architecture")
    func prefetchKinds() {
        #expect(FirmwareWizardLogic.prefetchKinds(for: hardware("esp32-s3")) == [.espOtaBin])
        #expect(FirmwareWizardLogic.prefetchKinds(for: hardware("nrf52840")) == [.nrfOtaZip, .uf2])
        #expect(FirmwareWizardLogic.prefetchKinds(for: hardware("rp2040")) == [.uf2])
        #expect(FirmwareWizardLogic.prefetchKinds(for: hardware("stm32")).isEmpty)
    }

    @Test("Unknown hardware falls back to a guessed architecture")
    func resolveUnknown() {
        var deviceFacts = facts()
        deviceFacts.hwModelName = "HELTEC_V3"
        deviceFacts.pioEnv = "heltec-v3"
        let resolved = FirmwareWizardLogic.resolveDevice(facts: deviceFacts, catalog: nil)
        #expect(resolved.fromCatalog == false)
        #expect(resolved.hardware?.isEsp32 == true)
        #expect(resolved.hardware?.effectiveTarget == "heltec-v3")
        #expect(FirmwareWizardLogic.resolveDevice(facts: facts(connected: false), catalog: nil).hardware == nil)
    }

    // MARK: Pre-flight

    private func input(
        facts deviceFacts: FirmwareDeviceFacts = facts(wifi: true),
        inspection fileInspection: FirmwareInspection? = inspection([.nameOk(target: "board")]),
        selectedVersion: String? = "2.7.26.abc"
    ) -> FirmwarePreflightInput {
        var input = FirmwarePreflightInput()
        input.hardware = hardware("esp32-s3")
        input.hardwareFromCatalog = true
        input.method = .wifiOta
        input.facts = deviceFacts
        input.selectedVersion = selectedVersion
        input.artifact = sampleArtifact
        input.inspection = fileInspection
        return input
    }

    @Test("A clean pre-flight allows the start")
    func cleanPreflight() {
        let items = FirmwareWizardLogic.preflightItems(input())
        #expect(!items.contains { $0.level == .error })
        #expect(FirmwareWizardLogic.canStart(items: items, artifact: sampleArtifact, inspection: inspection([])))
    }

    @Test("Battery at 20 % without external power is a warning")
    func lowBattery() {
        let items = FirmwareWizardLogic.preflightItems(input(facts: facts(wifi: true, battery: 20)))
        #expect(items.contains { $0.level == .warning && $0.text.contains("20 %") })
        #expect(!items.contains { $0.level == .error })
        let powered = FirmwareWizardLogic.preflightItems(input(facts: facts(wifi: true, battery: 101)))
        #expect(!powered.contains { $0.level == .warning })
    }

    @Test("An inspector error blocks the start")
    func inspectorErrorBlocks() {
        let bad = inspection([.chipMismatch(found: "ESP32", expected: "ESP32-S3")])
        let items = FirmwareWizardLogic.preflightItems(input(inspection: bad))
        #expect(items.contains { $0.level == .error })
        #expect(!FirmwareWizardLogic.canStart(items: items, artifact: sampleArtifact, inspection: bad))
        // Even if the rows were somehow clean, the inspection itself still blocks.
        #expect(!FirmwareWizardLogic.canStart(items: [], artifact: sampleArtifact, inspection: bad))
    }

    @Test("No inspection, no artifact or a download error block the start")
    func missingFileBlocks() {
        let unchecked = FirmwareWizardLogic.preflightItems(input(inspection: nil))
        #expect(unchecked.contains { $0.level == .error })
        #expect(!FirmwareWizardLogic.canStart(items: [], artifact: sampleArtifact, inspection: nil))
        #expect(!FirmwareWizardLogic.canStart(items: [], artifact: nil, inspection: inspection([])))

        var failed = input()
        failed.artifact = nil
        failed.fileError = "Download failed: 404"
        #expect(FirmwareWizardLogic.preflightItems(failed).contains { $0 == .error("Download failed: 404") })
    }

    @Test("A downgrade is a warning")
    func downgrade() {
        let items = FirmwareWizardLogic.preflightItems(input(facts: facts(firmware: "2.7.26.abc", wifi: true), selectedVersion: "2.6.11.def"))
        #expect(items.contains { $0.level == .warning && $0.text.contains("2.6.11") })
        #expect(!items.contains { $0.level == .error })
    }

    @Test("An unavailable method is an error row")
    func unavailableMethod() {
        var blocked = input()
        blocked.methodAvailability = .unavailable("Only for ESP32 devices.")
        #expect(FirmwareWizardLogic.preflightItems(blocked).contains { $0.level == .error })
    }

    @Test("Unsupported hardware and missing release target are warnings")
    func softWarnings() {
        var soft = input()
        soft.hardware = hardware("esp32-s3", supported: false)
        soft.releaseHasTarget = false
        let items = FirmwareWizardLogic.preflightItems(soft)
        #expect(items.filter { $0.level == .warning }.count == 2)
    }
}

// MARK: - Session gate with a fake host (no device, no network)

@MainActor
private final class FakeFirmwareHost: FirmwareUpdateHost {
    var firmwareDeviceFacts = FirmwareDeviceFacts()
    var firmwareUpdateConnectionTarget: (type: ConnectionType, parameters: ConnectionParameters)?
    var firmwareClientNotificationHandler: ((String) -> Void)?
    var reconnectedFirmwareVersion: String?
    var beginCount = 0
    var endCount = 0
    var otaRequests = 0
    var dfuRequests = 0
    var disconnects = 0
    var backups = 0

    func beginFirmwareUpdate() { beginCount += 1 }
    func endFirmwareUpdate() { endCount += 1 }
    func disconnectForFirmwareUpdate() async -> (type: ConnectionType, parameters: ConnectionParameters)? {
        disconnects += 1
        return firmwareUpdateConnectionTarget
    }
    func reconnectAfterFirmwareUpdate(type: ConnectionType, parameters: ConnectionParameters) async {}
    func sendFirmwareOtaRequest(mode: UnifiedOta.Mode, sha256: Data) async -> Bool { otaRequests += 1; return true }
    func sendFirmwareEnterDfu() async -> Bool { dfuRequests += 1; return true }
    func exportFirmwareBackup() async throws -> ConfigBackupFile {
        backups += 1
        throw CancellationError()
    }

    var anythingSent: Bool { beginCount + otaRequests + dfuRequests + disconnects + backups > 0 }
}

@MainActor
@Suite("Firmware update session gate")
struct FirmwareUpdateSessionGateTests {
    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-FwSession-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func uf2File(in directory: URL, valid: Bool) throws -> URL {
        let url = directory.appendingPathComponent("firmware-rak4631-2.7.26.uf2")
        var block = Data(count: 512)
        if valid {
            func put(_ value: UInt32, _ offset: Int) {
                for index in 0..<4 { block[offset + index] = UInt8((value >> (8 * UInt32(index))) & 0xFF) }
            }
            put(FirmwareFileInspector.uf2MagicStart0, 0)
            put(FirmwareFileInspector.uf2MagicStart1, 4)
            put(FirmwareFileInspector.uf2FlagFamilyId, 8)
            put(0x26000, 12)
            put(UF2Family.nrf52840, 28)
        }
        try block.write(to: url)
        return url
    }

    private func makeSession(_ host: FakeFirmwareHost, cache: URL) -> FirmwareUpdateSession {
        let client = StubFirmwareHTTPClient(responses: [:], error: URLError(.notConnectedToInternet))
        return FirmwareUpdateSession(
            host: host,
            catalogService: FirmwareCatalogService(httpClient: client, cacheDirectory: cache),
            retriever: FirmwareRetriever(httpClient: client, cacheDirectory: cache)
        )
    }

    @Test("A file the inspector rejects is never transmitted")
    func inspectorErrorNeverTransmits() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        let session = makeSession(host, cache: directory.appendingPathComponent("cache"))
        session.method = .uf2
        session.selectSource(.local)
        session.step = .firmware
        session.selectLocalFile(try uf2File(in: directory, valid: false))
        #expect(session.localInspection?.hasErrors == true)
        #expect(!session.canGoNext)

        await session.runPreflight()
        #expect(session.inspection?.hasErrors == true)
        #expect(session.preflightItems.contains { $0.level == .error })
        #expect(!session.canStart)
        #expect(!session.startConfirmed())
        await session.run()

        #expect(!host.anythingSent)
        #expect(session.outcome == .failure(FirmwareUpdateError.notReady.localizedDescription))
    }

    @Test("A DFU package the inspector rejects is never transmitted over Bluetooth")
    func badDfuPackageNeverTransmits() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        host.firmwareDeviceFacts.isConnected = true
        host.firmwareDeviceFacts.connectionType = .bluetooth
        host.firmwareUpdateConnectionTarget = (.bluetooth, .bluetooth(deviceAddress: UUID().uuidString, deviceName: "Node"))
        let session = makeSession(host, cache: directory.appendingPathComponent("cache"))
        session.method = .bleDfu
        session.selectSource(.local)
        session.step = .firmware
        let zip = directory.appendingPathComponent("firmware-rak4631-2.7.26-ota.zip")
        try Data("not a zip".utf8).write(to: zip)
        session.selectLocalFile(zip)
        #expect(session.localInspection?.hasErrors == true)

        await session.runPreflight()
        #expect(!session.canStart)
        #expect(!session.startConfirmed())
        await session.run()
        #expect(!host.anythingSent)
        #expect(!session.linkReleased)
    }

    @Test("Without a pre-flight nothing can start")
    func noPreflightNoStart() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        let session = makeSession(host, cache: directory)
        session.method = .wifiOta
        #expect(!session.canStart)
        #expect(!session.startConfirmed())
        #expect(!host.anythingSent)
    }

    @Test("A clean UF2 file passes the gate (recovery mode, nothing started)")
    func validFilePassesGate() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        let session = makeSession(host, cache: directory.appendingPathComponent("cache"))
        session.method = .uf2
        session.selectSource(.local)
        session.step = .firmware
        session.selectLocalFile(try uf2File(in: directory, valid: true))
        #expect(session.localInspection?.hasErrors == false)
        #expect(session.canGoNext)

        await session.runPreflight()
        #expect(session.canStart)
        #expect(!host.anythingSent)
    }

    // MARK: Bluetooth OTA without a Bluetooth link

    /// An ESP32 app image (ESP32 chip, app descriptor) named for the guessed "heltec-v3" target.
    private func espImage(in directory: URL) throws -> URL {
        var image = Data(count: 1024)
        image[0] = FirmwareFileInspector.espImageMagic
        image[1] = 3
        let magic = FirmwareFileInspector.espAppDescriptorMagic
        for index in 0..<4 { image[0x20 + index] = UInt8((magic >> (8 * UInt32(index))) & 0xFF) }
        let version = Data("2.8.4.abc1234".utf8)
        image.replaceSubrange(0x30..<(0x30 + version.count), with: version)
        let project = Data("firmware".utf8)
        image.replaceSubrange(0x50..<(0x50 + project.count), with: project)
        let url = directory.appendingPathComponent("firmware-heltec-v3-2.8.4.abc1234.bin")
        try image.write(to: url)
        return url
    }

    /// ESP32 over USB on firmware 2.8.4 (reports its BLE address), Bluetooth OTA selected and pre-flight passed.
    private func usbBleOtaSession(
        _ host: FakeFirmwareHost,
        directory: URL,
        bluetoothCheck: @escaping @MainActor () async throws -> Void
    ) async throws -> FirmwareUpdateSession {
        host.firmwareDeviceFacts.isConnected = true
        host.firmwareDeviceFacts.connectionType = .serial
        host.firmwareDeviceFacts.firmwareVersion = "2.8.4.abc1234"
        host.firmwareDeviceFacts.hwModelName = "HELTEC_V3"
        host.firmwareDeviceFacts.pioEnv = "heltec-v3"
        host.firmwareDeviceFacts.bleAddress = "AA:BB:CC:DD:EE:12"
        host.firmwareUpdateConnectionTarget = (.serial, .serial(portName: "/dev/cu.usbmodem1"))
        let session = makeSession(host, cache: directory.appendingPathComponent("cache"))
        session.ensureBluetoothAvailable = bluetoothCheck
        await session.loadCatalog()
        #expect(session.hardware?.isEsp32 == true)
        #expect(session.methodOptions.first { $0.method == .bleOta }?.availability == .available)
        session.method = .bleOta
        session.selectSource(.local)
        session.step = .firmware
        session.selectLocalFile(try espImage(in: directory))
        #expect(session.localInspection?.hasErrors == false)
        await session.runPreflight()
        session.backupFirst = false
        #expect(session.canStart)
        return session
    }

    @Test("Bluetooth OTA over USB: nothing is sent while Bluetooth is not allowed, update mode ends")
    func bluetoothUnavailableSendsNothing() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        var checks = 0
        let session = try await usbBleOtaSession(host, directory: directory) {
            checks += 1
            throw BluetoothAccessError.notAuthorized
        }
        #expect(session.esp32LoaderCriteria.preferredNames == ["Meshtastic_EE10", "Meshtastic_EE11", "Meshtastic_EE12"])
        #expect(session.esp32LoaderCriteria.peripheralIDs.isEmpty)

        await session.run()

        #expect(checks == 1)
        #expect(host.otaRequests == 0)
        #expect(host.disconnects == 0)
        #expect(host.beginCount == 1)
        #expect(host.endCount == 1)
        #expect(!session.linkReleased)
        #expect(!session.showsBluetoothPairingHint)
        #expect(host.firmwareClientNotificationHandler == nil)
        #expect(session.outcome == .failure(BluetoothAccessError.notAuthorized.localizedDescription))
        #expect(session.outcome.map { if case .failure(let text) = $0 { text.contains("Privacy") } else { false } } == true)
    }

    @Test("Bluetooth OTA over USB: a cancel during the Bluetooth check sends nothing and ends update mode")
    func cancelDuringBluetoothCheck() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        let session = try await usbBleOtaSession(host, directory: directory) { throw CancellationError() }

        await session.run()

        #expect(host.otaRequests == 0)
        #expect(host.disconnects == 0)
        #expect(host.endCount == 1)
        #expect(!session.linkReleased)
        #expect(session.outcome == .cancelled)
        session.close()
        #expect(host.endCount == 1)                                    // closing does not end it twice
    }

    @Test("An ESP32 has lost its old firmware once the loader erases")
    func erasedPhases() {
        for phase in [FirmwareTransferPhase.erasing, .uploading(0), .uploading(0.7), .validating] {
            #expect(phase.esp32FirmwareIsErased)
        }
        for phase in [FirmwareTransferPhase.backup, .requestingOta, .searchingLoader, .startingOta] {
            #expect(!phase.esp32FirmwareIsErased)
        }
    }

    @Test("Closing without an active update does not touch link supervision")
    func closeWithoutUpdate() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = FakeFirmwareHost()
        let session = makeSession(host, cache: directory)
        session.close()
        #expect(host.endCount == 0)
    }
}

// MARK: - Link supervision hooks

private final class IdleConnection: ConnectionService {
    let type: ConnectionType = .serial
    var isConnected = true
    var onDataReceived: ((Data) -> Void)?
    var onConnectionStateChanged: ((Bool) -> Void)?
    private(set) var writes = 0

    func connect(parameters: ConnectionParameters) async throws {}
    func disconnect() { isConnected = false }
    func write(_ data: Data) async throws { writes += 1 }
}

@MainActor
@Suite("Firmware update link supervision")
struct FirmwareLinkSupervisionTests {
    @Test("Supervision can be suspended and resumed; resume needs a live link")
    func suspendResume() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-FwSupervision-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)

        service.resumeLinkSupervision()
        #expect(!service.isLinkSupervisionActive)

        let connection = IdleConnection()
        service.connectionService = connection
        service.resumeLinkSupervision()
        #expect(service.isLinkSupervisionActive)

        service.suspendLinkSupervision()
        #expect(!service.isLinkSupervisionActive)

        connection.isConnected = false
        service.resumeLinkSupervision()
        #expect(!service.isLinkSupervisionActive)
        #expect(connection.writes == 0)
    }
}
