//
//  TypedStateMachine.swift
//  echos
//
//  Состояние как тип, а не как значение. Переход существует только
//  extension'ом для конкретной пары: у `Sent` нет метода `sent()`, поэтому
//  недопустимый переход не компилируется, а не отсеивается в рантайме.
//
//  Рантайму всё равно нужен enum: `@Observable` хранит значение, по нему
//  рисуется UI и его нельзя «сменить тип» у свойства. Поэтому типизированные
//  переходы возвращают `StateTransition` с парой значений — единственный
//  источник таблицы переходов для живого состояния.
//

import Foundation

/// Маркер состояния. Пустой enum не имеет значений — только тип.
protocol StatePhase: Sendable {}

/// Машина в состоянии `State`. Данных не носит: состояние задано типом,
/// поэтому «случайно» оказаться не в том состоянии нельзя.
struct StateMachine<State: StatePhase>: Sendable {
    init() {}
}

/// Разрешённый переход. `init` fileprivate: значение нельзя составить
/// руками в обход методов ниже. `from`/`to` нужны рантайму — проверить,
/// что текущее состояние действительно совпадает с источником перехода.
struct StateTransition<State: Equatable & Sendable>: Equatable, Sendable {
    let from: State
    let target: State

    fileprivate init(from: State, to target: State) {
        self.from = from
        self.target = target
    }
}

// MARK: - Соединение

/// Фазы связи для таблицы переходов. Это не замена
/// `TransportConnectionState`: рантайм хранит enum, чтобы его можно было
/// показать и сохранить. Типы ниже задают, какие переходы вообще есть.
enum ConnectionPhase {
    enum Offline: StatePhase {}
    enum Connecting: StatePhase {}
    enum WaitingForNetwork: StatePhase {}
    enum Online: StatePhase {}
}

extension StateMachine where State == ConnectionPhase.Offline {
    func connecting() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .offline, to: .connecting)
    }

    func waitingForNetwork() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .offline, to: .waitingForNetwork)
    }
}

extension StateMachine where State == ConnectionPhase.Connecting {
    func connected() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .connecting, to: .online)
    }

    func waitingForNetwork() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .connecting, to: .waitingForNetwork)
    }

    func disconnected() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .connecting, to: .offline)
    }
}

extension StateMachine where State == ConnectionPhase.WaitingForNetwork {
    func connecting() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .waitingForNetwork, to: .connecting)
    }

    func disconnected() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .waitingForNetwork, to: .offline)
    }
}

extension StateMachine where State == ConnectionPhase.Online {
    /// Новое соединение после обрыва или смены интерфейса.
    func reconnecting() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .online, to: .connecting)
    }

    func waitingForNetwork() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .online, to: .waitingForNetwork)
    }

    func disconnected() -> StateTransition<TransportConnectionState> {
        StateTransition(from: .online, to: .offline)
    }
}

/// Таблица переходов связи. Прямых `offline -> online` и
/// `waitingForNetwork -> online` нет: композитный транспорт может сообщить
/// «онлайн» сразу, когда рядом уже есть пир, и такой путь раскладывается на
/// `connecting -> online`.
enum ConnectionTransitions {
    static let all: [StateTransition<TransportConnectionState>] = [
        StateMachine<ConnectionPhase.Offline>().connecting(),
        StateMachine<ConnectionPhase.Offline>().waitingForNetwork(),
        StateMachine<ConnectionPhase.Connecting>().connected(),
        StateMachine<ConnectionPhase.Connecting>().waitingForNetwork(),
        StateMachine<ConnectionPhase.Connecting>().disconnected(),
        StateMachine<ConnectionPhase.WaitingForNetwork>().connecting(),
        StateMachine<ConnectionPhase.WaitingForNetwork>().disconnected(),
        StateMachine<ConnectionPhase.Online>().reconnecting(),
        StateMachine<ConnectionPhase.Online>().waitingForNetwork(),
        StateMachine<ConnectionPhase.Online>().disconnected()
    ]

    /// Что применить, чтобы попасть из `from` в `to`. Пустой массив — либо
    /// состояние не изменилось, либо перехода нет. Путь через `connecting`
    /// допустим только для `.online`.
    static func route(from: TransportConnectionState,
                      to target: TransportConnectionState) -> [StateTransition<TransportConnectionState>] {
        if from == target {
            return []
        }
        if let direct = all.first(where: { $0.from == from && $0.target == target }) {
            return [direct]
        }
        guard target == .online,
              let connect = all.first(where: { $0.from == from && $0.target == .connecting }),
              let online = all.first(where: { $0.from == .connecting && $0.target == .online }) else {
            return []
        }
        return [connect, online]
    }
}

// MARK: - Отправка сообщения

/// Фазы доставки. `Sent` — терминальная: методов из неё нет.
enum DeliveryPhase {
    enum Sending: StatePhase {}
    enum Sent: StatePhase {}
    enum Failed: StatePhase {}
}

extension StateMachine where State == DeliveryPhase.Sending {
    func sent() -> StateTransition<MessageStatus> {
        StateTransition(from: .sending, to: .sent)
    }

    func failed() -> StateTransition<MessageStatus> {
        StateTransition(from: .sending, to: .failed)
    }
}

extension StateMachine where State == DeliveryPhase.Failed {
    /// Повтор — только из «не отправлено». Из `Sent` его нет.
    func retry() -> StateTransition<MessageStatus> {
        StateTransition(from: .failed, to: .sending)
    }
}

/// Таблица доставки. Пустой список исходящих у `Sent` — это и есть
/// доказательство терминальности: `StateMachine<Sent>().retry()` не
/// существует.
enum DeliveryTransitions {
    static let all: [StateTransition<MessageStatus>] = [
        StateMachine<DeliveryPhase.Sending>().sent(),
        StateMachine<DeliveryPhase.Sending>().failed(),
        StateMachine<DeliveryPhase.Failed>().retry()
    ]
}
