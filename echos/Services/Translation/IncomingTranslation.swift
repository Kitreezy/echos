//
//  IncomingTranslation.swift
//  echos
//
//  Перевод входящих сообщений на язык телефона — только на устройстве.
//
//  Зачем отдельный сервис, а не работа в ячейке: перевод приходит пачкой,
//  его ждут, он может не скачаться, его надо уметь отменить при смене чата.
//  Ячейка должна только показать готовую строку и кнопку «перевод/оригинал».
//
//  Язык сообщения определяется системой. Если это уже язык телефона —
//  переводить нечего: иначе двуязычная переписка превращалась бы в кашу из
//  переводов. Свои сообщения не переводим: это наш текст.
//

import Foundation
import NaturalLanguage
import Translation

/// Можно ли на этом устройстве переводить входящие.
///
/// `TranslationSession` есть с iOS 18, но в интерфейсе фича показывается
/// только с iOS 26 — там же, где пересказ, и на той же системной модели.
/// Сервис собирается под 18: тесты не должны ждать новый симулятор.
enum IncomingTranslationSupport {
    static var isAvailable: Bool {
        if #available(iOS 26.0, *) {
            return true
        }
        return false
    }
}

/// Что с переводом прямо сейчас. Экрану этого хватает, чтобы показать
/// скачивание, ошибку или готовые строки.
enum TranslationPhase: Equatable, Sendable {
    /// Переводить нечего: выключено, нет входящих или язык уже наш.
    case idle
    /// Нужны языки: человек должен разрешить скачивание.
    case needsDownload(source: Locale.Language, target: Locale.Language)
    /// Пачка в работе.
    case processing
    /// Переводы на месте.
    case active
    /// Не получилось. `message` уже готов к показу человеку.
    case failed(String)

    var isActive: Bool {
        self == .active
    }
}

/// Где сервис берёт системные ручки. В приложении — настоящие, в тестах —
/// подделки: сам сервис не трогает `LanguageAvailability` напрямую, и его
/// решения проверяются без скачанных языков.
@MainActor
struct IncomingTranslationEnvironment {
    var targetLanguage: @MainActor () -> Locale.Language
    var detectLanguage: @MainActor (String) async -> Locale.Language?
    var readiness: @MainActor (Locale.Language, Locale.Language) async -> TranslationReadiness
    var translator: @MainActor (Locale.Language, Locale.Language) -> any Translating
    var readSetting: @MainActor (String) -> Bool
    var writeSetting: @MainActor (String, Bool) -> Void
    var debounce: Duration
    var downloadPollInterval: Duration

    /// Настоящие системные ручки. `TranslationSession` создаётся во вью
    /// (`DownloadTranslationSheet`), поэтому здесь только подготовка.
    static var live: IncomingTranslationEnvironment {
        IncomingTranslationEnvironment(
            targetLanguage: { Locale.current.language },
            detectLanguage: { text in
                guard let code = try? await NLLanguageRecognizer.dominantLanguage(for: text) else {
                    return nil
                }
                return Locale.Language(identifier: code.rawValue)
            },
            readiness: { source, target in
                if #available(iOS 26.0, *) {
                    return await availability(source: source, target: target)
                }
                return .unsupported
            },
            translator: { source, target in
                if #available(iOS 26.0, *) {
                    return InstalledTranslator(source: source, target: target)
                }
                return UnavailableTranslator()
            },
            readSetting: { address in
                UserSettings.translatesIncoming(for: address)
            },
            writeSetting: { address, enabled in
                UserSettings.setTranslatesIncoming(enabled, for: address)
            },
            debounce: .milliseconds(250),
            downloadPollInterval: .seconds(2)
        )
    }

    @available(iOS 26.0, *)
    private static func availability(source: Locale.Language,
                                     target: Locale.Language) async -> TranslationReadiness {
        let availability = LanguageAvailability()
        let status = await availability.status(from: source, to: target)
        switch status {
        case .installed:
            return .ready
        case .supported:
            return .needsDownload
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }
}

/// Что сказала система про пару языков. Свой тип, чтобы тесты не зависели
/// от `LanguageAvailability.Status`.
enum TranslationReadiness: Equatable, Sendable {
    case ready
    case needsDownload
    case unsupported
}

/// Заглушка для старых систем: ветка недостижима, но компилятор требует
/// вернуть хоть что-то.
@MainActor
private final class UnavailableTranslator: Translating {
    func translate(_ texts: [String]) async throws -> [String] {
        throw IncomingTranslationFailure.unavailable
    }
}

/// Что сказать человеку, если перевод не получился. Как `DigestFailure`:
/// готовая строка, а не системная ошибка.
struct IncomingTranslationFailure: Error, Equatable {
    let message: String

    static let unavailable = IncomingTranslationFailure(
        message: String(localized: "На этом устройстве перевод недоступен.")
    )
}

/// Сервис перевода входящих. Один на открытый чат: `address` и сообщения
/// приходят из `ChatViewModel`, переводы читает лента.
@Observable
@MainActor
final class IncomingTranslation {

    // MARK: - Наблюдаемое

    /// Что показать человеку: ошибку, скачивание или готовые переводы.
    private(set) var phase: TranslationPhase = .idle
    /// Меняется на каждый перевод или его сброс — лента перерисовывается.
    private(set) var revision = 0 {
        didSet { onChange?() }
    }

    /// Экран подписывается один раз: `revision` меняется и из фоновой
    /// работы, а `withObservationTracking` в цикле пришлось бы отменять
    /// вручную и он держал бы подвешенное продолжение.
    var onChange: (@MainActor () -> Void)?

    /// Адрес переписки, к которой относятся переводы. `nil` — вне чата.
    private(set) var address: String?
    /// Включено ли для этой переписки. Настройка хранится по адресу.
    private(set) var isEnabled = false

    // MARK: - Внутреннее

    private let environment: IncomingTranslationEnvironment
    private var messages: [Message] = []
    private var translations: [UUID: String] = [:]
    private var translatedIDs: Set<UUID> = []
    private var sourceLanguage: Locale.Language?
    private var targetLanguage: Locale.Language
    private var generation = 0
    private var processingTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?

    /// Сколько последних сообщений переводим. Вся история в один batch не
    /// влезает и переводилась бы минутами; человеку нужен хвост переписки.
    private let tailLimit = 40
    /// Размер пачки: меньше — больше круглых поездок к модели, больше —
    /// дольше ждать первую строку. 16 — компромисс.
    private let batchSize = 16

    init(environment: IncomingTranslationEnvironment = .live) {
        self.environment = environment
        self.targetLanguage = environment.targetLanguage()
    }

    isolated deinit {
        processingTask?.cancel()
        downloadTask?.cancel()
    }

    // MARK: - Для экрана

    func translation(for id: UUID) -> String? {
        translations[id]
    }

    /// Включить «переводить входящие в этом чате». Первый запуск — сразу,
    /// последующие — по состоянию настройки.
    func setEnabled(_ enabled: Bool) {
        guard let address, enabled != isEnabled else {
            return
        }
        isEnabled = enabled
        environment.writeSetting(address, enabled)
        if enabled {
            phase = .idle
            revision += 1
            schedule(immediately: true)
        } else {
            generation += 1
            cancelWork()
            translations.removeAll()
            translatedIDs.removeAll()
            phase = .idle
            revision += 1
        }
    }

    /// Открыли чат (или перечитали ленту после импорта).
    func configure(address: String?, messages: [Message]) {
        let addressChanged = self.address != address
        self.address = address
        self.messages = messages

        if addressChanged {
            generation += 1
            cancelWork()
            translations.removeAll()
            translatedIDs.removeAll()
            sourceLanguage = nil
            phase = .idle
            revision += 1
            isEnabled = address.map(environment.readSetting) ?? false
        }

        // Настройка могла измениться в другом чате/на перезапуске.
        if let address {
            let stored = environment.readSetting(address)
            if stored != isEnabled {
                isEnabled = stored
                if stored {
                    phase = .idle
                }
            }
        }

        guard isEnabled, !messages.isEmpty else {
            generation += 1
            cancelWork()
            translations.removeAll()
            translatedIDs.removeAll()
            phase = .idle
            revision += 1
            return
        }

        revision += 1
        schedule(immediately: false)
    }

    /// Явно повторить неудавшийся перевод или дождаться скачивания.
    func retry() {
        guard isEnabled else {
            return
        }
        phase = .idle
        revision += 1
        schedule(immediately: true)
    }

    /// Языки скачались — вью сообщает сервису, что можно продолжать.
    func downloadFinished() {
        guard case .needsDownload = phase else {
            return
        }
        phase = .idle
        revision += 1
        schedule(immediately: true)
    }

    /// Скачивание не удалось: повторять бесконечно нельзя, человек должен
    /// увидеть, что делать.
    func downloadFailed(_ message: String) {
        guard case .needsDownload = phase else {
            return
        }
        phase = .failed(message)
        revision += 1
    }

    // MARK: - Работа

    private func schedule(immediately: Bool) {
        generation += 1
        let generation = generation
        processingTask?.cancel()
        downloadTask?.cancel()

        processingTask = Task { [weak self] in
            guard let self else {
                return
            }
            await self.process(generation: generation, immediately: immediately)
        }
    }

    private func cancelWork() {
        processingTask?.cancel()
        downloadTask?.cancel()
        processingTask = nil
        downloadTask = nil
    }

    private func process(generation: Int, immediately: Bool) async {
        if !immediately, environment.debounce > .zero {
            try? await Task.sleep(for: environment.debounce)
        }
        guard !Task.isCancelled, generation == self.generation else {
            return
        }

        let pending = translatableMessages().filter { !translatedIDs.contains($0.id) }
        guard !pending.isEmpty else {
            if case .failed = phase {
                return
            }
            if case .needsDownload = phase {
                return
            }
            let next: TranslationPhase = translations.isEmpty ? .idle : .active
            if phase != next {
                phase = next
                revision += 1
            }
            return
        }

        let source = await detectSource(for: pending)
        guard !Task.isCancelled, generation == self.generation else {
            return
        }
        guard let source else {
            phase = .idle
            revision += 1
            return
        }

        if source.languageCode == targetLanguage.languageCode {
            phase = .idle
            revision += 1
            return
        }

        let readiness = await environment.readiness(source, targetLanguage)
        guard !Task.isCancelled, generation == self.generation else {
            return
        }
        switch readiness {
        case .unsupported:
            phase = .failed(String(localized: "На этом устройстве перевод недоступен."))
            revision += 1
            return
        case .needsDownload:
            phase = .needsDownload(source: source, target: targetLanguage)
            revision += 1
            return
        case .ready:
            break
        }

        phase = .processing
        revision += 1
        await translate(pending, source: source, generation: generation)
    }

    private func translate(_ pending: [Message],
                           source: Locale.Language,
                           generation: Int) async {
        guard !Task.isCancelled, generation == self.generation else {
            return
        }
        let translator = environment.translator(source, targetLanguage)
        let batches = messageBatches(pending)

        for batch in batches {
            guard !Task.isCancelled, generation == self.generation else {
                return
            }
            do {
                let translated = try await translator.translate(batch.map(\.text))
                guard !Task.isCancelled, generation == self.generation else {
                    return
                }
                guard translated.count == batch.count else {
                    throw IncomingTranslationFailure(
                        message: String(localized: "Переводчик вернул не все строки.")
                    )
                }
                for (message, text) in zip(batch, translated) {
                    translations[message.id] = text
                    translatedIDs.insert(message.id)
                }
                phase = .active
                revision += 1
            } catch is CancellationError {
                return
            } catch {
                phase = .failed(describe(error))
                revision += 1
                return
            }
        }
        if phase != .active {
            phase = .active
            revision += 1
        }
    }

    /// Определяем язык только у переводимых сообщений: своё и голосовое
    /// не считаем — иначе телефон, у которого весь чат свой, зря дёргал бы
    /// системный детектор.
    private func detectSource(for messages: [Message]) async -> Locale.Language? {
        let text = messages.lazy.map(\.text).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let text else {
            return nil
        }
        return await environment.detectLanguage(text)
    }

    /// Входящие, без голосовых, только хвост переписки и без пустых.
    private func translatableMessages() -> [Message] {
        messages.filter { message in
            !message.isFromMe
                && message.voice == nil
                && message.mosaic == nil
                && !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.suffix(tailLimit).map { $0 }
    }

    private func messageBatches(_ messages: [Message]) -> [[Message]] {
        var batches: [[Message]] = []
        var start = 0
        while start < messages.count {
            let end = min(start + batchSize, messages.count)
            batches.append(Array(messages[start..<end]))
            start = end
        }
        return batches
    }

    private func describe(_ error: Error) -> String {
        if let failure = error as? IncomingTranslationFailure {
            return failure.message
        }
        if let failure = error as? DigestFailure {
            return failure.message
        }
        return String(localized: "Не удалось перевести сообщения. Попробуйте ещё раз.")
    }
}
