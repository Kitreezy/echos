//
//  AsyncTimeoutTests.swift
//  echosTests
//
//  Unit: дедлайн асинхронных операций — кто первый, тот и отвечает;
//  опоздавший результат не воскрешает гонку; отмена снаружи проходит.
//

import Foundation
import Testing
@testable import echos

@MainActor
struct AsyncTimeoutTests {

    @Test func fastOperation_winsWithValue() async throws {
        let value = try await withTimeout(.seconds(5)) {
            42
        }
        #expect(value == 42)
    }

    @Test func slowOperation_losesWithTimeoutError() async {
        do {
            _ = try await withTimeout(.milliseconds(50)) {
                try? await Task.sleep(for: .seconds(10))
                return 1
            }
            Issue.record("Зависшая операция должна была проиграть таймауту")
        } catch let error as TimeoutError {
            #expect(error.duration == .milliseconds(50))
        } catch {
            Issue.record("Ждали TimeoutError, получили \(error)")
        }
    }

    @Test func operationError_propagatesImmediately() async {
        struct Broken: Error {}
        let started = ContinuousClock.now
        do {
            _ = try await withTimeout(.seconds(10)) {
                throw Broken()
            }
            Issue.record("Ошибка операции должна была проброситься")
        } catch is Broken {
            // Ошибка пришла сразу, не дожидаясь таймаута.
            #expect(ContinuousClock.now - started < .seconds(1))
        } catch {
            Issue.record("Ждали Broken, получили \(error)")
        }
    }

    @Test func lateResult_doesNotResurrectTheRace() async throws {
        // Операция завершается ПОСЛЕ таймаута: гонка уже решена, второго
        // возобновления continuation быть не должно — иначе крэш.
        for _ in 0..<20 {
            do {
                _ = try await withTimeout(.milliseconds(10)) {
                    try? await Task.sleep(for: .milliseconds(30))
                    return 1
                }
            } catch is TimeoutError {
                // ожидаемо
            }
        }
        // Даём опоздавшим операциям доехать: двойное возобновление
        // уронило бы процесс здесь.
        try? await Task.sleep(for: .milliseconds(100))
    }

    @Test func externalCancellation_cancelsWait() async {
        let task = Task { @MainActor in
            try await withTimeout(.seconds(30)) {
                try? await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Отменённое ожидание должно было бросить")
        } catch is CancellationError {
            // ожидаемо
        } catch {
            Issue.record("Ждали CancellationError, получили \(error)")
        }
    }

    // MARK: - Дедлайн на подтверждение подключения

    /// Регрессия: ответ человека на инвайт ждал вечно — алерт за
    /// свёрнутым приложением держал invitationHandler, и приглашение
    /// никогда не получало ответа.
    @Test func approval_neverAnswered_declinesAfterDeadline() async {
        let service = MultipeerService(identity: nil)
        service.approvalTimeout = .milliseconds(50)

        let accepted = await service.askApproval(from: NeverAnsweringApproval(), peerName: "GHOST")

        #expect(!accepted, "Молчание человека — это отказ, а не вечное ожидание")
    }

    @Test func approval_answeredInTime_passesThrough() async {
        let service = MultipeerService(identity: nil)
        service.approvalTimeout = .seconds(5)

        let accepted = await service.askApproval(from: QuickApproval(answer: true), peerName: "Боб")

        #expect(accepted)
    }
}

/// Человек, который не отвечает никогда: алерт висит за свёрнутым
/// приложением.
private final class NeverAnsweringApproval: PeerConnectionApproving {
    func shouldAcceptConnection(from peerName: String) async -> Bool {
        await withCheckedContinuation { _ in
            // Никогда не резюмим — так выглядит забытый алерт.
        }
    }
}

/// Человек, который отвечает сразу.
private final class QuickApproval: PeerConnectionApproving {
    let answer: Bool
    init(answer: Bool) {
        self.answer = answer
    }
    func shouldAcceptConnection(from peerName: String) async -> Bool {
        answer
    }
}
