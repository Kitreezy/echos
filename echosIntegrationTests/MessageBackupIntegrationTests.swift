//
//  MessageBackupIntegrationTests.swift
//  echosIntegrationTests
//
//  Круговой тест резервной копии: экспортировали историю в зашифрованный
//  файл, импортировали обратно — ни одно поле не потерялось. Настоящий
//  Core Data стек, настоящий файл на диске.
//

import EchosCrypto
import Foundation
import Testing
@testable import echos

@MainActor
@Suite(.tags(.persistence))
struct MessageBackupIntegrationTests {

    private let passphrase = "надёжный пароль"
    /// Маленькое число итераций: формат и круговой путь от него не зависят,
    /// а тест не должен тратить секунды на PBKDF2.
    private let cipher = BackupCipher(iterations: 1_000)

    private func makeMessages() -> [Message] {
        let reply = MessageReply(id: UUID(), preview: "пойдёшь гулять?", isFromMe: false)
        let mosaic = Mosaic(columns: 2, rows: 1, cells: ["🟥", "🟦"])!
        let voice = VoiceAttachment(duration: 7,
                                    samples: [0.1, 0.4, 0.9],
                                    audio: Data([0x00, 0x01, 0x02, 0xFF]))

        return [
            Message(id: UUID(),
                    text: "да, пойду",
                    mosaic: mosaic,
                    voice: voice,
                    senderName: "Боб",
                    peerAddress: "bob-address",
                    isFromMe: false,
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                    status: .sent,
                    isRead: false,
                    myReaction: "❤️",
                    peerReaction: "👍",
                    replyTo: reply),
            Message(id: UUID(),
                    text: "до вечера",
                    senderName: "Боб",
                    peerAddress: "bob-address",
                    isFromMe: true,
                    timestamp: Date(timeIntervalSince1970: 1_700_000_100),
                    status: .sending),
            Message(id: UUID(),
                    text: "привет из другого чата",
                    senderName: "Кэрол",
                    peerAddress: "carol-address",
                    isFromMe: false,
                    timestamp: Date(timeIntervalSince1970: 1_700_001_000),
                    status: .failed,
                    isRead: true),
        ]
    }

    private func service(_ store: MessageStore) -> MessageBackupService {
        MessageBackupService(store: store, cipher: cipher)
    }

    @Test func exportThenImport_restoresEveryField() async throws {
        let sourceStack = CoreDataTestStack.makeInMemory()
        let source = MessageStore(context: sourceStack.container.viewContext)
        let originals = makeMessages()
        for message in originals {
            try await source.saveMessage(message)
        }

        // Через настоящий файл, а не только через Data: путь «на диск и
        // обратно» — часть экспорта.
        let data = try await service(source).export(passphrase: passphrase)
        let url = FileManager.default.temporaryDirectory
            .appending(path: "backup-\(UUID().uuidString).\(MessageBackupService.fileExtension)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let targetStack = CoreDataTestStack.makeInMemory()
        let target = MessageStore(context: targetStack.container.viewContext)
        let imported = try await service(target).importBackup(Data(contentsOf: url), passphrase: passphrase)

        #expect(imported == originals.count)
        let restored = try await target.loadMessages()
        #expect(restored == originals, "Ни одно поле не должно потеряться")
    }

    @Test func export_containsNoPlaintext() async throws {
        let stack = CoreDataTestStack.makeInMemory()
        let store = MessageStore(context: stack.container.viewContext)
        try await store.saveMessage(CoreDataTestStack.message("секретный текст", from: "Боб", status: .sent))

        let data = try await service(store).export(passphrase: passphrase)

        #expect(!data.contains(Data("секретный текст".utf8)))
        #expect(!data.contains(Data(passphrase.utf8)))
    }

    @Test func import_withWrongPassphrase_keepsStoreEmpty() async throws {
        let sourceStack = CoreDataTestStack.makeInMemory()
        let source = MessageStore(context: sourceStack.container.viewContext)
        try await source.saveMessage(CoreDataTestStack.message("привет", from: "Боб", status: .sent))
        let data = try await service(source).export(passphrase: passphrase)

        let targetStack = CoreDataTestStack.makeInMemory()
        let target = MessageStore(context: targetStack.container.viewContext)

        await #expect(throws: BackupCipherError.authenticationFailed) {
            try await self.service(target).importBackup(data, passphrase: "чужой пароль")
        }
        #expect(try await target.loadMessages().isEmpty)
    }

    @Test func import_isAdditive_andDoesNotOverwriteLocalState() async throws {
        let sourceStack = CoreDataTestStack.makeInMemory()
        let source = MessageStore(context: sourceStack.container.viewContext)
        let original = CoreDataTestStack.message("статус на телефоне новее", from: "Боб", status: .sending)
        try await source.saveMessage(original)
        let data = try await service(source).export(passphrase: passphrase)

        let targetStack = CoreDataTestStack.makeInMemory()
        let target = MessageStore(context: targetStack.container.viewContext)
        try await target.saveMessage(original)
        var local = original
        local.status = .sent
        try await target.saveMessage(local)

        let imported = try await service(target).importBackup(data, passphrase: passphrase)

        #expect(imported == 0)
        let restored = try await target.loadMessages()
        #expect(restored.count == 1)
        #expect(restored.first?.status == .sent, "Своя история важнее копии")
    }

    @Test func emptyHistory_isNotExportable() async throws {
        let stack = CoreDataTestStack.makeInMemory()
        let store = MessageStore(context: stack.container.viewContext)

        await #expect(throws: MessageBackupError.emptyHistory) {
            try await self.service(store).export(passphrase: self.passphrase)
        }
    }
}
