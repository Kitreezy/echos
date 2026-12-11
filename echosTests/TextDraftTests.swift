//
//  TextDraftTests.swift
//  echosTests
//
//  Недописанный текст переживает уход из чата и перезапуск — по переписке.
//

import Foundation
import Testing
@testable import echos

/// Общий UserDefaults и общие ключи — тесты идут по очереди, как у
/// черновиков мозаики.
@Suite(.serialized, .tags(.persistence))
final class TextDraftTests {

    deinit {
        UserSettings.setTextDraft(nil, for: "bob")
        UserSettings.setTextDraft(nil, for: "carol")
    }

    @Test func draft_isKeptPerConversation() {
        UserSettings.setTextDraft("привет, как дела", for: "bob")
        UserSettings.setTextDraft("другое дело\nс переносом", for: "carol")

        #expect(UserSettings.textDraft(for: "bob") == "привет, как дела")
        #expect(UserSettings.textDraft(for: "carol") == "другое дело\nс переносом")
    }

    @Test func emptyDraft_isNotKept() {
        UserSettings.setTextDraft("набросок", for: "bob")
        UserSettings.setTextDraft("", for: "bob")

        #expect(UserSettings.textDraft(for: "bob") == nil)
    }

    @Test func nilClearsTheDraft() {
        UserSettings.setTextDraft("набросок", for: "bob")
        UserSettings.setTextDraft(nil, for: "bob")

        #expect(UserSettings.textDraft(for: "bob") == nil)
    }

    @Test func unknownConversation_hasNoDraft() {
        #expect(UserSettings.textDraft(for: "nobody") == nil)
    }
}
