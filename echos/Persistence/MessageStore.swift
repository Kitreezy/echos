//
//  MessageStore.swift
//  echos
//
//  Created by Artem Rodionov on 26.02.2026.
//

import CoreData
import OSLog

@MainActor
final class MessageStore {

    private let viewContext: NSManagedObjectContext

    init(context: NSManagedObjectContext = PersistenceController.shared.container.viewContext) {
        self.viewContext = context
    }

    // MARK: - Save

    func saveMessage(_ message: Message) async throws {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", message.id as CVarArg)

        let existing = try viewContext.fetch(fetchRequest)

        if existing.isEmpty {
            let entity = MessageEntity(context: viewContext)
            entity.id = message.id
            entity.text = message.text
            // Сетка лежит рядом с текстом как JSON: отдельная сущность
            // под неё — лишняя, а бинарный атрибут переживает миграцию сам.
            entity.mosaic = try message.mosaic.map { try JSONEncoder().encode($0) }
            // Ответ — так же: JSON рядом с текстом.
            entity.reply = try message.replyTo.map { try JSONEncoder().encode($0) }
            // Голосовое — по тому же договору: волна и звук одним JSON.
            entity.voice = try message.voice.map { try JSONEncoder().encode($0) }
            // Фото: байты уже сжаты в JPEG, рядом только размеры.
            entity.image = try message.image.map { try JSONEncoder().encode($0) }
            entity.senderName = message.senderName
            entity.peerAddress = message.peerAddress
            entity.isFromMe = message.isFromMe
            entity.isRead = message.isRead
            entity.myReaction = message.myReaction
            entity.peerReaction = message.peerReaction
            entity.timestamp = message.timestamp
            entity.status = Int16(message.status.rawValue)

            try viewContext.save()
            Logger.persistence.debug("Saved message \(message.id, privacy: .public)")
        } else {
            if let entity = existing.first {
                entity.status = Int16(message.status.rawValue)
                entity.isRead = message.isRead
                entity.myReaction = message.myReaction
                entity.peerReaction = message.peerReaction
                try viewContext.save()
                Logger.persistence.debug("Updated status of \(message.id, privacy: .public)")
            }
        }
    }

    /// Пакетная загрузка демо-переписки. Один save на всю пачку: 5000
    /// отдельных сохранений дали бы Instruments сценарий построения данных,
    /// а не прокрутки.
    func seedMessages(_ messages: [Message]) async throws {
        let request: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        let existing = Set(try viewContext.fetch(request).compactMap(\.id))

        for message in messages where !existing.contains(message.id) {
            let entity = MessageEntity(context: viewContext)
            entity.id = message.id
            entity.text = message.text
            entity.mosaic = try message.mosaic.map { try JSONEncoder().encode($0) }
            entity.reply = try message.replyTo.map { try JSONEncoder().encode($0) }
            entity.image = try message.image.map { try JSONEncoder().encode($0) }
            entity.senderName = message.senderName
            entity.peerAddress = message.peerAddress
            entity.isFromMe = message.isFromMe
            entity.isRead = message.isRead
            entity.myReaction = message.myReaction
            entity.peerReaction = message.peerReaction
            entity.timestamp = message.timestamp
            entity.status = Int16(message.status.rawValue)
        }

        try viewContext.save()
        Logger.persistence.notice("Seeded \(messages.count) messages")
    }

    func containsMessage(id: UUID) async throws -> Bool {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        return try viewContext.count(for: fetchRequest) > 0
    }

    // MARK: - Load All

    func loadMessages() async throws -> [Message] {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]

        let entities = try viewContext.fetch(fetchRequest)

        let messages = entities.map(Self.message(from:))
        Logger.persistence.debug("Loaded \(messages.count) messages")
        return messages
    }

    // MARK: - Load Filtered

    /// Переписка с одним собеседником — по его адресу.
    ///
    /// Раньше выборка была «всё моё плюс входящее с таким именем», и своя
    /// половина переписки была общей для всех чатов: в чате с Bob висели
    /// сообщения, отправленные Carol. Адрес есть у обеих половин, поэтому
    /// условие теперь одно.
    func loadMessages(with address: String) async throws -> [Message] {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "peerAddress == %@", address)

        fetchRequest.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]

        let entities = try viewContext.fetch(fetchRequest)

        let messages = entities.map(Self.message(from:))
        Logger.persistence.debug("Loaded \(messages.count) messages with \(address, privacy: .private(mask: .hash))")
        return messages
    }

    /// Одна страница истории — с конца и старше курсора.
    ///
    /// Сортируем по времени и id, а не только по времени: у двух сообщений
    /// может совпасть секунда. Без второй половины ключа курсор на границе
    /// страницы либо зациклил бы выборку, либо пропустил соседа.
    func loadMessages(with address: String,
                      before cursor: MessageCursor?,
                      limit: Int) async throws -> MessagePage {
        guard limit > 0 else {
            return MessagePage(messages: [], hasMore: false)
        }

        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        if let cursor {
            fetchRequest.predicate = NSPredicate(
                format: "peerAddress == %@ AND (timestamp < %@ OR (timestamp == %@ AND id < %@))",
                address,
                cursor.timestamp as NSDate,
                cursor.timestamp as NSDate,
                cursor.id as CVarArg
            )
        } else {
            fetchRequest.predicate = NSPredicate(format: "peerAddress == %@", address)
        }
        fetchRequest.sortDescriptors = [
            NSSortDescriptor(key: "timestamp", ascending: false),
            NSSortDescriptor(key: "id", ascending: false)
        ]
        // Одно сообщение сверх лимита — это и есть ответ, есть ли дальше.
        fetchRequest.fetchLimit = limit + 1

        let entities = try viewContext.fetch(fetchRequest)
        let hasMore = entities.count > limit
        let page = entities.prefix(limit).reversed().map(Self.message(from:))
        Logger.persistence.debug("Loaded \(page.count) messages with \(address, privacy: .private(mask: .hash)), more: \(hasMore)")
        return MessagePage(messages: Array(page), hasMore: hasMore)
    }

    /// Строка хранилища — в сообщение. Одно место на обе выборки.
    private static func message(from entity: MessageEntity) -> Message {
        Message(id: entity.id ?? UUID(),
                text: entity.text ?? "",
                mosaic: entity.mosaic.flatMap { try? JSONDecoder().decode(Mosaic.self, from: $0) },
                voice: entity.voice.flatMap { try? JSONDecoder().decode(VoiceAttachment.self, from: $0) },
                image: entity.image.flatMap { try? JSONDecoder().decode(MessageImage.self, from: $0) },
                senderName: entity.senderName,
                peerAddress: entity.peerAddress,
                isFromMe: entity.isFromMe,
                timestamp: entity.timestamp ?? Date(),
                status: MessageStatus(rawValue: Int(entity.status)) ?? .sent,
                isRead: entity.isRead,
                myReaction: entity.myReaction,
                peerReaction: entity.peerReaction,
                replyTo: entity.reply.flatMap { try? JSONDecoder().decode(MessageReply.self, from: $0) },
                pinnedAt: entity.pinnedAt)
    }

    // MARK: - Read

    /// Чат открыли — всё входящее в нём прочитано.
    func markAsRead(with address: String) async throws {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "peerAddress == %@ AND isFromMe == NO AND isRead == NO", address)

        let unread = try viewContext.fetch(fetchRequest)
        guard !unread.isEmpty else {
            return
        }
        unread.forEach { $0.isRead = true }
        try viewContext.save()
    }

    // MARK: - Pin

    /// Закрепить/открепить. Пин один на переписку: закрепляя, снимаем все
    /// остальные пины этого собеседника — независимо от того, знаем ли мы
    /// текущий (он мог появиться на другом устройстве).
    func setPinned(_ messageID: UUID, pinned: Bool) async throws {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", messageID as CVarArg)

        guard let entity = try viewContext.fetch(fetchRequest).first else {
            return
        }
        if pinned {
            let othersRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
            othersRequest.predicate = NSPredicate(
                format: "peerAddress == %@ AND pinnedAt != nil", entity.peerAddress ?? "")
            for other in try viewContext.fetch(othersRequest) {
                other.pinnedAt = nil
            }
            entity.pinnedAt = Date()
        } else {
            entity.pinnedAt = nil
        }
        try viewContext.save()
    }

    /// Закреплённое в переписке. Закрепка одна, но выборка сортируется —
    /// на случай гонки, когда пинов оказалось два: берём свежий.
    func loadPinnedMessage(with address: String) async throws -> Message? {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "peerAddress == %@ AND pinnedAt != nil", address)
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: "pinnedAt", ascending: false)]
        fetchRequest.fetchLimit = 1

        return try viewContext.fetch(fetchRequest).first.map(Self.message(from:))
    }

    // MARK: - DeleteOld

    func deleteOldMessages(olderThan days: Int) async throws {
        let calendar = Calendar.current
        guard let cutoffDate = calendar.date(byAdding: .day, value: -days, to: Date()) else {
            return
        }

        let fetchRequest: NSFetchRequest<NSFetchRequestResult> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "timestamp < %@", cutoffDate as CVarArg)

        let batchDelete = NSBatchDeleteRequest(fetchRequest: fetchRequest)
        try viewContext.execute(batchDelete)
        try viewContext.save()

        Logger.persistence.notice("Deleted messages older than \(days) days")
    }

    func deleteConverstaion(with address: String) async throws {
        let fetchRequest: NSFetchRequest<NSFetchRequestResult> = MessageEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "peerAddress == %@", address)

        let batchDelete = NSBatchDeleteRequest(fetchRequest: fetchRequest)
        try viewContext.execute(batchDelete)
        try viewContext.save()

        Logger.persistence.notice("Deleted conversation with \(address, privacy: .private(mask: .hash))")
    }

    // MARK: - Clear All

    func clearAll() async throws {
        let fetchRequest: NSFetchRequest<NSFetchRequestResult> = MessageEntity.fetchRequest()
        let batchDelete = NSBatchDeleteRequest(fetchRequest: fetchRequest)

        try viewContext.execute(batchDelete)
        try viewContext.save()

        Logger.persistence.notice("Cleared all messages")
    }

    // MARK: Stats

    func getMessageStats() async throws -> [String: Int] {
        let fetchRequest: NSFetchRequest<MessageEntity> = MessageEntity.fetchRequest()
        let all = try viewContext.fetch(fetchRequest)

        var stats: [String: Int] = [:]
        stats["total"] = all.count
        stats["fromMe"] = all.filter { $0.isFromMe }.count
        stats["received"] = all.filter { !$0.isFromMe }.count

        let senders = all.compactMap { $0.senderName }
        let uniqueSenders = Set(senders)

        for sender in uniqueSenders {
            let count = senders.filter { $0 == sender }.count
            stats[sender] = count
        }
        return stats
    }
}
