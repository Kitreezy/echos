//
//  ShareInbox.swift
//  echos
//
//  Общий ящик между расширением «Поделиться» и приложением.
//
//  Расширение из другого приложения не может писать в Core Data и не умеет
//  открыть чат: у него нет ни модели, ни ключей. Поэтому оно кладёт один
//  JSON в App Group и просит приложение открыться по `echos://share`.
//  Приложение забирает файл, показывает выбор собеседника и отправляет.
//
//  Файл защищён Complete Protection: содержимое share — чужие фото и текст,
//  им незачем переживать блокировку телефона в читаемом виде.
//

import Foundation
import ImageIO
import UIKit

enum ShareInboxError: Error, Equatable {
    case missingContainer
    case emptyItem
}

/// Ящик обмена. Все методы статические: ни расширению, ни приложению не
/// нужно держать состояние между запусками.
enum ShareInbox {

    static let appGroupID = "group.com.kitreezy.echos"
    /// Ссылка-просьба открыть экран выбора собеседника.
    static let deepLink = URL(string: "echos://share")!

    /// Что именно передали из другого приложения.
    struct Item: Codable, Equatable, Sendable {
        let id: UUID
        /// Подпись или сам текст. `nil` — подписи нет.
        let text: String?
        let image: MessageImage?
        let createdAt: Date

        init(id: UUID = UUID(),
             text: String? = nil,
             image: MessageImage? = nil,
             createdAt: Date = Date()) {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.id = id
            self.text = trimmed.flatMap { $0.isEmpty ? nil : String($0.prefix(4000)) }
            self.image = image
            self.createdAt = createdAt
        }

        var isEmpty: Bool {
            text == nil && image == nil
        }

        /// Положить элемент в ящик. Возвращает URL — в тестах и для логов.
        @discardableResult
        func write(in container: URL? = nil,
                   fileManager: FileManager = .default) throws -> URL {
            guard !isEmpty else {
                throw ShareInboxError.emptyItem
            }
            let directory = try ShareInbox.directory(in: container, fileManager: fileManager)
            let url = directory.appending(path: "share-\(id.uuidString).json")
            let data = try JSONEncoder().encode(self)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            try? fileManager.setAttributes([.protectionKey: FileProtectionType.complete],
                                           ofItemAtPath: directory.path)
            ShareInbox.removeStale(in: directory, fileManager: fileManager)
            return url
        }
    }

    /// Файл на диске плюс его URL: после показа ящик надо очистить.
    struct Pending {
        let url: URL
        let item: Item
    }

    /// Где лежит ящик. `nil` — App Group недоступна (нет entitlement).
    static func containerURL(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static func directory(in container: URL? = nil,
                          fileManager: FileManager = .default) throws -> URL {
        guard let root = container ?? containerURL(fileManager: fileManager) else {
            throw ShareInboxError.missingContainer
        }
        let directory = root
            .appending(path: "Library", directoryHint: .isDirectory)
            .appending(path: "Application Support", directoryHint: .isDirectory)
            .appending(path: "ShareInbox", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // В iCloud-копию чужие share-файлы не нужны: это очередь на отправку,
        // а не пользовательские данные.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try? mutable.setResourceValues(values)
        return directory
    }

    /// Всё, что ждёт отправки. Битые файлы пропускаем: один испорченный
    /// share не должен блокировать остальные.
    static func pending(in container: URL? = nil,
                        fileManager: FileManager = .default) throws -> [Pending] {
        let directory = try directory(in: container, fileManager: fileManager)
        let urls = try fileManager.contentsOfDirectory(at: directory,
                                                       includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        var result: [Pending] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let item = try? decoder.decode(Item.self, from: data),
                  !item.isEmpty else {
                try? fileManager.removeItem(at: url)
                continue
            }
            result.append(Pending(url: url, item: item))
        }
        return result.sorted { $0.item.createdAt < $1.item.createdAt }
    }

    static func remove(_ url: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: url)
    }

    /// Сжать и повернуть фото один раз — в расширении, а не в чате.
    /// 1600 px по большей стороне хватает для экрана и не раздувает payload.
    static func image(from data: Data, maxPixel: Int = 1600) -> MessageImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = UIImage(cgImage: cgImage)
        guard let jpeg = image.jpegData(compressionQuality: 0.8) else {
            return nil
        }
        return MessageImage(data: jpeg, width: cgImage.width, height: cgImage.height)
    }

    private static func removeStale(in directory: URL, fileManager: FileManager) {
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let urls = (try? fileManager.contentsOfDirectory(at: directory,
                                                         includingPropertiesForKeys: [.contentModificationDateKey]))
            ?? []
        for url in urls {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate,
                modified < cutoff else {
                continue
            }
            try? fileManager.removeItem(at: url)
        }
    }
}
