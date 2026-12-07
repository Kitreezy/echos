//
//  ShareInboxTests.swift
//  echosTests
//
//  Unit: общий ящик share-расширения — запись, чтение и очистка. Реальный
//  App Group недоступен в тестовом процессе, поэтому контейнер подменяем
//  временной папкой.
//

import Foundation
import Testing
@testable import echos

struct ShareInboxTests {

    private func makeContainer() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "ShareInboxTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func textRoundTrip_andRemove() throws {
        let root = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = ShareInbox.Item(text: "  привет  ")
        let url = try item.write(in: root)

        let pending = try ShareInbox.pending(in: root)
        #expect(pending.count == 1)
        #expect(pending.first?.item.text == "привет")
        #expect(pending.first?.url == url)

        ShareInbox.remove(url)
        #expect(try ShareInbox.pending(in: root).isEmpty)
    }

    @Test func emptyItem_isNotWritten() throws {
        let root = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ShareInboxError.emptyItem) {
            try ShareInbox.Item(text: "   ").write(in: root)
        }
        #expect(try ShareInbox.pending(in: root).isEmpty)
    }

    /// Битый JSON не должен блокировать очередь: при чтении он выкидывается,
    /// остальные вложения остаются.
    @Test func brokenFile_isSkipped() throws {
        let root = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try ShareInbox.Item(text: "живое").write(in: root)
        let directory = try ShareInbox.directory(in: root)
        try Data("not json".utf8).write(to: directory.appending(path: "share-broken.json"))

        let pending = try ShareInbox.pending(in: root)
        #expect(pending.count == 1)
        #expect(pending.first?.item.text == "живое")
    }
}
