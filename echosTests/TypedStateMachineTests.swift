//
//  TypedStateMachineTests.swift
//  echosTests
//
//  Unit: таблицы переходов совпадают с тем, что существует на уровне
//  типов. Недопустимый переход нельзя даже написать — у `Sent` нет метода
//  `sent()`; здесь проверяется, что таблица не разошлась с типами.
//

import Foundation
import Testing
@testable import echos

struct TypedStateMachineTests {

    // MARK: - Соединение

    @Test func connectionTable_listsOnlyDeclaredTransitions() {
        #expect(ConnectionTransitions.all.map(\.from) == [
            .offline, .offline,
            .connecting, .connecting, .connecting,
            .waitingForNetwork, .waitingForNetwork,
            .online, .online, .online
        ])
        #expect(ConnectionTransitions.all.map(\.target) == [
            .connecting, .waitingForNetwork,
            .online, .waitingForNetwork, .offline,
            .connecting, .offline,
            .connecting, .waitingForNetwork, .offline
        ])
    }

    @Test func connection_sameState_isNoOp() {
        #expect(ConnectionTransitions.route(from: .online, to: .online).isEmpty)
        #expect(ConnectionTransitions.route(from: .offline, to: .offline).isEmpty)
    }

    /// Композитный транспорт может сказать «онлайн» сразу после офлайна:
    /// прямого перехода нет, путь идёт через `connecting`.
    @Test func connection_onlineFromOffline_goesThroughConnecting() {
        let route = ConnectionTransitions.route(from: .offline, to: .online)

        #expect(route.map(\.from) == [.offline, .connecting])
        #expect(route.map(\.target) == [.connecting, .online])
        #expect(route.allSatisfy { ConnectionTransitions.all.contains($0) })
    }

    @Test func connection_onlineFromNoNetwork_goesThroughConnecting() {
        let route = ConnectionTransitions.route(from: .waitingForNetwork, to: .online)

        #expect(route.map(\.from) == [.waitingForNetwork, .connecting])
        #expect(route.map(\.target) == [.connecting, .online])
    }

    @Test(arguments: [
        (TransportConnectionState.offline, TransportConnectionState.connecting),
        (.offline, .waitingForNetwork),
        (.connecting, .online),
        (.connecting, .waitingForNetwork),
        (.connecting, .offline),
        (.waitingForNetwork, .connecting),
        (.waitingForNetwork, .offline),
        (.online, .connecting),
        (.online, .waitingForNetwork),
        (.online, .offline)
    ])
    func connectionDeclaredTransition_isOneStep(from: TransportConnectionState,
                                                to target: TransportConnectionState) {
        let route = ConnectionTransitions.route(from: from, to: target)

        #expect(route.count == 1)
        #expect(route.first?.from == from)
        #expect(route.first?.target == target)
    }

    // MARK: - Отправка

    @Test func deliveryTable_listsSendingOutcomesAndRetry() {
        #expect(DeliveryTransitions.all.map(\.from) == [.sending, .sending, .failed])
        #expect(DeliveryTransitions.all.map(\.target) == [.sent, .failed, .sending])
    }

    /// У доставленного сообщения нет исходящих переходов: повторно
    /// отправлять его нечем. Компилятор не даст вызвать `retry()` у `Sent`.
    @Test func delivery_sentIsTerminal() {
        #expect(DeliveryTransitions.all.allSatisfy { $0.from != .sent })
    }
}
