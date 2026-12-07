//
//  AppCoordinator.swift
//  echos
//
//  Владелец навигации. Экраны просят открыть маршрут, координатор решает,
//  как именно: к чему возвращаться, что создавать и когда.
//
//  Раньше каждый ViewController толкал следующий сам и сам помнил о входящих
//  (ссылка, поиск, баннер), которые пришли до готовности. Теперь переходы —
//  снаружи экранов, и ровно один исполнитель умеет отменять недоехавший
//  переход, когда пришёл следующий.
//
//  Экраны по-прежнему владеют своими локальными листами и алертами: это не
//  навигация, а часть самого экрана.
//

import UIKit
import SwiftUI

/// Куда можно пойти из приложения. Маршрутов нарочно мало — каждый новый
/// это ещё один внешний контракт вроде `DeepLink`.
enum AppRoute: Equatable {
    /// Открыть чат с адресом. `focus` — сообщение, на которое нажали в поиске.
    case conversation(address: String, name: String?, focus: UUID?)
    /// Экран тех, кто рядом.
    case nearby
    /// Своя стена.
    case ownWall
    /// Выбор чата для того, чем поделились из другого приложения.
    case share

    /// Ссылка echos:// — чат или ящик вложений.
    init(_ link: DeepLink) {
        switch link {
        case .chat(let address):
            self = .conversation(address: address, name: nil, focus: nil)
        case .share:
            self = .share
        }
    }

    /// Результат системного поиска: запись о собеседнике ведёт в чат, запись
    /// о сообщении — в чат с фокусом на нём.
    init(_ target: SpotlightItems.Target) {
        switch target {
        case .conversation(let address):
            self = .conversation(address: address, name: nil, focus: nil)
        case .message(let id, let address):
            self = .conversation(address: address, name: nil, focus: id)
        }
    }
}

/// Единственный, кто двигает корневой стек навигации.
@MainActor
final class AppCoordinator {

    /// Лениво: создаётся после передачи `self` в корневой экран, иначе
    /// пришлось бы протаскивать частично инициализированный координатор.
    private(set) lazy var navigationController = UINavigationController(
        rootViewController: root
    )

    /// Модель живёт здесь, а не в главном экране: она нужна и соседним
    /// экранам (чат, рядом, стена), и переходам извне, которые приходят,
    /// пока главный экран ещё не создан.
    let viewModel: ChatViewModel

    private let root: DiscoveryViewController

    /// Кэш отрисованных мозаик общий с чатом: prefetch и ячейки готовят и
    /// берут одни и те же картинки.
    let mosaicCache: MosaicChatImageCache

    /// Маршрут, пришедший раньше готовности: хранилища подключаются в
    /// `startDiscovery()`, а ссылка или нажатие в поиске может прийти раньше.
    /// Ждёт здесь, а не в экране, — экран про pending больше не знает.
    private var pendingRoute: AppRoute?

    /// Хранилища подключены, модель прогрета — маршруты можно выполнять.
    private var isReady = false

    /// Последний запрошенный переход в чат. Поиск, ссылка, баннер и список
    /// могут прийти почти одновременно; без отмены два перехода открыли бы
    /// два чата поверх друг друга.
    private var openConversationTask: Task<Void, Never>?

    /// Лист выбора собеседника уже показан. Повторный `echos://share`
    /// (URL + sceneDidBecomeActive) не должен открывать второй лист.
    private var isPresentingShare = false

    init(viewModel: ChatViewModel, mosaicCache: MosaicChatImageCache) {
        self.viewModel = viewModel
        self.mosaicCache = mosaicCache
        root = DiscoveryViewController(viewModel: viewModel)
        root.coordinator = self
    }

    deinit {
        openConversationTask?.cancel()
    }

    /// Модель готова принимать маршруты. Вызывается из `startDiscovery()`
    /// в тот момент, где раньше проверялся `isStarted`.
    func markReady() {
        isReady = true
        if let route = pendingRoute {
            pendingRoute = nil
            open(route)
        }
        checkShareInbox()
    }

    /// Единая точка входа для всех просьб открыть экран: ссылка, поиск,
    /// баннер, список разговоров. Рано — встанет в очередь.
    func route(_ route: AppRoute) {
        guard isReady else {
            pendingRoute = route
            return
        }
        open(route)
    }

    // MARK: - Маршруты

    private func open(_ route: AppRoute) {
        switch route {
        case let .conversation(address, name, focus):
            openConversation(address: address, named: name, focusing: focus)
        case .nearby:
            let nearby = NearbyView(viewModel: viewModel) { [weak self] peer in
                self?.route(.conversation(address: peer.address,
                                          name: peer.displayName,
                                          focus: nil))
            }
            navigationController.pushViewController(NearbyHostingController(rootView: nearby),
                                                    animated: true)
        case .ownWall:
            openOwnWall()
        case .share:
            checkShareInbox()
        }
    }

    /// Открыть чат с адресом, откуда бы ни пришли: назад к корню и в чат.
    /// `reload` выключают после отправки из ящика «Поделиться»: модель уже
    /// переключена и сообщение в ней есть, а перечитывание из хранилища
    /// обогнало бы конвейер записи и стёрло только что добавленное.
    private func openConversation(address: String,
                                  named name: String?,
                                  focusing messageID: UUID?,
                                  reload: Bool = true) {
        navigationController.popToRootViewController(animated: false)

        openConversationTask?.cancel()
        openConversationTask = Task { [weak self] in
            guard let self else {
                return
            }
            if reload {
                await viewModel.switchToConversation(with: address, named: name)
                guard !Task.isCancelled else {
                    return
                }
            }

            let chat = ChatViewController(viewModel: viewModel, cache: mosaicCache)
            chat.focusedMessageID = messageID
            navigationController.pushViewController(chat, animated: true)
            openConversationTask = nil
        }
    }

    // MARK: - Share inbox

    /// Расширение «Поделиться» не умеет ни Core Data, ни открыть чат:
    /// оно оставляет вложение в App Group и просит открыть echos. Здесь
    /// ящик читается и показывается выбор собеседника. Вызов идёт и из
    /// URL, и из `sceneDidBecomeActive` — кто первый, тот и покажет.
    func checkShareInbox() {
        guard isReady, !isPresentingShare else {
            return
        }
        let pending = (try? ShareInbox.pending()) ?? []
        guard !pending.isEmpty else {
            return
        }
        presentSharePicker(pending)
    }

    private func presentSharePicker(_ pending: [ShareInbox.Pending]) {
        guard !isPresentingShare, let first = pending.first else {
            return
        }
        isPresentingShare = true

        let picker = ShareTargetView(
            viewModel: viewModel,
            item: first.item,
            pendingCount: pending.count,
            onSelect: { [weak self] conversation in
                self?.sendShared(pending, to: conversation)
            },
            onCancel: { [weak self] in
                self?.discardShared(pending)
            }
        )
        let host = UIHostingController(rootView: picker)
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        navigationController.present(host, animated: true)
    }

    private func sendShared(_ pending: [ShareInbox.Pending],
                            to conversation: ConversationSummary) {
        guard isPresentingShare else {
            return
        }
        isPresentingShare = false

        let address = conversation.peerAddress
        let name = conversation.peerName
        navigationController.dismiss(animated: true) { [weak self] in
            guard let self else {
                return
            }
            Task { @MainActor in
                var sent = false
                for entry in pending {
                    let ok = await self.viewModel.sendSharedItem(entry.item,
                                                                 to: address,
                                                                 named: name)
                    if ok {
                        ShareInbox.remove(entry.url)
                        sent = true
                    }
                }
                if sent {
                    self.openConversation(address: address,
                                          named: name,
                                          focusing: nil,
                                          reload: false)
                } else {
                    self.presentShareError()
                }
            }
        }
    }

    private func discardShared(_ pending: [ShareInbox.Pending]) {
        guard isPresentingShare else {
            return
        }
        isPresentingShare = false
        for entry in pending {
            ShareInbox.remove(entry.url)
        }
        navigationController.dismiss(animated: true)
    }

    private func presentShareError() {
        let alert = UIAlertController(title: "Не удалось отправить",
                                      message: "Вложение осталось в очереди. Попробуйте ещё раз.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        navigationController.present(alert, animated: true)
    }

    private func openOwnWall() {
        guard let transport = viewModel.multipeerService else {
            return
        }

        let wall = WallView(
            viewModel: WallViewModel(owner: nil, transport: transport),
            ownAddress: transport.myAddress
        )

        // Радар прячет панель навигации, и стена без этой строки открывалась
        // бы без кнопки «назад». При возврате радар спрячет её снова сам.
        navigationController.setNavigationBarHidden(false, animated: true)
        navigationController.pushViewController(UIHostingController(rootView: wall),
                                                animated: true)
    }
}
