//
//  MessageBackupService.swift
//  echos
//
//  Резервная копия переписки: история целиком в один зашифрованный файл.
//
//  Зачем пароль, а не ключ устройства: копию уносят с телефона — на диск,
//  в чужое облако, к разработчику. Ключ личности там бесполезен, а пароль
//  человек помнит. Формат и шифрование — `BackupCipher` пакета EchosCrypto;
//  здесь только сшивание с хранилищем.
//
//  Импорт только добавляет: сообщение с уже известным id не трогается.
//  Своя история важнее копии — прочитанное, реакции и статусы на этом
//  устройстве новее.
//

import Foundation
import EchosCrypto
import OSLog

enum MessageBackupError: Error, Equatable {
    /// Экспортировать нечего: пустой файл ничего не сохранит.
    case emptyHistory
    /// Файл новее, чем понимает эта сборка.
    case unsupportedSchema(Int)
}

/// Что лежит внутри зашифрованного файла. Отдельно от `[Message]`, чтобы
/// формат было куда расширять, не ломая старые копии.
struct MessageBackupPayload: Codable, Equatable {

    static let currentSchema = 1

    let schema: Int
    let exportedAt: Date
    let messages: [Message]

    init(messages: [Message], exportedAt: Date = Date()) {
        self.schema = Self.currentSchema
        self.exportedAt = exportedAt
        self.messages = messages
    }
}

@MainActor
struct MessageBackupService {

    static let fileExtension = "echosbackup"

    private let store: any MessageStoring
    private let cipher: BackupCipher

    init(store: any MessageStoring, cipher: BackupCipher = BackupCipher()) {
        self.store = store
        self.cipher = cipher
    }

    /// Вся переписка — одним зашифрованным файлом.
    func export(passphrase: String) async throws -> Data {
        let messages = try await store.loadMessages()
        guard !messages.isEmpty else {
            throw MessageBackupError.emptyHistory
        }

        let payload = MessageBackupPayload(messages: messages)
        let data = try cipher.seal(payload, passphrase: passphrase)
        Logger.persistence.notice("Exported \(messages.count) messages to encrypted backup")
        return data
    }

    /// Добавить из копии всё, чего ещё нет. Возвращает число добавленных.
    func importBackup(_ data: Data, passphrase: String) async throws -> Int {
        let payload = try cipher.open(MessageBackupPayload.self, from: data, passphrase: passphrase)
        guard payload.schema == MessageBackupPayload.currentSchema else {
            throw MessageBackupError.unsupportedSchema(payload.schema)
        }

        let existing = Set(try await store.loadMessages().map(\.id))
        var imported = 0
        for message in payload.messages where !existing.contains(message.id) {
            try await store.saveMessage(message)
            imported += 1
        }

        Logger.persistence.notice("Imported \(imported) of \(payload.messages.count) messages from backup")
        return imported
    }
}
