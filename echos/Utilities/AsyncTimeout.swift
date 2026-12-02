//
//  AsyncTimeout.swift
//  echos
//
//  Дедлайн для асинхронной операции.
//
//  Task group здесь не годится: перед выходом она дожидается всех детей, а
//  `sendPing` с колбэком и `send` у `URLSessionWebSocketTask` на отмену не
//  реагируют. Таймаут, ждущий зависшую операцию, ничего не ограничивает.
//  Поэтому результат отдаётся через continuation тому, кто успел первым, а
//  проигравшую операцию отменяют и бросают — она доживёт до закрытия сокета.
//

import Foundation

/// Операция, которой отведено не больше `timeout`.
@MainActor
func withTimeout<T: Sendable>(_ timeout: Duration,
                              _ operation: @escaping @MainActor () async throws -> T) async throws -> T {
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.start(continuation, timeout: timeout, operation: operation)
        }
    } onCancel: {
        Task { @MainActor in race.finish(.failure(CancellationError())) }
    }
}

/// Кто первый — операция, таймер или отмена снаружи — тот и возобновляет.
/// Всё на главном акторе, поэтому «первый» определяется без замков: шаги
/// не перемежаются.
@MainActor
private final class TimeoutRace<T: Sendable> {

    private var continuation: CheckedContinuation<T, Error>?
    private var isFinished = false
    private var tasks: [Task<Void, Never>] = []

    func start(_ continuation: CheckedContinuation<T, Error>,
               timeout: Duration,
               operation: @escaping @MainActor () async throws -> T) {
        // Отмена снаружи могла прийти раньше, чем continuation появился.
        guard !isFinished else {
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation

        tasks.append(Task { @MainActor in
            do {
                finish(.success(try await operation()))
            } catch {
                finish(.failure(error))
            }
        })
        tasks.append(Task { @MainActor in
            guard (try? await Task.sleep(for: timeout)) != nil else {
                return
            }
            finish(.failure(TimeoutError(duration: timeout)))
        })
    }

    func finish(_ result: Result<T, Error>) {
        guard !isFinished else {
            return
        }
        isFinished = true
        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
        continuation = nil
    }
}

/// Операция не уложилась в отведённое время.
struct TimeoutError: Error, Equatable, LocalizedError {
    let duration: Duration

    var errorDescription: String? {
        String(localized: "Нет ответа за \(duration)")
    }
}
