//
//  BackupCipher.swift
//  EchosCrypto
//
//  Парольный конверт для резервной копии переписки.
//
//  Зачем отдельно от `ConversationCipher`: тот шифрует переписку ключом,
//  выведенным из пары личностей, и живёт, пока живы ключи. Резервную копию
//  уносят на другое устройство или в файловое хранилище, и открыть её
//  должен человек — паролем, а не ключом, которого у нового устройства нет.
//
//  Ключ выводится PBKDF2-HMAC-SHA256 с случайной солью: один и тот же
//  пароль даёт разные ключи для разных файлов, а перебор стоит времени.
//  Заголовок (магия, версия, число итераций, соль) входит в проверяемые
//  данные AES-GCM: подменить итерации или соль, не сломав тег, нельзя.
//

import CommonCrypto
import CryptoKit
import Foundation

public enum BackupCipherError: Error, Equatable {
    /// Пустой пароль ничего не защищает — это не бэкап, а открытый файл.
    case emptyPassphrase
    /// Файл не нашего формата, обрезан или заголовок противоречив.
    case malformedFile
    /// Версия схемы новее, чем умеет эта сборка.
    case unsupportedVersion(UInt8)
    /// Пароль не тот или файл изменён: AES-GCM не сошёлся тегом.
    case authenticationFailed
}

/// Формат файла:
///
///     magic (8) | version (1) | iterations (4, big-endian) | salt (16) | box
///
/// `box` — `AES.GCM.SealedBox.combined`: nonce + шифртекст + тег.
public struct BackupCipher: Sendable {

    public static let currentVersion: UInt8 = 1

    /// Ориентир OWASP для PBKDF2-HMAC-SHA256. В файле число хранится:
    /// старые копии остаются открываемыми, даже если ориентир вырастет.
    public static let defaultIterations = 210_000

    /// Потолок для числа из файла: чужой заголовок не должен превращать
    /// открытие копии в многочасовой перебор.
    static let maxIterations = 10_000_000

    static let magic = Data("ECHOSBK1".utf8)
    static let saltLength = 16
    static let keyLength = 32

    private let iterations: Int

    /// - Parameter iterations: только для тестов: настоящее число итераций
    ///   в проде — `defaultIterations`. В файл оно всё равно пишется, и
    ///   открытие берёт его оттуда, а не из инициализатора.
    public init(iterations: Int = BackupCipher.defaultIterations) {
        self.iterations = iterations
    }

    public func seal<T: Encodable>(_ value: T, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else {
            throw BackupCipherError.emptyPassphrase
        }

        let salt = Self.randomBytes(count: Self.saltLength)
        let header = Self.header(iterations: iterations, salt: salt)
        let key = try Self.deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let plaintext = try JSONEncoder().encode(value)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: header)

        guard let combined = box.combined else {
            throw BackupCipherError.malformedFile
        }
        return header + combined
    }

    public func open<T: Decodable>(_ type: T.Type, from file: Data, passphrase: String) throws -> T {
        guard !passphrase.isEmpty else {
            throw BackupCipherError.emptyPassphrase
        }

        let (header, salt, iterations) = try Self.parseHeader(file)
        let key = try Self.deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)

        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(combined: file.dropFirst(header.count))
        } catch {
            throw BackupCipherError.malformedFile
        }

        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: key, authenticating: header)
        } catch {
            throw BackupCipherError.authenticationFailed
        }

        do {
            return try JSONDecoder().decode(type, from: plaintext)
        } catch {
            throw BackupCipherError.malformedFile
        }
    }

    // MARK: - Заголовок

    private static func header(iterations: Int, salt: Data) -> Data {
        var data = magic
        data.append(currentVersion)
        var bigEndian = UInt32(iterations).bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
        data.append(salt)
        return data
    }

    private static func parseHeader(_ file: Data) throws -> (header: Data, salt: Data, iterations: Int) {
        let headerLength = magic.count + 1 + 4 + saltLength
        guard file.count > headerLength else {
            throw BackupCipherError.malformedFile
        }
        guard file.prefix(magic.count) == magic else {
            throw BackupCipherError.malformedFile
        }

        let version = file[file.startIndex + magic.count]
        guard version == currentVersion else {
            throw BackupCipherError.unsupportedVersion(version)
        }

        let iterationsStart = file.startIndex + magic.count + 1
        let iterationsEnd = iterationsStart + 4
        let iterations = file[iterationsStart..<iterationsEnd].reduce(0) { ($0 << 8) | Int($1) }
        guard iterations > 0, iterations <= maxIterations else {
            throw BackupCipherError.malformedFile
        }

        let salt = Data(file[iterationsEnd..<(iterationsEnd + saltLength)])
        return (Data(file.prefix(headerLength)), salt, iterations)
    }

    // MARK: - Ключ и случайность

    private static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        var password = Array(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: keyLength)

        let status = password.withUnsafeMutableBufferPointer { password in
            salt.withUnsafeBytes { salt in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    password.baseAddress?.withMemoryRebound(to: CChar.self, capacity: password.count) { $0 },
                    password.count,
                    salt.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw BackupCipherError.malformedFile
        }
        return SymmetricKey(data: derived)
    }

    private static func randomBytes(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
