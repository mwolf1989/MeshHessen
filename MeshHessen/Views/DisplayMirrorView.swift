import AppKit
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
/// local connection only) with an optional remote control: keys, typed text and
/// clicks go to the device's own UI. Mirroring is switched on while the window is
/// open and connected, and always switched off again when the window closes.
struct DisplayMirrorView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var model = DisplayMirrorModel()
    @State private var remoteOn = false
    /// Input events go out one after another, in the order they were typed.
    @State private var inputChain: Task<Void, Never>?
    @FocusState private var screenFocused: Bool

    private static let background = Color(red: 13 / 255, green: 17 / 255, blue: 23 / 255)
    private static let accent = Color(red: 0x20 / 255, green: 0xC9 / 255, blue: 0x97 / 255)

    var body: some View {
        VStack(spacing: 0) {
            screen
            if appState.connectionState.isConnected {
                controlBar
            }
        }
        .frame(minWidth: 420, minHeight: 280)
        .navigationSubtitle(subtitle)
        .task(id: appState.connectionState.isConnected) {
            if appState.connectionState.isConnected {
                await startMirror()
            } else {
                detachCallbacks()
                model.reset()
            }
        }
        .onChange(of: remoteOn) { _, isOn in
            if model.image != nil {
                model.clearProblem()
            }
            if isOn {
                screenFocused = true
            }
        }
        .onDisappear {
            stopMirror()
        }
    }

    private var subtitle: String {
        model.image == nil ? "" : "\(model.pixelWidth) × \(model.pixelHeight)"
    }

    /// The colour UI (the only RGB565 source) feeds taps to its own virtual pointer
    /// whether or not the panel has a touch layer; a monochrome BaseUI only reacts
    /// to taps on a real touch device.
    private var touchCapable: Bool {
        coordinator.protocol_.displayInfo?.hasTouch_p == true || model.lastFrameWasRGB565
    }

    // MARK: - Screen

    private var screen: some View {
        ZStack {
            Self.background
            content
        }
        .focusable()
        .focused($screenFocused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { press in
            handleKey(press)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let image = model.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .overlay {
                    MirrorClickCatcher(
                        onPress: { screenFocused = true },
                        onClick: handleClick
                    )
                }
                .padding(12)
        } else if appState.connectionState.isConnected {
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(24)
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for the first frame from the device…")
                }
                .foregroundStyle(Self.accent)
            }
        } else {
            ContentUnavailableView(
                "Not Connected",
                systemImage: "display.trianglebadge.exclamationmark",
                description: Text("Connect to a device with a display to mirror its screen.")
            )
        }
    }

    // MARK: - Control bar

    private var controlBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Toggle("🎮 Remote control", isOn: $remoteOn)
                    .toggleStyle(.button)
                    .help("Pass keyboard and mouse on to the device: arrow keys = navigation, Return = select, Esc = back, text = keyboard input; click = tap, right-click = long press (touch devices)")
                    .focusable(false)
                    .padding(.trailing, 8)
                navButton("◀", DisplayMirrorInput.left, label: "Left")
                navButton("▲", DisplayMirrorInput.up, label: "Up")
                navButton("▼", DisplayMirrorInput.down, label: "Down")
                navButton("▶", DisplayMirrorInput.right, label: "Right")
                Button("OK") { send([DisplayMirrorInput.Event(eventCode: DisplayMirrorInput.select)]) }
                    .frame(minWidth: 56)
                    .disabled(!remoteOn)
                    .focusable(false)
                Button("↩ Back") { send([DisplayMirrorInput.Event(eventCode: DisplayMirrorInput.back)]) }
                    .frame(minWidth: 56)
                    .disabled(!remoteOn)
                    .focusable(false)
                Button("⟳ Request frame", action: requestFrame)
                    .padding(.leading, 8)
                    .focusable(false)
            }
            Text(hint)
                .font(.caption)
                .foregroundStyle(hintIsProblem ? AnyShapeStyle(Color.orange) : AnyShapeStyle(HierarchicalShapeStyle.secondary))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func navButton(_ symbol: String, _ eventCode: UInt32, label: LocalizedStringKey) -> some View {
        Button {
            send([DisplayMirrorInput.Event(eventCode: eventCode)])
        } label: {
            Text(verbatim: symbol)
                .frame(minWidth: 18)
        }
        .accessibilityLabel(label)
        .disabled(!remoteOn)
        .focusable(false)
    }

    /// A problem once frames exist shows here (in orange) instead of the hint.
    private var hintIsProblem: Bool {
        model.image != nil && model.problem != nil
    }

    private var hint: String {
        if hintIsProblem, let problem = model.problem {
            return problem
        }
        if !remoteOn {
            return String(localized: "View only. Switch on “Remote control” to operate the device from here.")
        }
        return touchCapable
            ? String(localized: "Remote control active – keys and typed text go to the device, a click into the image taps there (right-click = long press).")
            : String(localized: "Remote control active – arrow keys, Return, Esc and typed text go to the device.")
    }

    // MARK: - Remote control

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard remoteOn, appState.connectionState.isConnected,
              let events = DisplayMirrorInput.events(
                for: press.key, characters: press.characters, modifiers: press.modifiers
              ) else { return .ignored }
        send(events)
        return .handled
    }

    /// Left click = tap (`userPress`), right click = long press (`select` with
    /// coordinates, as Windows does; not the firmware's `INPUT_BROKER_SELECT_LONG`, 11).
    private func handleClick(at point: CGPoint, in size: CGSize, secondary: Bool) {
        guard remoteOn, touchCapable, model.image != nil,
              let panel = DisplayMirrorInput.toPanel(
                x: point.x, y: point.y,
                renderWidth: size.width, renderHeight: size.height,
                panelWidth: model.pixelWidth, panelHeight: model.pixelHeight
              ) else { return }
        let eventCode = secondary ? DisplayMirrorInput.select : DisplayMirrorInput.userPress
        send([DisplayMirrorInput.Event(eventCode: eventCode, touchX: panel.x, touchY: panel.y)])
    }

    private func send(_ events: [DisplayMirrorInput.Event]) {
        guard remoteOn, !events.isEmpty else { return }
        let protocolService = coordinator.protocol_
        let previous = inputChain
        inputChain = Task {
            await previous?.value
            for event in events {
                await protocolService.sendInputEvent(
                    eventCode: event.eventCode, kbChar: event.kbChar,
                    touchX: event.touchX, touchY: event.touchY
                )
            }
        }
    }

    private func requestFrame() {
        let protocolService = coordinator.protocol_
        Task {
            let outcome = await protocolService.requestDisplayFrame()
            model.apply(outcome, quietOnTimeout: true)
        }
    }

    // MARK: - Mirror lifecycle

    /// Puts both requests on the wire before waiting for any answer: firmware
    /// before 2.8.3 never answers, and the first frame must not wait for that.
    private func startMirror() async {
        let protocolService = coordinator.protocol_
        protocolService.onDisplayFrame = { [model] frame in model.ingest(frame: frame) }
        protocolService.onDisplayPalette = { [model] palette in model.ingest(palette: palette) }
        model.mirrorStarted = true
        let mirrorRequest = await protocolService.sendSetDisplayMirror(true)
        // The window may have closed while the session key was being fetched; the
        // stop sent from onDisappear could then precede this start.
        guard !Task.isCancelled else {
            if mirrorRequest != nil { _ = await protocolService.sendSetDisplayMirror(false) }
            return
        }
        let frameRequest = await protocolService.sendDisplayFrameRequest()
        let mirrorOutcome = await protocolService.awaitLocalAdminOutcome(
            mirrorRequest, label: "set_display_mirror(true)"
        )
        guard !Task.isCancelled else {
            if mirrorRequest != nil { _ = await protocolService.sendSetDisplayMirror(false) }
            return
        }
        model.applyMirrorStart(mirrorOutcome)
        let frameOutcome = await protocolService.awaitLocalAdminOutcome(
            frameRequest, label: "get_display_frame_request"
        )
        guard !Task.isCancelled else { return }
        model.apply(frameOutcome, quietOnTimeout: true)
    }

    private func stopMirror() {
        detachCallbacks()
        inputChain = nil
        guard model.mirrorStarted else { return }
        model.mirrorStarted = false
        guard appState.connectionState.isConnected else { return }
        let protocolService = coordinator.protocol_
        Task { await protocolService.setDisplayMirror(false, ackTimeout: .seconds(1)) }
    }

    private func detachCallbacks() {
        coordinator.protocol_.onDisplayFrame = nil
        coordinator.protocol_.onDisplayPalette = nil
    }
}

// MARK: - Click catcher

/// Reports left- and right-click releases on the mirrored image in top-left based
/// view coordinates, together with the image's rendered size.
private struct MirrorClickCatcher: NSViewRepresentable {
    var onPress: () -> Void
    var onClick: (CGPoint, CGSize, Bool) -> Void

    func makeNSView(context: Context) -> ClickView {
        let view = ClickView()
        view.onPress = onPress
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: ClickView, context: Context) {
        view.onPress = onPress
        view.onClick = onClick
    }

    final class ClickView: NSView {
        var onPress: (() -> Void)?
        var onClick: ((CGPoint, CGSize, Bool) -> Void)?

        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) { onPress?() }

        override func rightMouseDown(with event: NSEvent) { onPress?() }

        override func mouseUp(with event: NSEvent) { report(event, secondary: false) }

        override func rightMouseUp(with event: NSEvent) { report(event, secondary: true) }

        private func report(_ event: NSEvent, secondary: Bool) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return } // released outside the image
            onClick?(point, bounds.size, secondary)
        }
    }
}
