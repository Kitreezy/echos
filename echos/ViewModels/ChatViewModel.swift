//
//  ChatViewModel.swift
//  echos
//
//  Created by Artem Rodionov on 17.02.2026.
//

import AsyncAlgorithms
import Foundation
import Observation
import OSLog

/// Три потока транспорта сводятся к одному типу события, чтобы их можно было
/// слить оператором `merge` и читать одним циклом.
enum TransportEvent: Sendable {
    case peers([Peer])
    case message(Addressed<MessagePayload>)
    case typing(Addressed<TypingEvent>)
    case stroke(Addressed<Stroke>)
    /// Кто-то открыл вашу стену и просит её показать.
    case wallRequest(String)
}

/// О чём сказать баннером: кто, что, куда открыть.
struct IncomingNotice: Equatable, Sendable {
    let messageID: UUID
    let address: String
    let name: String
    let preview: String
    let mosaic: Mosaic?
}

// Долг: тип вырос за лимит .swiftlint.yml. Разрезать, а не поднимать лимиты.
@Observable
@MainActor
// swiftlint:disable:next type_body_length
final class ChatViewModel {

    // MARK: - State (автоматически наблюдаемое)

    var messages: [Message] = []
    var peers: [Peer] = []
    var connectionStatus: String = String(localized: "Не подключён")

    /// Собеседник открытого чата на связи, значит, переписка с ним
    /// зашифрована. Отдельным флагом, а не по тексту `connectionStatus`:
    /// текст переводится.
    private(set) var isConversationEncrypted = false
    var isDiscovering: Bool = false
    var typingPeerName: String?  // nil - никто не печатает

    /// Непрочитанное по переписке: адрес → сколько. Считается при запуске
    /// из хранилища, растёт на входящем не в открытый чат, обнуляется при
    /// открытии.
    var unreadCounts: [String: Int] = [:]

    var totalUnread: Int {
        unreadCounts.values.reduce(0, +)
    }

    /// Сколько раз хранилище получало пачку сообщений. Список разговоров
    /// читает хранилище, а запись идёт с задержкой: перечитывать его надо
    /// после записи, а не в момент прихода.
    var persistedBatches = 0

    /// Экран чата сейчас на экране. `currentConversationPeer` для этого не
    /// годится: модель назначает собеседника и без экрана — у Multipeer в
    /// момент принятого приглашения, — а прочитанным считается только то,
    /// что человек действительно видел.
    var isConversationOnScreen = false

    /// Последнее входящее не в открытый чат — то, о чём стоит сказать
    /// баннером. Меняется на каждое такое сообщение; наблюдатель сравнивает
    /// по `id`, чтобы одно и то же не показать дважды.
    var latestNotice: IncomingNotice?

    /// Адрес того, кто печатает. Отдельно от имени: гасить индикатор надо по
    /// тому же адресу, с которого он зажёгся, а имена могут совпадать.
    private var typingPeer: String?

    /// Адрес собеседника, чей чат открыт.
    ///
    /// Именно адрес, а не имя: тёзка — это другой человек, и его сообщения
    /// не должны попадать в чужую переписку.
    var currentConversationPeer: String?

    /// Имя собеседника для заголовка. Держится отдельно, потому что адрес
    /// показывать человеку незачем, а имени в адресе нет.
    var currentConversationName: String?

    /// Сколько сообщений читаем одним заходом. Длинная переписка не должна
    /// стоить запуска всего чата: Core Data отдаёт только хвост.
    static let historyPageSize = 50

    /// Закреплённое сверху чата сообщение открытой переписки.
    /// `nil` — пина нет. Читается из хранилища при открытии чата.
    private(set) var pinnedMessage: Message?

    /// Есть ли ещё сообщения старше первого в `messages`.
    private(set) var hasMoreHistory = false

    /// Курсор для следующей страницы — первое сообщение текущей.
    private var historyCursor: MessageCursor?

    /// Одна подгрузка за раз: прокрутка у края зовёт её на каждом кадре.
    private var isLoadingOlderMessages = false

    /// Номер открытия переписки. Пока страница читается, пользователь может
    /// уйти в другой чат или запросить тот же заново: ответ старого запроса
    /// не должен перезаписать новый экран.
    private var conversationRevision = 0

    /// Что пришло в открытый сейчас чат, пока его не было на экране.
    /// Запоминается до того, как чат помечен прочитанным: иначе к моменту,
    /// когда человек попросит пересказ, пересказывать будет нечего.
    var missedMessages: [Message] = []

    /// С какого числа пропущенных предлагать пересказ. Два-три сообщения
    /// быстрее прочитать, чем ждать модель.
    static let digestThreshold = 5

    /// Кто пересказывает пропущенное. Тесты подставляют заглушку.
    var digester: any Digesting = Digesters.system()

    /// Предлагать ли пересказ: пропущенного много, а модель есть или
    /// может появиться.
    var canDigest: Bool {
        missedMessages.count >= Self.digestThreshold && digester.availability != .never
    }

    // MARK: - Services

    /// Тип — протокол, а не конкретный класс: в тестах сюда подставляется фейк.
    var multipeerService: (any PeerTransport)?
    var messageStore: (any MessageStoring)?

    /// Своя стена. Живёт здесь, а не на экране: росчерки приходят и тогда,
    /// когда стена закрыта. Создание ленивое: дефолтный `StrokeStore` тянет
    /// за собой Core Data, а до первого кадра стена не нужна. `@Observable`
    /// не позволяет `lazy`, поэтому хранилище прячется за computed-доступом.
    private var strokeStoreValue: (any StrokeStoring)?
    var strokeStore: any StrokeStoring {
        get {
            if let strokeStoreValue {
                return strokeStoreValue
            }
            let store = StrokeStore()
            strokeStoreValue = store
            return store
        }
        set {
            strokeStoreValue = newValue
        }
    }

    /// Кого мы уже знаем. Тоже лениво: список читается при старте поиска,
    /// а не при создании ViewModel на холодном пути.
    private var knownPeerStoreValue: (any KnownPeerStoring)?
    var knownPeerStore: any KnownPeerStoring {
        get {
            if let knownPeerStoreValue {
                return knownPeerStoreValue
            }
            let store = KnownPeerStore()
            knownPeerStoreValue = store
            return store
        }
        set {
            knownPeerStoreValue = newValue
        }
    }

    /// Системный поиск. Подключается только в приложении: тесты передают
    /// свои хранилища и в Spotlight симулятора не пишут.
    private var searchIndex: SpotlightIndex?

    /// Сопоставление того, кого видим, с теми, с кем разговаривали.
    /// Пересобирается при каждом изменении списка знакомых.
    private(set) var recognizer = PeerRecognizer(known: [])

    // MARK: - Typing State

    /// Пауза, после которой считаем, что пользователь действительно печатает.
    var typingStartDelay: Duration = .milliseconds(300)

    /// Пауза, после которой считаем, что печатать перестали.
    var typingIdleTimeout: Duration = .seconds(3)

    private var isCurrentlyTyping = false

    /// Поток нажатий. `startTyping()` только кладёт сюда событие — всё
    /// остальное делают операторы в `typingTask` (см. `initialize`).
    private let keystrokes: AsyncStream<Void>
    private let keystrokeContinuation: AsyncStream<Void>.Continuation

    // MARK: - Pipeline

    /// Как часто сбрасывать накопленные сообщения в хранилище.
    /// Меняется до `initialize()` — конвейер собирается один раз.
    var persistenceFlushInterval: Duration = .seconds(1)

    /// Очередь на запись. `AsyncChannel` (в отличие от `AsyncStream`) даёт
    /// backpressure: отправитель ждёт, пока получатель заберёт элемент, —
    /// поэтому очередь не может распухнуть неограниченно.
    private let messagesToPersist = AsyncChannel<Message>()

    /// Буфер перед каналом. Нужен, чтобы зафиксировать порядок синхронно —
    /// см. `persist(_:)`.
    private var pendingPersistence: [Message] = []

    private var persistencePump: Task<Void, Never>?

    /// Пересборка поискового индекса при запуске. Хранится, чтобы отменить
    /// вместе с остальным конвейером, а не дожидаться её вечно.
    private var searchReindexTask: Task<Void, Never>?

    /// Состояние связи транспорта. Для Multipeer остаётся `.offline` —
    /// у него нет единого соединения, и статус там формируют сами пиры.
    private(set) var transportState: TransportConnectionState = .offline

    /// Перевод входящих в открытом чате. Живёт вместе с моделью: при смене
    /// собеседника его настройки и незавершённая работа сбрасываются.
    let translation = IncomingTranslation()

    private var transportTask: Task<Void, Never>?
    private var connectionStateTask: Task<Void, Never>?
    private var typingTask: Task<Void, Never>?
    private var persistenceTask: Task<Void, Never>?
    private var remoteChangesTask: Task<Void, Never>?

    /// Как часто ViewModel применяла обновление списка пиров. Диагностика для
    /// тестов: показывает, что `removeDuplicates` действительно схлопывает
    /// повторы, а не просто «работает».
    private(set) var appliedPeerUpdates = 0

    // MARK: - Init

    init() {
        (keystrokes, keystrokeContinuation) = AsyncStream.makeStream(of: Void.self)
        Logger.lifecycle.debug("ChatViewModel init")
    }

    isolated deinit {
        // Подписки отменяются вместе с моделью: иначе циклы `for await`
        // жили бы вечно — потоки транспорта принадлежат сервису, который
        // переживает модель, и сами не завершаются. `isolated`, потому что
        // обычный `deinit` до свойств `@Observable`-класса не дотягивается.
        transportTask?.cancel()
        typingTask?.cancel()
        connectionStateTask?.cancel()
        persistenceTask?.cancel()
        remoteChangesTask?.cancel()
        persistencePump?.cancel()
        searchReindexTask?.cancel()
        Logger.lifecycle.debug("ChatViewModel deinit")
    }

    // MARK: - Setup

    /// Чем жить, когда initialize() не получил транспорт явно. Корень
    /// композиции подменяет замыкание под окружение (UI-тесты — демо), а
    /// по умолчанию — фабрика по настройкам приложения.
    var makeTransport: @MainActor () -> any PeerTransport = { PeerTransportFactory.make() }

    /// Точка внедрения зависимостей.
    /// Прод вызывает без аргументов и получает реальные Multipeer + Core Data,
    /// тест передаёт свои реализации.
    func initialize(transport: (any PeerTransport)? = nil,
                    store: (any MessageStoring)? = nil,
                    strokes: (any StrokeStoring)? = nil) {
        if let strokes {
            strokeStore = strokes
        }
        // `initialize()` вызывается повторно (возврат из фона, смена экрана),
        // поэтому старые подписки снимаются явно. Раньше каждый вызов добавлял
        // ещё три несфотменяемые Task.
        transportTask?.cancel()
        typingTask?.cancel()
        connectionStateTask?.cancel()

        multipeerService = transport ?? makeTransport()
        if let store {
            messageStore = store
        } else {
            connectSearch()
        }

        Task { [weak self] in
            #if DEBUG
            await self?.seedLongConversationIfRequested()
            #endif
            await self?.loadUnreadCounts()
        }

        transportTask = makeTransportTask()
        typingTask = makeTypingTask()
        connectionStateTask = makeConnectionStateTask()

        // Конвейер записи переживает переподключения: он не привязан к
        // конкретному транспорту и не должен терять накопленную пачку.
        if persistenceTask == nil {
            persistenceTask = makePersistenceTask()
        }

        // Знакомые могут прийти из iCloud с другого устройства. Контекст
        // их уже видит, а `recognizer` собран из снимка — перечитываем.
        if remoteChangesTask == nil {
            remoteChangesTask = Task { [weak self] in
                let changes = NotificationCenter.default.notifications(
                    named: PersistenceController.remoteChangesNotification
                )
                for await _ in changes {
                    await self?.loadKnownPeers()
                }
            }
        }
    }

    #if DEBUG
    /// Засеять длинную переписку одной пачкой, если приложение запущено
    /// сценарием Profiling. Через транспорт 5000 сообщений идти не должны:
    /// каждое вызвало бы обновление UI, и Instruments мерил бы построение
    /// демо-данных, а не прокрутку.
    private func seedLongConversationIfRequested() async {
        guard UITestMode.isActive,
              let count = DemoTransport.requestedMessageCount,
              let store = messageStore as? any MessageSeeding else {
            return
        }

        do {
            try await store.seedMessages(DemoTransport.longConversationMessages(count: count))
        }
        catch {
            Logger.persistence.error("Не удалось засеять длинную переписку: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    // MARK: - Подписки

    /// Бесконечные циклы живут в замыканиях, а не в методах: задача
    /// `Task { [weak self] in await self?.method() }` держит self сильно всё
    /// время работы метода, и у бесконечного `for await` это — вечность:
    /// модель не умирает, `deinit` не наступает, подписки не снимаются.
    /// Здесь self захватывается на одну итерацию, а между событиями
    /// модель свободна — и отмена в `deinit` действительно наступает.
    private func makeTransportTask() -> Task<Void, Never> {
        Task { [weak self] in
            guard let service = self?.multipeerService else {
                return
            }

            let peers = service.peerStream
                // Список пересобирается на каждый чих, включая симуляцию RSSI
                // раз в три секунды. Содержательные повторы отсекаем —
                // перерисовывать экран из-за случайного числа незачем.
                .removeDuplicates { $0.hasSameState(as: $1) }
                .map(TransportEvent.peers)
            let messages = service.messageStream.map(TransportEvent.message)
            let typing = service.typingStream.map(TransportEvent.typing)
            let strokes = service.strokeStream.map(TransportEvent.stroke)
            let wallRequests = service.wallRequestStream.map(TransportEvent.wallRequest)

            for await event in merge(merge(peers, messages),
                                     merge(typing, strokes),
                                     wallRequests) {
                await self?.handle(event)
            }
        }
    }

    private func makeTypingTask() -> Task<Void, Never> {
        Task { [weak self] in
            guard let keystrokes = self?.keystrokes,
                  let startDelay = self?.typingStartDelay,
                  let idleTimeout = self?.typingIdleTimeout else {
                return
            }

            // Два потребителя одного потока нажатий с разными интервалами.
            // `share()` обязателен — без него второй `for await` начал бы
            // отбирать нажатия у первого.
            let shared = keystrokes.share()

            await withTaskGroup(of: Void.self) { group in
                // Короткая пауза после нажатия — пользователь печатает.
                group.addTask { [weak self] in
                    for await _ in shared.debounce(for: startDelay) {
                        await self?.sendTypingStart()
                    }
                }

                // Длинная пауза — печатать перестали.
                group.addTask { [weak self] in
                    for await _ in shared.debounce(for: idleTimeout) {
                        await self?.sendTypingStop()
                    }
                }
            }
        }
    }

    private func makeConnectionStateTask() -> Task<Void, Never> {
        Task { [weak self] in
            guard let updates = self?.multipeerService?.connectionStateUpdates else {
                return
            }

            for await state in updates {
                self?.applyConnection(state)
            }
        }
    }

    /// Единственный путь сменить состояние связи: таблица типизированных
    /// переходов. Событие, для которого перехода нет, отбрасывается —
    /// UI не увидит состояние, которого не должно быть.
    private func applyConnection(_ next: TransportConnectionState) {
        guard next != transportState else {
            return
        }
        let route = ConnectionTransitions.route(from: transportState, to: next)
        guard !route.isEmpty else {
            let current = String(describing: transportState)
            let target = String(describing: next)
            Logger.chat.error("Rejected connection transition \(current, privacy: .public) -> \(target, privacy: .public)")
            return
        }
        for transition in route {
            guard transition.from == transportState else {
                let current = String(describing: transportState)
                let target = String(describing: transition.target)
                Logger.chat.fault("Connection transition out of order: \(current, privacy: .public) -> \(target, privacy: .public)")
                return
            }
            transportState = transition.target
        }
        updateConnectionStatus()
    }

    /// Пишет накопленное пачками: `chunked(by:)` собирает всё пришедшее за
    /// интервал в массив, записи идут последовательно одной задачей.
    private func makePersistenceTask() -> Task<Void, Never> {
        Task { [weak self] in
            guard let queue = self?.messagesToPersist,
                  let interval = self?.persistenceFlushInterval else {
                return
            }

            let batches = queue.chunked(
                by: AsyncTimerSequence.repeating(every: interval)
            )

            for await batch in batches {
                guard let store = self?.messageStore else {
                    continue
                }

                for message in batch {
                    do {
                        try await store.saveMessage(message)
                    }
                    catch {
                        Logger.chat.error("Failed to save message: \(error)")
                    }
                }
                self?.persistedBatches += 1
            }
        }
    }

    // MARK: - Persistence

    func switchToConversation(with address: String, named name: String? = nil) async {
        guard let messageStore = messageStore else {
            return
        }
        // Старая подгрузка, начатая до перехода, должна отвалиться по
        // ревизии, а не дописать чужой хвост.
        conversationRevision += 1
        let revision = conversationRevision
        do {
            let page = try await messageStore.loadMessages(with: address,
                                                           before: nil,
                                                           limit: Self.historyPageSize)
            // Переход могли отменить, пока история читалась: тогда открытым
            // должен остаться чат последнего запроса, а не этот.
            guard !Task.isCancelled, revision == conversationRevision else {
                return
            }
            messages = page.messages
            currentConversationPeer = address
            pinnedMessage = try await messageStore.loadPinnedMessage(with: address)
            hasMoreHistory = page.hasMore
            historyCursor = page.messages.first.map(MessageCursor.init)
            missedMessages = page.messages.filter(\.isUnread)
            translation.configure(address: address, messages: page.messages)
            await prepareDigest()

            // Открыли — значит, прочитали. И в памяти, и в хранилище.
            if unreadCounts[address] != nil {
                unreadCounts[address] = nil
                try await messageStore.markAsRead(with: address)
            }
            // Имя ищем по порядку: что передали, кто сейчас на связи, что
            // осталось в истории. Собеседника может не быть рядом, а чат
            // всё равно открывается.
            currentConversationName = name
                ?? peers.first { $0.address == address }?.displayName
                ?? page.messages.last { !$0.isFromMe }?.senderName
            // Строка под заголовком относится к новому собеседнику сразу,
            // а не со следующим сетевым событием — иначе при открытии чата
            // видно статус предыдущего.
            updateConnectionStatus()
            Logger.chat.info("Showing conversation with \(address, privacy: .private(mask: .hash)): \(page.messages.count) messages, more: \(page.hasMore)")
        }
        catch {
            Logger.chat.error("Failed to switch: \(error)")
        }
    }

    /// Дочитать историю вверх. Курсор — первое сообщение уже показанной
    /// страницы, поэтому вторая половина ключа (`id`) не даёт потерять
    /// соседа с той же секундой.
    func loadOlderMessages() async {
        guard let messageStore,
              let address = currentConversationPeer,
              hasMoreHistory,
              !isLoadingOlderMessages else {
            return
        }
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        let revision = conversationRevision
        let cursor = historyCursor
        do {
            let page = try await messageStore.loadMessages(with: address,
                                                           before: cursor,
                                                           limit: Self.historyPageSize)
            // Пока читали, могли открыть другой чат, удалить переписку или
            // запустить этот же запрос второй раз.
            guard !Task.isCancelled,
                  revision == conversationRevision,
                  currentConversationPeer == address else {
                return
            }
            // Входящее могло прийти, пока страница читалась. Его id уже в
            // `messages`; фильтр не даёт задвоить.
            let known = Set(messages.map(\.id))
            let older = page.messages.filter { !known.contains($0.id) }
            messages.insert(contentsOf: older, at: 0)
            historyCursor = messages.first.map(MessageCursor.init)
            hasMoreHistory = page.hasMore
            Logger.chat.info("Loaded \(older.count) older messages with \(address, privacy: .private(mask: .hash)), more: \(page.hasMore)")
        }
        catch {
            Logger.chat.error("Failed to load older messages: \(error)")
        }
    }

    /// Сбросить окно истории: после очистки или ухода из чата подгружать
    /// больше нечего, а старая подгрузка должна отвалиться.
    private func resetHistoryPaging() {
        conversationRevision += 1
        hasMoreHistory = false
        historyCursor = nil
    }

    // MARK: - Pin

    /// Закрепить сообщение сверху чата или снять пин. Лента и плашка
    /// рисуются из памяти, поэтому состояние в `messages`/`pinnedMessage`
    /// правим сразу после записи — иначе экран догоняет хранилище только
    /// со следующей перезагрузкой чата.
    func togglePin(_ message: Message) async {
        let pinning = message.pinnedAt == nil
        guard let messageStore else {
            return
        }
        do {
            try await messageStore.setPinned(message.id, pinned: pinning)
        }
        catch {
            Logger.chat.error("Failed to toggle pin: \(error)")
            return
        }
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index].pinnedAt = pinning ? Date() : nil
        }
        if pinning {
            // Закрепка нового снимает предыдущий — в хранилище; здесь
            // плашка переключается на свежий пин без перечитывания.
            pinnedMessage = messages.first { $0.id == message.id }
        } else if pinnedMessage?.id == message.id {
            pinnedMessage = nil
        }
    }

    /// Прогреть модель, если пересказ скорее всего попросят. Ради
    /// переписки, которую она не прочтёт, — незачем; если языки для
    /// перевода ещё не скачаны — тоже: сначала будет вопрос о скачивании.
    private func prepareDigest() async {
        guard canDigest else {
            return
        }
        switch await digester.plan(for: missedMessages) {
        case .direct, .translate:
            digester.prepare()
        case .download, .impossible:
            break
        }
    }

    func getAllConversations() async -> [ConversationSummary] {
        guard let messageStore = messageStore else {
            return []
        }
        do {
            let allMessages = try await messageStore.loadMessages()
            var conversations: [String: [Message]] = [:]

            // Группируем по адресу, а не по имени: у двух тёзок переписки
            // разные, и сливать их в одну нельзя.
            for message in allMessages {
                if let address = message.peerAddress {
                    conversations[address, default: []].append(message)
                }
            }
            let summaries = conversations.map { address, messages in
                let lastMessage = messages.max(by: { $0.timestamp < $1.timestamp })
                let unreadCount = messages.filter(\.isUnread).count

                // Имя берём то, под которым собеседник известен сейчас, а
                // если его нет рядом — то, под которым он писал в последний раз.
                let name = peers.first { $0.address == address }?.displayName
                    ?? messages.last { !$0.isFromMe }?.senderName
                    ?? address

                return ConversationSummary(peerAddress: address,
                                           peerName: name,
                                           lastMessage: lastMessage?.text ?? "",
                                           lastMessageIsMosaic: lastMessage?.mosaic != nil,
                                           lastMessageTime: lastMessage?.timestamp ?? Date(),
                                           messageCount: messages.count,
                                           unreadCount: unreadCount,
                                           isActive: peers.contains { $0.address == address && $0.status == .connected })
            }
            return summaries.sorted { $0.lastMessageTime > $1.lastMessageTime }
        }
        catch {
            Logger.chat.error("Failed to get conversations: \(error)")
            return []
        }
    }

    func clearCurrentConversation() async throws {
        guard let messageStore = messageStore,
              let address = currentConversationPeer else {
            return
        }
        try await messageStore.deleteConverstaion(with: address)
        resetHistoryPaging()
        messages = []
        missedMessages = []
        currentConversationPeer = nil
        currentConversationName = nil
        translation.configure(address: nil, messages: [])
        Logger.chat.notice("Cleared conversation with \(address, privacy: .private(mask: .hash))")
    }

    func clearAllMessages() async throws {
        guard let messageStore = messageStore else {
            return
        }

        try await messageStore.clearAll()
        resetHistoryPaging()
        messages = []
        missedMessages = []
        translation.configure(address: currentConversationPeer, messages: [])
        Logger.chat.notice("Cleared all messages")
    }

    // MARK: - Connection Management

    func disconnectFromCurrentPeer() {
        guard let multipeerService = multipeerService,
              let address = currentConversationPeer else {
            return
        }

        multipeerService.disconnect(from: address)
        resetHistoryPaging()
        messages = []
        missedMessages = []
        currentConversationPeer = nil
        currentConversationName = nil
        translation.configure(address: nil, messages: [])
        Logger.chat.notice("Disconnected from \(address, privacy: .private(mask: .hash))")
    }

    func showAllMessages() async {
        guard let messageStore = messageStore else {
            return
        }
        do {
            let all = try await messageStore.loadMessages()
            resetHistoryPaging()
            messages = all
            currentConversationPeer = nil
            translation.configure(address: nil, messages: all)
            Logger.chat.info("Showing all messages: \(all.count)")
        }
        catch {
            Logger.chat.error("Failed to load all: \(error)")
        }
    }

    // MARK: - Recognition

    /// Узнаём ли мы этого собеседника.
    func recognition(for peer: Peer) -> PeerRecognition {
        recognizer.recognize(peer)
    }

    func loadKnownPeers() async {
        do {
            recognizer = PeerRecognizer(known: try await knownPeerStore.loadKnownPeers())
        }
        catch {
            Logger.chat.error("Failed to load known peers: \(error)")
        }
    }

    /// Запомнить собеседника.
    ///
    /// Вызывается, когда вы ему написали, а не когда увидели рядом: иначе
    /// знакомыми стали бы все, кто когда-либо попал в список, и отличать
    /// тёзку было бы не от кого.
    private func remember(address: String, name: String?) async {
        do {
            try await knownPeerStore.remember(address: address, name: name ?? address)
            await loadKnownPeers()
        }
        catch {
            Logger.chat.error("Failed to remember \(address, privacy: .private(mask: .hash)): \(error)")
        }
    }

    // MARK: - Listening

    /// Одно событие из слипшихся потоков транспорта.
    ///
    /// Было: три независимые `Task`, каждая со своим `for await`. Стало: потоки
    /// приводятся к общему типу события и сливаются `merge` в одном цикле —
    /// одна точка отмены, один `switch` и гарантированный порядок обработки.
    private func handle(_ event: TransportEvent) async {
        switch event {
        case .peers(let discoveredPeers):
            await handlePeers(discoveredPeers)

        case .message(let incoming):
            await handleIncomingMessage(incoming)

        case .typing(let incoming):
            handleTypingEvent(incoming)

        case .stroke(let incoming):
            await handleIncomingStroke(incoming)

        case .wallRequest(let asker):
            await answerWallRequest(from: asker)
        }
    }

    /// Росчерки принимает приложение, а не экран стены.
    ///
    /// Иначе рисунок, сделанный пока вы смотрите в другое место, пропадал бы
    /// бесследно — а стена нужна ровно для обратного: чтобы след оставался,
    /// когда вас нет.
    private func handleIncomingStroke(_ incoming: Addressed<Stroke>) async {
        // Автора берём у транспорта, а не из росчерка: внутри он от
        // отправителя, и подписаться там можно кем угодно.
        let stroke = incoming.value.by(incoming.sender)

        do {
            try await strokeStore.saveStroke(stroke, wallOwner: nil)
            Logger.chat.info("Stroke from \(stroke.author, privacy: .private(mask: .hash)) saved to own wall")
        }
        catch {
            Logger.chat.error("Failed to save stroke: \(error)")
        }
    }

    /// Ответить на просьбу показать свою стену.
    ///
    /// Отвечает приложение, а не экран: спросить могут когда угодно, а стена
    /// у вас может быть и не открыта. Владелец — единственный, у кого она
    /// целиком, и молчание здесь означало бы, что собеседник её не увидит.
    private func answerWallRequest(from asker: String) async {
        guard let transport = multipeerService else {
            return
        }

        do {
            let mine = try await strokeStore.loadStrokes(wallOwner: nil)
            try await transport.sendWall(mine, to: asker)
        }
        catch {
            Logger.chat.error("Failed to answer wall request from \(asker, privacy: .private(mask: .hash)): \(error, privacy: .public)")
        }
    }

    private func handleIncomingMessage(_ incoming: Addressed<MessagePayload>) async {
        // Реакция — не сообщение: она меняет то, на что поставлена, и в
        // ленту не попадает.
        if let reaction = incoming.value.reaction {
            apply(reaction, from: incoming.sender)
            return
        }

        var message = incoming.value.toMessage(from: incoming.sender)

        // Доставка «хотя бы раз»: отправитель после таймаута шлёт повторно,
        // и одно сообщение может прийти дважды. Второй раз — ни пузыря, ни
        // счётчика непрочитанных.
        guard await isFirstDelivery(of: message.id) else {
            Logger.chat.info("Duplicate \(message.id, privacy: .public) from \(incoming.sender, privacy: .private(mask: .hash)), dropped")
            return
        }

        // Прочитано — только если пришло в открытый чат. Остальное ждёт
        // человека: в списке точкой, сверху баннером.
        let isInOpenChat = isConversationOnScreen && incoming.sender == currentConversationPeer
        message.isRead = isInOpenChat

        // Сравниваем адреса. По имени было нельзя: тёзка попадал бы в чужую
        // переписку, а при адресации по ключу — и вовсе кто угодно, назвавшись
        // как надо.
        if currentConversationPeer == nil || incoming.sender == currentConversationPeer {
            messages.append(message)
            translation.configure(address: currentConversationPeer, messages: messages)
            Logger.chat.info("Received from \(incoming.sender, privacy: .private(mask: .hash))")
        } else {
            Logger.chat.info("Silently saved message from \(incoming.sender, privacy: .private(mask: .hash)) (different conversation)")
        }

        if !isInOpenChat {
            unreadCounts[incoming.sender, default: 0] += 1
            latestNotice = IncomingNotice(
                messageID: message.id,
                address: incoming.sender,
                name: peers.first { $0.address == incoming.sender }?.displayName ?? message.senderName ?? incoming.sender,
                preview: message.mosaic == nil ? message.text : String(localized: "мозаика"),
                mosaic: message.mosaic
            )
        }

        persist(message)
    }

    /// Недавно полученные id — защита от дублей до того, как запись легла
    /// в хранилище (очередь записи асинхронна). Дальше дедупликацию несёт
    /// само хранилище, поэтому набор ограничен: вечно расти ему незачем.
    private var receivedMessageIDs: Set<UUID> = []
    private var receivedMessageOrder: [UUID] = []

    /// Сколько свежих id помним в дополнение к хранилищу.
    static let receivedIDsLimit = 512

    private func isFirstDelivery(of id: UUID) async -> Bool {
        guard receivedMessageIDs.insert(id).inserted else {
            return false
        }
        receivedMessageOrder.append(id)
        if receivedMessageOrder.count > Self.receivedIDsLimit {
            // Вытесненные дальше проверяет хранилище: к этому моменту их
            // запись давно легла. Проигрываем только если запись тогда
            // не удалась — редкий случай, и цена ему один дубль, а не
            // вечно растущий набор.
            let evicted = Array(receivedMessageOrder.prefix(receivedMessageOrder.count - Self.receivedIDsLimit))
            receivedMessageOrder.removeFirst(evicted.count)
            evicted.forEach { receivedMessageIDs.remove($0) }
        }
        let stored = (try? await messageStore?.containsMessage(id: id)) ?? false
        return !stored
    }

    // MARK: - Реакции

    /// Шесть на выбор. Немного — чтобы выбирать нажатием, а не искать.
    static let reactionChoices = ["❤️", "👍", "😂", "🔥", "😮", "😢"]

    /// Поставить или снять свою реакцию. Та же — снять.
    func react(to id: UUID, with emoji: String) async {
        guard let idx = messages.firstIndex(where: { $0.id == id }),
              let multipeerService,
              let address = messages[idx].peerAddress ?? currentConversationPeer else {
            return
        }

        let next = messages[idx].myReaction == emoji ? nil : emoji
        messages[idx].myReaction = next
        persist(messages[idx])

        let payload = MessagePayload(reaction: ReactionPayload(targetID: id.uuidString, emoji: next ?? ""),
                                     senderName: multipeerService.myDisplayName)
        do {
            try await multipeerService.sendMessage(payload, to: address)
        } catch {
            Logger.chat.error("Failed to send reaction: \(error, privacy: .public)")
        }
    }

    private func apply(_ reaction: ReactionPayload, from sender: String) {
        guard let target = UUID(uuidString: reaction.targetID) else {
            return
        }
        let emoji: String? = reaction.emoji.isEmpty ? nil : String(reaction.emoji.prefix(1))

        if let idx = messages.firstIndex(where: { $0.id == target }) {
            // Реакция от того, с кем эта переписка, — иначе чужая.
            guard messages[idx].peerAddress == sender || messages[idx].peerAddress == nil else {
                return
            }
            messages[idx].peerReaction = emoji
            persist(messages[idx])
            return
        }

        // Сообщение не на экране — в другой переписке или чат закрыт.
        // Хранилище найдёт его по идентификатору.
        Task { [weak self] in
            guard let self, let store = self.messageStore else { return }
            if var stored = try? await store.loadMessages(with: sender).first(where: { $0.id == target }) {
                stored.peerReaction = emoji
                self.persist(stored)
            }
        }
    }

    /// Непрочитанное из хранилища — при запуске, чтобы точки в списке были
    /// на месте с первого экрана.
    func loadUnreadCounts() async {
        guard let messageStore else {
            return
        }
        do {
            let all = try await messageStore.loadMessages()
            var counts: [String: Int] = [:]
            for message in all where message.isUnread {
                if let address = message.peerAddress {
                    counts[address, default: 0] += 1
                }
            }
            unreadCounts = counts
        }
        catch {
            Logger.chat.error("Failed to count unread: \(error)")
        }
    }

    private func handlePeers(_ discoveredPeers: [Peer]) async {
        peers = discoveredPeers
        appliedPeerUpdates += 1

        // Сам открыть чат имеет смысл, только когда не открыт никакой: у
        // Multipeer это тот момент, когда собеседник принял приглашение.
        //
        // Раньше условие было другим — «первый подключённый не тот, чей чат
        // открыт», — и через релей оно ломалось: там на связи сразу все, и
        // первым оказывается кто угодно. Открытый чат перебрасывало на чужой,
        // причём тем охотнее, чем больше народу в комнате.
        if currentConversationPeer == nil,
           let connected = discoveredPeers.first(where: { $0.status == .connected }) {
            await switchToConversation(with: connected.address,
                                       named: connected.displayName)
        }

        // Строго после switchToConversation: статус смотрит на то, чей чат
        // открыт, а до переключения это значение ещё старое.
        updateConnectionStatus()
    }

    func handleTypingEvent(_ incoming: Addressed<TypingEvent>) {
        // Печатает тот, от кого пришло событие. Имя внутри — только для показа.
        let sender = incoming.sender
        let name = peers.first { $0.address == sender }?.displayName
            ?? incoming.value.peerName

        switch incoming.value.type {
        case .start:
            typingPeer = sender
            typingPeerName = name
            Logger.chat.debug("\(sender, privacy: .private(mask: .hash)) started typing")

        case .stop:
            if typingPeer == sender {
                typingPeer = nil
                typingPeerName = nil
                Logger.chat.debug("\(sender, privacy: .private(mask: .hash)) stopped typing")
            }
        }
    }

    // MARK: - Persistence pipeline

    /// Кладёт сообщение в очередь на запись.
    ///
    /// Порядок фиксируется здесь, синхронно, а в канал сообщения перекладывает
    /// одна-единственная задача-насос. Заводить `Task` на каждое сообщение
    /// нельзя: порядок их запуска планировщиком не определён, и сообщения
    /// приезжают в хранилище вперемешку — что и ловил тест на порядок записи.
    private func persist(_ message: Message) {
        pendingPersistence.append(message)

        guard persistencePump == nil else {
            return
        }

        persistencePump = Task { [weak self] in
            while let next = self?.takeNextPending() {
                await self?.messagesToPersist.send(next)
            }
            self?.persistencePump = nil
        }
    }

    private func takeNextPending() -> Message? {
        pendingPersistence.isEmpty ? nil : pendingPersistence.removeFirst()
    }

    // MARK: - Поиск

    /// Хранилища за индексом: сохранили — нашлось поиском, удалили —
    /// пропало из поиска.
    private func connectSearch() {
        let index = SpotlightIndex.shared
        searchIndex = index
        let messages = SearchIndexedMessageStore(MessageStore(), index: index)
        messageStore = messages
        if !(knownPeerStore is SearchIndexedKnownPeerStore) {
            knownPeerStore = SearchIndexedKnownPeerStore(knownPeerStore, index: index)
        }

        let people = knownPeerStore
        searchReindexTask?.cancel()
        searchReindexTask = Task {
            await index.rebuildIfNeeded(messages: messages, people: people)
        }
    }

    var showsInSearch: Bool {
        UserSettings.showsInSearch
    }

    /// Выключили — индекс стирается целиком. Включили — собирается заново
    /// из истории: всё, что пришло, пока поиск был выключен, тоже найдётся.
    func setShowsInSearch(_ shows: Bool) async {
        UserSettings.showsInSearch = shows
        guard let searchIndex, let messageStore else {
            return
        }
        if shows {
            await searchIndex.rebuild(messages: messageStore, people: knownPeerStore)
        } else {
            await searchIndex.removeAll()
        }
    }

    // MARK: - Discovery

    /// Запуск обнаружения устройств
    func startDeviceDiscovery() async {
        guard let multipeerService = multipeerService else {
            return
        }
        isDiscovering = true
        connectionStatus = String(localized: "Ищем устройства...")

        // Список знакомых нужен до того, как придёт первое присутствие:
        // иначе первые пол-секунды все выглядят незнакомцами.
        await loadKnownPeers()

        multipeerService.startDeviceDiscovery()
    }

    func stopDeviceDiscovery() {
        guard let multipeerService = multipeerService else {
            return
        }
        isDiscovering = false
        multipeerService.stopDeviceDiscovery()
        connectionStatus = String(localized: "Поиск остановлен")

        stopTyping()
    }

    private func updateConnectionStatus() {
        switch transportState {
        case .waitingForNetwork:
            isConversationEncrypted = false
            connectionStatus = String(localized: "Нет сети")
            syncLiveActivity()
            return

        case .connecting:
            isConversationEncrypted = false
            connectionStatus = String(localized: "Переподключаемся...")
            syncLiveActivity()
            return

        case .offline, .online:
            break
        }

        // Строка под заголовком чата относится к собеседнику, а не ко всей
        // комнате. Раньше она перечисляла всех, кто на связи, — через релей,
        // где «на связи» сразу все, это превращалось в список имён, а с
        // тёзками читалось буквально как «Bob, Bob».
        if let address = currentConversationPeer {
            let isReachable = peers.contains {
                $0.address == address && $0.status == .connected
            }

            // Имя собеседника уже стоит в заголовке — повторять его незачем.
            // Зато адрес — то, что стоит показать: это единственное, чем
            // человек может сверить, с кем говорит. И раз он на связи —
            // переписка с ним зашифрована: без ключей в список не попасть.
            isConversationEncrypted = isReachable
            connectionStatus = isReachable
                ? String(localized: "зашифровано · \(Fingerprint.display(address))")
                : String(localized: "не на связи")
            syncLiveActivity()
            return
        }

        isConversationEncrypted = false
        connectionStatus = peers.isEmpty ? "" : String(localized: "Рядом: \(peers.count)")
        syncLiveActivity()
    }

    /// Live Activity держит связь и отправку там, где человек уже не смотрит
    /// на приложение: на экране блокировки и в Dynamic Island. Состояние
    /// считается здесь, а ActivityKit обновляется только при реальном
    /// изменении.
    private func syncLiveActivity() {
        let sendingCount = messages.filter { $0.isFromMe && $0.status == .sending }.count
        let failedCount = messages.filter { $0.isFromMe && $0.status == .failed }.count
        let peerAddress = currentConversationPeer ?? "echos"
        let peerName = currentConversationName ?? currentConversationPeer ?? "echos"
        let connectionText = connectionStatus.isEmpty
            ? String(localized: "Соединение устанавливается")
            : connectionStatus

        LiveActivityService.shared.sync(
            peerAddress: peerAddress,
            peerName: peerName,
            connectionText: connectionText,
            isEncrypted: isConversationEncrypted,
            sendingCount: sendingCount,
            failedCount: failedCount
        )
    }

    // MARK: - Messaging

    /// Отправка сообщения
    func sendMessage(_ text: String, replyingTo original: Message? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        await send(Message(text: trimmed,
                           senderName: nil,
                           peerAddress: currentConversationPeer,
                           isFromMe: true,
                           status: .sending,
                           replyTo: original.map(MessageReply.init(quoting:))))
    }

    /// Отправка мозаики. Текст — её текстовая форма: превью и старые сборки
    /// получают его, сетка едет рядом.
    func sendMosaic(_ mosaic: Mosaic, replyingTo original: Message? = nil) async {
        guard !mosaic.isEmpty else {
            return
        }
        await send(Message(text: mosaic.text,
                           mosaic: mosaic,
                           senderName: nil,
                           peerAddress: currentConversationPeer,
                           isFromMe: true,
                           status: .sending,
                           replyTo: original.map(MessageReply.init(quoting:))))
    }

    /// Отправка голосового. Текст — подпись длительностью: списки,
    /// поиск и старые сборки получают её, звук и волна едут рядом.
    func sendVoice(_ voice: VoiceAttachment, replyingTo original: Message? = nil) async {
        await send(Message(text: String(localized: "🎤 Голосовое · \(VoiceAttachment.format(duration: voice.duration))"),
                           voice: voice,
                           senderName: nil,
                           peerAddress: currentConversationPeer,
                           isFromMe: true,
                           status: .sending,
                           replyTo: original.map(MessageReply.init(quoting:))))
    }

    /// Отправка фото. Текст — подпись; для фото без подписи — «фото»,
    /// чтобы списки, поиск и старые сборки видели хоть что-то.
    func sendImage(_ image: MessageImage,
                   caption: String? = nil,
                   replyingTo original: Message? = nil) async {
        let trimmed = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "фото")
        await send(Message(text: text,
                           image: image,
                           senderName: nil,
                           peerAddress: currentConversationPeer,
                           isFromMe: true,
                           status: .sending,
                           replyTo: original.map(MessageReply.init(quoting:))))
    }

    /// Отправить то, чем поделились из другого приложения, в выбранную
    /// переписку. Возвращает `false`, если переключиться не удалось:
    /// координатор в этом случае не открывает чат как будто всё ушло.
    @discardableResult
    func sendSharedItem(_ item: ShareInbox.Item,
                        to address: String,
                        named name: String?) async -> Bool {
        guard !item.isEmpty else {
            return false
        }
        await switchToConversation(with: address, named: name)
        guard currentConversationPeer == address else {
            return false
        }

        if let image = item.image {
            await sendImage(image, caption: item.text)
        } else if let text = item.text {
            await sendMessage(text)
        } else {
            return false
        }
        return true
    }

    // MARK: - Ответы

    /// Цитата над ответом: чей оригинал и что в нём.
    struct Quote: Equatable {
        let author: String
        let preview: String
        /// Где оригинал в ленте. `nil` — его нет: историю очистили или
        /// он был до неё.
        let index: Int?
    }

    /// Что показать над ответом. Текст — из своего экземпляра оригинала,
    /// а присланный — только если своего нет: собеседник мог бы
    /// «процитировать» то, чего я не писал.
    func quote(for message: Message) -> Quote? {
        guard let reply = message.replyTo else {
            return nil
        }
        let index = messages.firstIndex { $0.id == reply.id }
        let original = index.map { messages[$0] }
        let isFromMe = original?.isFromMe ?? reply.isFromMe
        return Quote(author: isFromMe ? String(localized: "Вы") : (currentConversationName ?? original?.senderName ?? String(localized: "Собеседник")),
                     preview: original.map { MessageReply(quoting: $0).preview } ?? reply.preview,
                     index: index)
    }

    /// На какие сообщения я уже ответил — чтобы пересказ отметил вопросы.
    var answeredMessageIDs: Set<UUID> {
        Set(messages.compactMap { $0.isFromMe ? $0.replyTo?.id : nil })
    }

    /// Общий путь для всего, что уходит собеседнику как сообщение.
    private func send(_ message: Message) async {
        // Адрес проставлен сразу: без него сообщение не принадлежит ни
        // одной переписке и в чате собеседника не покажется.
        messages.append(message)
        syncLiveActivity()
        stopTyping()
        await deliver(message)
    }

    /// Отправить снова то, что не ушло. Сообщение то же, с тем же
    /// идентификатором: собеседник, если первая попытка всё-таки дошла,
    /// второй раз его не сохранит.
    func resend(_ id: UUID) async {
        guard let message = messages.first(where: { $0.id == id }),
              message.isFromMe, message.status == .failed else {
            return
        }
        apply(StateMachine<DeliveryPhase.Failed>().retry(), for: id)
        await deliver(message)
    }

    /// Доставка: собеседнику, по адресу переписки. Статус — по итогу.
    private func deliver(_ message: Message) async {
        guard let multipeerService = multipeerService else {
            apply(StateMachine<DeliveryPhase.Sending>().failed(), for: message.id)
            return
        }

        // Сообщение адресное, и без собеседника отправлять его некому.
        // Раньше в этом случае оно уходило всем подряд.
        guard let address = message.peerAddress ?? currentConversationPeer else {
            apply(StateMachine<DeliveryPhase.Sending>().failed(), for: message.id)
            Logger.chat.fault("No conversation selected, message not sent")
            return
        }

        let playLoad = MessagePayload(from: message, senderName: multipeerService.myDisplayName)

        do {
            try await multipeerService.sendMessage(playLoad, to: address)

            apply(StateMachine<DeliveryPhase.Sending>().sent(), for: message.id)
            await remember(address: address, name: currentConversationName)
            Logger.chat.info("Message sent to \(address, privacy: .private(mask: .hash))")
        } catch {
            apply(StateMachine<DeliveryPhase.Sending>().failed(), for: message.id)
            Logger.chat.error("Failed to send message to \(address, privacy: .private(mask: .hash)): \(error, privacy: .public)")
        }
    }

    // MARK: - Typing indication

    /// Вызывается на каждое нажатие клавиши. Никакой логики — только событие
    /// в поток; решение «печатает / перестал» принимают операторы в
    /// `typingTask` (см. `initialize`).
    func startTyping() {
        keystrokeContinuation.yield()
    }

    /// Явная остановка: отправка сообщения, уход с экрана, остановка поиска.
    /// Пауза в 3 секунды тут не нужна — событие шлём сразу.
    func stopTyping() {
        Task { [weak self] in
            await self?.sendTypingStop()
        }
    }

    private func sendTypingStart() async {
        guard let multipeerService = multipeerService,
              let address = currentConversationPeer,
              !isCurrentlyTyping else {
            return
        }

        isCurrentlyTyping = true

        let event = TypingEvent(type: .start, peerName: multipeerService.myDisplayName)
        try? await multipeerService.sendTypingEvent(event, to: address)
        Logger.chat.debug("Sent typing start")
    }

    private func sendTypingStop() async {
        guard let multipeerService = multipeerService,
              let address = currentConversationPeer,
              isCurrentlyTyping else {
            return
        }

        isCurrentlyTyping = false

        let event = TypingEvent(type: .stop, peerName: multipeerService.myDisplayName)
        try? await multipeerService.sendTypingEvent(event, to: address)
        Logger.chat.debug("Sent typing stop")
    }

    // MARK: - Helpers

    /// Статус меняется только разрешённым переходом. Проверка текущего
    /// статуса защищает от гонки двух исходов одной отправки: например,
    /// успех и таймаут одного и того же сообщения.
    private func apply(_ transition: StateTransition<MessageStatus>, for id: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else {
            return
        }
        guard messages[idx].status == transition.from else {
            let current = String(describing: messages[idx].status)
            let target = String(describing: transition.target)
            Logger.chat.error("Rejected message status transition \(current, privacy: .public) -> \(target, privacy: .public)")
            return
        }

        messages[idx].status = transition.target
        syncLiveActivity()
        persist(messages[idx])
    }
}
