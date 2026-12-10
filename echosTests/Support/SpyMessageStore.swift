//
//  SpyMessageStore.swift
//  echosTests
//
//  Хранилище-шпион: запоминает порядок записей, не трогая Core Data.
//

import Foundation
@testable import echos

@MainActor
final class SpyMessageStore: MessageStoring {

    private(set) var saved: [Message] = []

    var savedTexts: [String] {
        saved.map(\.text)
    }

    func saveMessage(_ message: Message) async throws {
        saved.append(message)
    }

    func containsMessage(id: UUID) async throws -> Bool {
        saved.contains { $0.id == id }
    }

    func loadMessages() async throws -> [Message] {
        saved
    }

    func loadMessages(with peerName: String) async throws -> [Message] {
        saved.filter { $0.senderName == peerName }
    }

    func loadMessages(with address: String,
                      before cursor: MessageCursor?,
                      limit: Int) async throws -> MessagePage {
        guard limit > 0 else {
            return MessagePage(messages: [], hasMore: false)
        }

        let ordered = saved
            .filter { $0.peerAddress == address }
            .filter { message in
                guard let cursor else {
                    return true
                }
                if message.timestamp != cursor.timestamp {
                    return message.timestamp < cursor.timestamp
                }
                return message.id.uuidString < cursor.id.uuidString
            }
            .sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp > rhs.timestamp
                }
                return lhs.id.uuidString > rhs.id.uuidString
            }

        let page = ordered.prefix(limit).reversed()
        return MessagePage(messages: Array(page), hasMore: ordered.count > limit)
    }

    private(set) var markedAsRead: [String] = []

    func markAsRead(with address: String) async throws {
        markedAsRead.append(address)
        saved = saved.map { message in
            guard message.peerAddress == address, !message.isFromMe else {
                return message
            }
            var read = message
            read.isRead = true
            return read
        }
    }

    func deleteOldMessages(olderThan days: Int) async throws {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        saved.removeAll { $0.timestamp < cutoff }
    }

    func deleteConverstaion(with peerName: String) async throws {
        saved.removeAll { $0.senderName == peerName }
    }

    func clearAll() async throws {
        saved.removeAll()
    }

    /// Пин один на переписку: закрепляя, снимаем остальные у того же адреса.
    func setPinned(_ messageID: UUID, pinned: Bool) async throws {
        guard let index = saved.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        if pinned {
            let address = saved[index].peerAddress
            saved = saved.map { message in
                guard message.peerAddress == address, message.pinnedAt != nil else {
                    return message
                }
                var unpinned = message
                unpinned.pinnedAt = nil
                return unpinned
            }
            saved[index].pinnedAt = Date()
        } else {
            saved[index].pinnedAt = nil
        }
    }

    func loadPinnedMessage(with address: String) async throws -> Message? {
        saved
            .filter { $0.peerAddress == address && $0.pinnedAt != nil }
            .sorted { ($0.pinnedAt ?? .distantPast) > ($1.pinnedAt ?? .distantPast) }
            .first
    }

    func getMessageStats() async throws -> [String: Int] {
        ["total": saved.count]
    }
}
