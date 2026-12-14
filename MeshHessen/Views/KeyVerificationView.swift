import SwiftUI

/// The "Verify Key" window: guides the user through the session the coordinator holds
/// (Windows `KeyVerificationWindow.Render()`).
struct KeyVerificationView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let session = coordinator.keyVerification {
                KeyVerificationSessionView(session: session) {
                    dismiss()
                }
                .id(session.id)
            } else {
                ContentUnavailableView(
                    "Verify Key",
                    systemImage: "checkmark.shield",
                    description: Text("Choose “Verify Key…” in a node's context menu.")
                )
            }
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear {
            coordinator.keyVerification?.cancelIfOpen()
        }
    }
}

private struct KeyVerificationSessionView: View {
    @Bindable var session: KeyVerificationSession
    let onClose: () -> Void
    @FocusState private var numberFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.lead)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let value = session.displayedValue {
                Text(value)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.green)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(value)
            }

            if session.showsNumberField {
                TextField("000 000", text: $session.numberText)
                    .font(.system(size: 26, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 190)
                    .frame(maxWidth: .infinity)
                    .disabled(!session.isNumberFieldEnabled)
                    .focused($numberFieldFocused)
                    .onSubmit { Task { await session.submit() } }
                    .onChange(of: session.numberText) { _, newValue in
                        let filtered = String(newValue.filter { $0.isASCII && ($0.isNumber || $0 == " ") }.prefix(7))
                        if filtered != newValue { session.numberText = filtered }
                    }
                    .accessibilityLabel("Security number")
            }

            if session.isBusy {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            if !session.hint.isEmpty {
                Text(session.hint)
                    .font(.callout)
                    .foregroundStyle(session.hintIsWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                if session.showsPrimaryButton {
                    Button(session.primaryButtonTitle) {
                        Task { await session.submit() }
                    }
                    .keyboardShortcut(session.phase == .enterNumber ? .defaultAction : nil)
                    .disabled(session.isSending)
                }
                if session.showsRejectButton {
                    Button("Codes differ") {
                        Task { await session.reject() }
                    }
                    .disabled(session.isSending)
                }
                Button(session.closeButtonTitle) {
                    session.cancelIfOpen()
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 6)
        }
        .padding(20)
        .onChange(of: session.phase) { _, phase in
            if phase == .enterNumber { numberFieldFocused = true }
        }
    }
}
