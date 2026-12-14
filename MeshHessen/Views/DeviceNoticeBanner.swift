import SwiftUI

/// The firmware's own notice or a refused request, shown under the connection status.
/// Clears itself after a few seconds; a click closes it.
struct DeviceNoticeBanner: View {
    let notice: DeviceNoticePresentation
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbolName)
                .foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.callout.weight(.semibold))
                if !notice.text.isEmpty {
                    Text(notice.text)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !notice.detail.isEmpty {
                    Text(notice.detail)
                        .font(.caption.italic())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 440, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(accent, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture(perform: dismiss)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { dismiss() }
        .help("Dismiss")
    }

    private var symbolName: String {
        switch notice.severity {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    /// Colours as on Windows: error #E53935, warning #FFC107, info #20C997.
    private var accent: Color {
        switch notice.severity {
        case .info: Color(red: 0x20 / 255, green: 0xC9 / 255, blue: 0x97 / 255)
        case .warning: Color(red: 0xFF / 255, green: 0xC1 / 255, blue: 0x07 / 255)
        case .error: Color(red: 0xE5 / 255, green: 0x39 / 255, blue: 0x35 / 255)
        }
    }
}
