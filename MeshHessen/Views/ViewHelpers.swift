import SwiftUI

extension Binding {
    /// True while the optional has a value; setting false clears it. For alerts, sheets and popovers.
    func isPresent<Wrapped>() -> Binding<Bool> where Value == Wrapped? {
        Binding<Bool>(
            get: { wrappedValue != nil },
            set: { if !$0 { wrappedValue = nil } }
        )
    }
}

extension Binding where Value == String {
    /// Cuts the entered text at the firmware's byte limit.
    func limited(toUTF8Bytes maxBytes: Int) -> Binding<String> {
        Binding(
            get: { wrappedValue },
            set: { wrappedValue = UTF8Limits.clamp($0, maxBytes: maxBytes) }
        )
    }
}

extension View {
    /// Alert with an OK button, shown while `message` is set.
    func errorAlert(_ title: LocalizedStringKey, message: Binding<String?>) -> some View {
        alert(title, isPresented: message.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
