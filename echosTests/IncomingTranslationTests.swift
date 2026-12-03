//
//  IncomingTranslationTests.swift
//  echosTests
//
//  Перевод входящих: кого переводим, когда ждём языки и что остаётся на
//  экране. Системный переводчик подменён: на CI языковых моделей нет, а
//  решения сервиса — кого брать, что делать при отказе — от модели не
//  зависят.
//

import XCTest
@testable import echos

@MainActor
final class IncomingTranslationTests: XCTestCase {

    private let russian = Locale.Language(identifier: "ru")
    private let english = Locale.Language(identifier: "en")

    /// Среду собираем руками: сервис не трогает `LanguageAvailability` и
    /// `TranslationSession`, поэтому проверяется без скачанных языков.
    private func makeService(
        target: Locale.Language? = nil,
        source: Locale.Language? = nil,
        readiness: @escaping @MainActor () -> TranslationReadiness = { .ready },
        enabled: Bool = true,
        settings: IncomingTranslationSettings = IncomingTranslationSettings()
    ) -> (IncomingTranslation, StubTranslator) {
        let targetLanguage = target ?? russian
        let translator = StubTranslator(target: targetLanguage, failure: nil)
        let environment = IncomingTranslationEnvironment(
            targetLanguage: { targetLanguage },
            detectLanguage: { _ in source ?? self.english },
            readiness: { _, _ in readiness() },
            translator: { _, _ in translator },
            readSetting: { settings.value[$0] ?? enabled },
            writeSetting: { address, enabled in settings.value[address] = enabled },
            debounce: .zero,
            downloadPollInterval: .seconds(60)
        )
        return (IncomingTranslation(environment: environment), translator)
    }

    func test_translatesOnlyForeignIncomingText() async {
        let (service, translator) = makeService()
        let mosaic = Mosaic(columns: 2, rows: 2, cells: ["🟨", "", "", "🟨"])!
        let foreign = Message(text: "Hello", isFromMe: false)
        let messages = [
            foreign,
            Message(text: "Hola", isFromMe: true),
            Message(text: "Bonjour", mosaic: mosaic, isFromMe: false),
            Message(text: "Salut", voice: VoiceAttachment(duration: 1, samples: [], audio: Data()), isFromMe: false),
            Message(text: "   ", isFromMe: false)
        ]

        service.configure(address: "peer", messages: messages)

        let translated = await waitUntil { service.phase.isActive }
        XCTAssertTrue(translated, "Входящее на чужом языке должно перевестись")
        XCTAssertEqual(service.translation(for: foreign.id), "[ru] Hello")
        XCTAssertEqual(translator.received, [["Hello"]], "Своё, мозаика, голос и пустое в переводчик не идут")
        XCTAssertNil(service.translation(for: messages[1].id))
        XCTAssertNil(service.translation(for: messages[2].id))
        XCTAssertNil(service.translation(for: messages[3].id))
    }

    func test_sameLanguage_isNotTranslated() async {
        let (service, translator) = makeService(target: russian, source: russian)
        let message = Message(text: "Привет", isFromMe: false)

        service.configure(address: "peer", messages: [message])
        let idle = await waitUntil { service.phase == .idle }

        XCTAssertTrue(idle)
        XCTAssertNil(service.translation(for: message.id))
        XCTAssertTrue(translator.received.isEmpty, "Переводить уже наш язык нечего")
    }

    func test_missingLanguages_waitForDownloadThenContinue() async {
        var readiness = TranslationReadiness.needsDownload
        let (service, _) = makeService(readiness: { readiness })
        let message = Message(text: "Hello", isFromMe: false)

        service.configure(address: "peer", messages: [message])
        let waiting = await waitUntil {
            if case .needsDownload = service.phase { return true }
            return false
        }
        XCTAssertTrue(waiting)

        readiness = .ready
        service.downloadFinished()

        let translated = await waitUntil { service.phase.isActive }
        XCTAssertTrue(translated)
        XCTAssertEqual(service.translation(for: message.id), "[ru] Hello")
    }

    func test_disabledSetting_doesNothingUntilEnabled() async {
        let settings = IncomingTranslationSettings()
        settings.value["peer"] = false
        let (service, _) = makeService(settings: settings)
        let message = Message(text: "Hello", isFromMe: false)

        service.configure(address: "peer", messages: [message])
        let idle = await waitUntil { service.phase == .idle }
        XCTAssertTrue(idle)
        XCTAssertNil(service.translation(for: message.id))

        service.setEnabled(true)

        let translated = await waitUntil { service.phase.isActive }
        XCTAssertTrue(translated)
        XCTAssertEqual(service.translation(for: message.id), "[ru] Hello")
        XCTAssertEqual(settings.value["peer"], true)
    }

    func test_failure_canBeRetried() async {
        let (service, translator) = makeService()
        translator.failure = IncomingTranslationFailure.unavailable
        let message = Message(text: "Hello", isFromMe: false)

        service.configure(address: "peer", messages: [message])
        let failed = await waitUntil {
            if case .failed = service.phase { return true }
            return false
        }
        XCTAssertTrue(failed)
        XCTAssertNil(service.translation(for: message.id))

        translator.failure = nil
        service.retry()

        let translated = await waitUntil { service.phase.isActive }
        XCTAssertTrue(translated, "Повтор после ошибки должен переводить те же сообщения")
        XCTAssertEqual(service.translation(for: message.id), "[ru] Hello")
    }

    func test_turningOff_clearsTranslation() async {
        let (service, _) = makeService()
        let message = Message(text: "Hello", isFromMe: false)

        service.configure(address: "peer", messages: [message])
        _ = await waitUntil { service.phase.isActive }

        service.setEnabled(false)

        XCTAssertEqual(service.phase, .idle)
        XCTAssertNil(service.translation(for: message.id))
    }

    func test_changingConversation_dropsPreviousTranslations() async {
        let (service, _) = makeService()
        let first = Message(text: "Hello", isFromMe: false)
        let second = Message(text: "Hi", isFromMe: false)

        service.configure(address: "first", messages: [first])
        _ = await waitUntil { service.phase.isActive }
        XCTAssertEqual(service.translation(for: first.id), "[ru] Hello")

        service.configure(address: "second", messages: [second])
        let translated = await waitUntil { service.phase.isActive }

        XCTAssertTrue(translated)
        XCTAssertNil(service.translation(for: first.id), "Переводы чужого чата не должны протекать в новый")
        XCTAssertEqual(service.translation(for: second.id), "[ru] Hi")
    }
}

@MainActor
private final class IncomingTranslationSettings {
    var value: [String: Bool] = [:]
}
