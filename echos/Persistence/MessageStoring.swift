//
//  MessageStoring.swift
//  echos
//
//  Абстракция над хранилищем сообщений.
//
//  Зачем: даёт возможность подменить Core Data в тестах ViewModel
//  (in-memory стор или spy), не таща за собой весь стек.
//

import Foundation

/// Позиция между страницами истории.
///
/// Одного времени мало: два сообщения могут прийти в одну секунду. Тогда
/// страница, оборванная по `timestamp`, потеряла бы соседа с тем же
/// временем. `id` — вторая половина ключа, поэтому порядок остаётся
/// полным и без пропусков.
struct MessageCursor: Equatable {
    let timestamp: Date
    let id: UUID

    init(timestamp: Date, id: UUID) {
        self.timestamp = timestamp
        self.id = id
    }

    init(_ message: Message) {
        self.init(timestamp: message.timestamp, id: message.id)
    }
}

/// Страница истории: `messages` идут от старых к новым, как и вся лента.
/// `hasMore` говорит, есть ли за первым сообщением ещё более старые.
struct MessagePage: Equatable {
    let messages: [Message]
    let hasMore: Bool
}

@MainActor
protocol MessageStoring: AnyObject {

    func saveMessage(_ message: Message) async throws

    /// Есть ли уже сообщение с таким id. Получатель отсеивает по нему
    /// повторы: после таймаута отправитель шлёт сообщение ещё раз, не зная,
    /// дошло ли первое.
    func containsMessage(id: UUID) async throws -> Bool

    func loadMessages() async throws -> [Message]
    func loadMessages(with address: String) async throws -> [Message]

    /// Одна порция переписки с конца. `before == nil` — самые новые
    /// сообщения; иначе — то, что старше курсора. `limit` ограничивает
    /// выборку в Core Data, а не после чтения всей истории.
    func loadMessages(with address: String,
                      before cursor: MessageCursor?,
                      limit: Int) async throws -> MessagePage

    func markAsRead(with address: String) async throws

    /// Закрепить сообщение сверху чата (`pinned == true`) или снять пин.
    /// В переписке держится один: закрепка нового снимает предыдущий.
    func setPinned(_ messageID: UUID, pinned: Bool) async throws

    /// Закреплённое в переписке сообщение, если есть.
    func loadPinnedMessage(with address: String) async throws -> Message?

    func deleteOldMessages(olderThan days: Int) async throws
    func deleteConverstaion(with address: String) async throws
    func clearAll() async throws

    func getMessageStats() async throws -> [String: Int]
}

extension MessageStore: MessageStoring {}

/// Пакетная загрузка демо-переписки для Instruments. Отдельным протоколом,
/// чтобы тестовые шпионы сообщений не обязаны были уметь сидировать базу.
@MainActor
protocol MessageSeeding: AnyObject {
    func seedMessages(_ messages: [Message]) async throws
}

extension MessageStore: MessageSeeding {}

extension SearchIndexedMessageStore: MessageSeeding {
    func seedMessages(_ messages: [Message]) async throws {
        guard let store = store as? any MessageSeeding else {
            return
        }
        try await store.seedMessages(messages)
    }
}
