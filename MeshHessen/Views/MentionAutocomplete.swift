import SwiftUI

/// One suggestion of the @mention list.
struct MentionSuggestion: Identifiable, Equatable {
    let id: UInt32
    let shortName: String
    let name: String
}

/// State of the @mention suggestion list of one composer. `TextField` exposes no caret on
/// macOS 14, so the token being typed is the one at the end of the text.
@MainActor
@Observable
final class MentionAutocompleteModel {
    private(set) var suggestions: [MentionSuggestion] = []
    private(set) var selectedIndex = 0
    /// Escape hides the list until the text changes.
    private var dismissedText: String?

    var isActive: Bool { !suggestions.isEmpty }

    func update(text: String, nodes: some Sequence<NodeInfo>, myNodeId: UInt32) {
        if let dismissedText, dismissedText == text { return }
        dismissedText = nil
        guard let token = Mention.tokenAtEnd(text) else {
            clear()
            return
        }
        let next = Mention.candidates(nodes, query: token.query, myNodeId: myNodeId).map {
            MentionSuggestion(id: $0.id, shortName: $0.shortName, name: $0.name)
        }
        if next.map(\.id) != suggestions.map(\.id) { selectedIndex = 0 }
        suggestions = next
    }

    func moveSelection(by offset: Int) {
        guard isActive else { return }
        selectedIndex = (selectedIndex + offset + suggestions.count) % suggestions.count
    }

    /// Inserts the selected suggestion; false when the list is not shown.
    @discardableResult
    func acceptSelection(in text: inout String) -> Bool {
        guard suggestions.indices.contains(selectedIndex) else { return false }
        return accept(suggestions[selectedIndex], in: &text)
    }

    @discardableResult
    func accept(_ suggestion: MentionSuggestion, in text: inout String) -> Bool {
        guard let completed = Mention.completing(text, with: suggestion.id) else { return false }
        text = completed
        clear()
        return true
    }

    func dismiss(text: String) {
        dismissedText = text
        clear()
    }

    private func clear() {
        suggestions = []
        selectedIndex = 0
    }
}

/// Suggestion list shown inline above a composer's input row (not a popover: that would
/// take key focus from the text field).
struct MentionSuggestionList: View {
    let model: MentionAutocompleteModel
    @Binding var text: String

    var body: some View {
        if model.isActive {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                    Button {
                        model.accept(suggestion, in: &text)
                    } label: {
                        HStack(spacing: 8) {
                            Text(suggestion.shortName)
                                .font(.caption.monospaced().bold())
                                .frame(minWidth: 36, alignment: .leading)
                            Text(suggestion.name)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(verbatim: String(format: "!%08x", suggestion.id))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .background(
                            index == model.selectedIndex ? Color.accentColor.opacity(0.2) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Mention suggestions")
        }
    }
}

/// Keeps the suggestions in step with the text and handles ↑/↓/Tab/Escape while the list
/// is shown. Return stays with the composer: its handler asks `acceptSelection` first.
private struct MentionAutocompleteModifier: ViewModifier {
    @Environment(\.appState) private var appState
    @Binding var text: String
    let model: MentionAutocompleteModel

    func body(content: Content) -> some View {
        content
            .onChange(of: text) { _, newValue in
                model.update(
                    text: newValue,
                    nodes: appState.nodes.values,
                    myNodeId: appState.myNodeInfo?.nodeId ?? 0
                )
            }
            .onKeyPress(.upArrow) {
                guard model.isActive else { return .ignored }
                model.moveSelection(by: -1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                guard model.isActive else { return .ignored }
                model.moveSelection(by: 1)
                return .handled
            }
            .onKeyPress(.tab) {
                guard model.isActive else { return .ignored }
                model.acceptSelection(in: &text)
                return .handled
            }
            .onKeyPress(.escape) {
                guard model.isActive else { return .ignored }
                model.dismiss(text: text)
                return .handled
            }
    }
}

extension View {
    /// @mention suggestions for a composer; show `MentionSuggestionList` with the same model.
    func mentionAutocomplete(text: Binding<String>, model: MentionAutocompleteModel) -> some View {
        modifier(MentionAutocompleteModifier(text: text, model: model))
    }
}
