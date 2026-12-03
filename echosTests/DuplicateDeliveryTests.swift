//
//  DuplicateDeliveryTests.swift
//  echosTests
//
//  Одно и то же сообщение, пришедшее дважды.
//
//  На плохой сети отправитель не знает, дошло ли сообщение: отправка
//  оборвалась по таймауту, а байты, может быть, уже ушли. Он шлёт ещё раз —
//  и правильно, иначе сообщение терялось бы. Значит, повторы — штатная
//  ситуация, и разбираться с ними должен получатель.
//

import Foundation
import Testing
@testable import echos

@MainActor
struct DuplicateDeliveryTests {

    private func makeViewModel(transport: LoopbackTransport,
                               store: SpyMessageStore = SpyMessageStore()) async -> ChatViewModel {
        let viewModel = ChatViewModel()
        viewModel.persistenceFlushInterval = .milliseconds(50)
        viewModel.initialize(transport: transport, store: store, strokes: SpyStrokeStore())
        _ = await waitUntil { transport.pipelinesConnected >= 1 }
        return viewModel
    }

    private func payload(_ text: String) -> MessagePayload {
        MessagePayload(from: Message(text: text, isFromMe: false), senderName: "Bob")
    }

    @Test func sameMessageTwice_isShownOnce() async {
        let transport = LoopbackTransport()
        let viewModel = await makeViewModel(transport: transport)
        viewModel.currentConversationPeer = "bob"
        viewModel.isConversationOnScreen = true

        let message = payload("привет")
        transport.emit(message: message, from: "bob")
        transport.emit(message: message, from: "bob")
        transport.emit(message: payload("второе"), from: "bob")
        _ = await waitUntil { viewModel.messages.count >= 2 }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(viewModel.messages.map(\.text) == ["привет", "второе"])
    }

    @Test func sameMessageTwice_isCountedAsOneUnread() async {
        let transport = LoopbackTransport()
        let viewModel = await makeViewModel(transport: transport)

        let message = payload("привет")
        transport.emit(message: message, from: "bob")
        transport.emit(message: message, from: "bob")
        transport.emit(message: payload("второе"), from: "bob")
        _ = await waitUntil { (viewModel.unreadCounts["bob"] ?? 0) >= 2 }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(viewModel.unreadCounts["bob"] == 2)
    }

    /// Повтор может прийти и после перезапуска — когда оригинал уже давно
    /// в хранилище, а в памяти о нём ничего нет.
    @Test func messageAlreadyInTheStore_isDropped() async throws {
        let store = SpyMessageStore()
        let message = payload("из прошлого")
        try await store.saveMessage(message.toMessage(from: "bob"))

        let transport = LoopbackTransport()
        let viewModel = await makeViewModel(transport: transport, store: store)

        transport.emit(message: message, from: "bob")
        transport.emit(message: payload("новое"), from: "bob")
        _ = await waitUntil { viewModel.unreadCounts["bob"] != nil }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(viewModel.unreadCounts["bob"] == 1, "Посчитано только новое")
        #expect(viewModel.latestNotice?.preview == "новое")
    }

    /// Повторная доставка после reconnect: транспорт переподключился,
    /// очередь доотправила — а показано всё равно одно.
    @Test func redeliveryAfterReconnect_isShownOnce() async {
        let transport = LoopbackTransport()
        let viewModel = await makeViewModel(transport: transport)
        viewModel.currentConversationPeer = "bob"
        viewModel.isConversationOnScreen = true

        let message = payload("до обрыва")
        transport.emit(message: message, from: "bob")
        _ = await waitUntil { viewModel.messages.count == 1 }

        // Обрыв и переподключение: дедупликация их переживает.
        transport.emit(connectionState: .offline)
        transport.emit(connectionState: .online)
        transport.emit(message: message, from: "bob")
        transport.emit(message: payload("после обрыва"), from: "bob")
        _ = await waitUntil { viewModel.messages.count >= 2 }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(viewModel.messages.map(\.text) == ["до обрыва", "после обрыва"])
    }

    /// Набор свежих id ограничен: старое вытесняется, и дальше дубли
    /// отсекает хранилище. Свежий повтор ловится набором, вытесненный —
    /// хранилищем, и ни один не проходит дважды.
    @Test func beyondTheIDLimit_storeStillGuards() async throws {
        let store = SpyMessageStore()
        let transport = LoopbackTransport()
        let viewModel = await makeViewModel(transport: transport, store: store)

        let first = payload("первое")
        transport.emit(message: first, from: "bob")
        _ = await waitUntil { viewModel.messages.count == 1 }

        // Прокручиваем больше лимита — «первое» из набора вытесняется,
        // но оседает в хранилище.
        for index in 0..<(ChatViewModel.receivedIDsLimit + 10) {
            transport.emit(message: payload("№\(index)"), from: "bob")
        }
        _ = await waitUntil { store.saved.count >= ChatViewModel.receivedIDsLimit + 10 }
        try? await Task.sleep(for: .milliseconds(200))

        transport.emit(message: first, from: "bob")
        try? await Task.sleep(for: .milliseconds(200))

        let firstCount = viewModel.messages.filter { $0.text == "первое" }.count
        #expect(firstCount == 1, "Вытесненный из набора дубль отсекло хранилище")
    }
}
