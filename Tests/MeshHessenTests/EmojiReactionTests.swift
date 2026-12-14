import Foundation
import Testing
@testable import MeshHessen

@Suite("Emoji reactions")
struct EmojiReactionTests {
    @Test("A single emoji is accepted as a reaction", arguments: ["👍", "❤️", "🫡", "👨‍👩‍👧", "🇩🇪", "☠️", "1️⃣"])
    func singleEmoji(_ text: String) {
        #expect(EmojiReaction.isSingleEmoji(text))
    }

    @Test("Text, several emoji and bare digits are rejected", arguments: ["a", "👍👍", "", "1", "#", "*", "👍 ", "©"])
    func notSingleEmoji(_ text: String) {
        #expect(!EmojiReaction.isSingleEmoji(text))
    }

    @Test("Every quick reaction is a single emoji")
    func quickReactions() {
        #expect(EmojiReaction.allEmojis.count == 32)
        #expect(EmojiReaction.allEmojis.allSatisfy(EmojiReaction.isSingleEmoji))
    }

    private func makeSettings() -> (SettingsService, UserDefaults, String) {
        let suite = "EmojiReactionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (SettingsService(defaults: defaults), defaults, suite)
    }

    @Test("Recent reactions: newest first, no duplicates, at most 24")
    func recents() {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(settings.recentReactionEmojis.isEmpty)
        settings.noteRecentReaction("👍")
        settings.noteRecentReaction("❤️")
        settings.noteRecentReaction("👍")
        #expect(settings.recentReactionEmojis == ["👍", "❤️"])

        for emoji in EmojiReaction.allEmojis { settings.noteRecentReaction(emoji) }
        #expect(settings.recentReactionEmojis.count == SettingsService.maxRecentReactions)
        #expect(SettingsService.maxRecentReactions == 24)
        #expect(settings.recentReactionEmojis.first == EmojiReaction.allEmojis.last)

        // Persisted in the defaults store.
        #expect(SettingsService(defaults: defaults).recentReactionEmojis == settings.recentReactionEmojis)
    }

    @Test("Text that is not one emoji is not recorded")
    func recentsRejectText() {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.noteRecentReaction("abc")
        #expect(settings.recentReactionEmojis.isEmpty)
    }
}
