//
//  BackupCipherTests.swift
//  EchosCryptoTests
//
//  Парольный конверт резервной копии: тот же пароль открывает, чужой —
//  нет, а подмена заголовка или шифртекста ломает тег, а не тихо меняет
//  данные.
//

import Foundation
import Testing
@testable import EchosCrypto

struct BackupCipherTests {

    private struct Payload: Codable, Equatable {
        let messages: [String]
    }

    /// Настоящее число итераций делает каждый тест заметно медленнее;
    /// формат от него не зависит, поэтому в тестах — маленькое.
    private let cipher = BackupCipher(iterations: 1_000)
    private let payload = Payload(messages: ["привет", "как дела?"])
    private let passphrase = "correct horse battery staple"

    @Test func roundTrip_withSamePassphrase() throws {
        let file = try cipher.seal(payload, passphrase: passphrase)

        let opened: Payload = try cipher.open(Payload.self, from: file, passphrase: passphrase)

        #expect(opened == payload)
    }

    @Test func plaintext_isNotInTheFile() throws {
        let file = try cipher.seal(payload, passphrase: passphrase)

        #expect(!file.contains(Data("привет".utf8)))
        #expect(!file.contains(Data(passphrase.utf8)))
    }

    @Test func wrongPassphrase_failsAuthentication() throws {
        let file = try cipher.seal(payload, passphrase: passphrase)

        #expect(throws: BackupCipherError.authenticationFailed) {
            try cipher.open(Payload.self, from: file, passphrase: "не тот пароль")
        }
    }

    @Test func emptyPassphrase_isRejectedOnBothSides() throws {
        #expect(throws: BackupCipherError.emptyPassphrase) {
            try cipher.seal(payload, passphrase: "")
        }

        let file = try cipher.seal(payload, passphrase: passphrase)
        #expect(throws: BackupCipherError.emptyPassphrase) {
            try cipher.open(Payload.self, from: file, passphrase: "")
        }
    }

    @Test func samePassphrase_producesDifferentFiles() throws {
        let first = try cipher.seal(payload, passphrase: passphrase)
        let second = try cipher.seal(payload, passphrase: passphrase)

        #expect(first != second, "Соль и nonce должны быть свежими на каждый файл")
    }

    @Test func tamperedCiphertext_fails() throws {
        var file = try cipher.seal(payload, passphrase: passphrase)
        file[file.index(before: file.endIndex)] ^= 0xFF

        #expect(throws: BackupCipherError.authenticationFailed) {
            try cipher.open(Payload.self, from: file, passphrase: passphrase)
        }
    }

    @Test func tamperedSalt_fails() throws {
        var file = try cipher.seal(payload, passphrase: passphrase)
        // Соль — последние 16 байт заголовка, перед шифртекстом.
        let saltStart = BackupCipher.magic.count + 1 + 4
        file[saltStart] ^= 0xFF

        #expect(throws: BackupCipherError.authenticationFailed) {
            try cipher.open(Payload.self, from: file, passphrase: passphrase)
        }
    }

    @Test func foreignFile_isRejected() throws {
        #expect(throws: BackupCipherError.malformedFile) {
            try cipher.open(Payload.self, from: Data(repeating: 0, count: 100), passphrase: passphrase)
        }
    }

    @Test func truncatedFile_isRejected() throws {
        let file = try cipher.seal(payload, passphrase: passphrase)

        #expect(throws: BackupCipherError.malformedFile) {
            try cipher.open(Payload.self, from: file.prefix(10), passphrase: passphrase)
        }
    }

    @Test func newerVersion_isRejected() throws {
        var file = try cipher.seal(payload, passphrase: passphrase)
        file[BackupCipher.magic.count] = BackupCipher.currentVersion + 1

        #expect(throws: BackupCipherError.unsupportedVersion(BackupCipher.currentVersion + 1)) {
            try cipher.open(Payload.self, from: file, passphrase: passphrase)
        }
    }

    /// Число итераций берётся из файла: копия, собранная старой сборкой,
    /// открывается и после смены ориентира. Заодно тот же пароль даёт тот
    /// же ключ.
    @Test func iterations_areReadFromTheFile() throws {
        let file = try cipher.seal(payload, passphrase: passphrase)

        let opened: Payload = try BackupCipher().open(Payload.self, from: file, passphrase: passphrase)

        #expect(opened == payload)
    }

    /// Заголовок с абсурдным числом итераций не должен заставлять считать
    /// его часами.
    @Test func absurdIterations_areRejected() throws {
        var file = try cipher.seal(payload, passphrase: passphrase)
        let iterationsStart = BackupCipher.magic.count + 1
        file[iterationsStart..<(iterationsStart + 4)] = Data([0xFF, 0xFF, 0xFF, 0xFF])

        #expect(throws: BackupCipherError.malformedFile) {
            try cipher.open(Payload.self, from: file, passphrase: passphrase)
        }
    }
}
