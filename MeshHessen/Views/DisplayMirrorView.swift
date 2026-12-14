import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Model

/// Reassembles display-mirror chunks and holds the latest rendered frame, plus
/// what the device answered to the mirror requests.
@Observable
@MainActor
final class DisplayMirrorModel {
    private(set) var image: CGImage?
    private(set) var pixelWidth = 0
    private(set) var pixelHeight = 0
    /// Only the colour UI (MUI) sends RGB565; it takes taps even without a touch panel.
    private(set) var lastFrameWasRGB565 = false
    /// What went wrong with a mirror request, in plain language; nil when nothing did.
    private(set) var problem: String?
    /// Mirroring may be switched on at the device, so closing the window must switch
    /// it off again. A refusal clears it; any received frame sets it.
    var mirrorStarted = false
    @ObservationIgnored private var assembler = DisplayMirrorAssembler()

    func ingest(frame: Meshtastic_DisplayFrame) {
        guard let rendered = assembler.ingest(frame: frame) else { return }
        lastFrameWasRGB565 = assembler.lastFrameWasRGB565
        show(rendered)
    }

    func ingest(palette: Meshtastic_DisplayPalette) {
        guard let rendered = assembler.ingest(palette: palette) else { return }
        show(rendered)
    }

    func reset() {
        assembler.reset()
        image = nil
        pixelWidth = 0
        pixelHeight = 0
        lastFrameWasRGB565 = false
        problem = nil
        mirrorStarted = false
    }

    /// The device's answer to `set_display_mirror(true)`: a refusal means the stream
    /// is not armed; silence is reported while no frame has arrived (firmware before
    /// 2.8.3 never answers but may still stream).
    func applyMirrorStart(_ outcome: AdminWriteOutcome?) {
        if case .rejected? = outcome {
            mirrorStarted = false
        }
        apply(outcome, quietOnTimeout: false)
    }

    /// Shows what the device answered to a mirror request (Windows `ShowOutcome`).
    /// nil means the request could not be sent at all.
    func apply(_ outcome: AdminWriteOutcome?, quietOnTimeout: Bool) {
        switch outcome {
        case .acknowledged?:
            return
        case .rejected(let error)?:
            // NO_RESPONSE here means "every mirror slot is taken", not the generic wording.
            let reason = error == .noResponse
                ? String(localized: "All mirror slots of the device are taken – another app is mirroring already.")
                : error.describe
            problem = String(localized: "The device refused mirroring: \(reason)")
        case .unanswered?:
            guard !quietOnTimeout, image == nil else { return }
            problem = String(localized: "No answer to the mirror request. The device needs firmware 2.8.3 or newer and a local connection (USB, Bluetooth or TCP); a locked device does not answer at all.")
        case nil:
            problem = String(localized: "The mirror request could not be sent to the device.")
        }
    }

    /// Drops a problem shown next to a running mirror (the remote toggle resets the hint).
    func clearProblem() {
        problem = nil
    }

    private func show(_ rendered: DisplayMirrorImage) {
        guard let cgImage = Self.makeCGImage(rendered) else {
            AppLogger.shared.log("[DisplayMirror] Could not create an image for \(rendered.width)x\(rendered.height)")
            return
        }
        if image == nil {
            problem = nil
        }
        image = cgImage
        pixelWidth = rendered.width
        pixelHeight = rendered.height
        mirrorStarted = true // frames prove the stream is armed, whatever the answer said
    }

    /// Wraps the 32-bit RGBA buffer in a `CGImage` without copying pixel by pixel.
    nonisolated static func makeCGImage(_ rendered: DisplayMirrorImage) -> CGImage? {
        guard rendered.width > 0, rendered.height > 0,
              rendered.rgba.count == rendered.width * rendered.height * 4,
              let provider = CGDataProvider(data: rendered.rgba as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: rendered.width,
            height: rendered.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rendered.width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

// MARK: - View

/// Live, pixel-exact mirror of the connected device's display (firmware 2.8,
/// local connection only). Mirroring is switched on while the window is open and
/// connected, and always switched off again when the window closes.
struct DisplayMirrorView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var model = DisplayMirrorModel()
    @State private var mirrorStarted = false

    private static let background = Color(red: 13 / 255, green: 17 / 255, blue: 23 / 255)

    var body: some View {
        ZStack {
            Self.background
            content
        }
        .frame(minWidth: 320, minHeight: 200)
        .navigationSubtitle(subtitle)
        .task(id: appState.connectionState.isConnected) {
            if appState.connectionState.isConnected {
                await startMirror()
            } else {
                detachCallbacks()
                mirrorStarted = false
                model.reset()
            }
        }
        .onDisappear {
            stopMirror()
        }
    }

    private var subtitle: String {
        model.image == nil ? "" : "\(model.pixelWidth) × \(model.pixelHeight)"
    }

    @ViewBuilder
    private var content: some View {
        if let image = model.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .padding(12)
        } else if appState.connectionState.isConnected {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Waiting for the first frame from the device…")
            }
            .foregroundStyle(Color(red: 0x20 / 255, green: 0xC9 / 255, blue: 0x97 / 255))
        } else {
            ContentUnavailableView(
                "Not Connected",
                systemImage: "display.trianglebadge.exclamationmark",
                description: Text("Connect to a device with a display to mirror its screen.")
            )
        }
    }

    // MARK: - Mirror lifecycle

    private func startMirror() async {
        let protocolService = coordinator.protocol_
        protocolService.onDisplayFrame = { [model] frame in model.ingest(frame: frame) }
        protocolService.onDisplayPalette = { [model] palette in model.ingest(palette: palette) }
        mirrorStarted = true
        await protocolService.setDisplayMirror(true)
        // The window may have closed while the session key was being fetched; the
        // stop sent from onDisappear could then precede this start.
        guard !Task.isCancelled else {
            await protocolService.setDisplayMirror(false)
            return
        }
        await protocolService.requestDisplayFrame()
    }

    private func stopMirror() {
        detachCallbacks()
        guard mirrorStarted else { return }
        mirrorStarted = false
        guard appState.connectionState.isConnected else { return }
        let protocolService = coordinator.protocol_
        Task { await protocolService.setDisplayMirror(false) }
    }

    private func detachCallbacks() {
        coordinator.protocol_.onDisplayFrame = nil
        coordinator.protocol_.onDisplayPalette = nil
    }
}
