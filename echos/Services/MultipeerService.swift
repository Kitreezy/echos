//
//  MultipeerService.swift
//  echos
//
//  Created by Artem Rodionov on 18.02.2026.
//

import AsyncAlgorithms
import EchosCrypto
import Foundation
import UIKit
import OSLog
@preconcurrency import MultipeerConnectivity

/// Делегатные методы MultipeerConnectivity приходят с фоновых очередей,
/// поэтому они помечены `nonisolated` и явно прыгают на главный актор.
@MainActor
final class MultipeerService: NSObject {

    // MARK: - Configuration

    /// Service type - идентификатор для поиска
    /// Формат: <app>-<feature>
    private let serviceType = "echos-chat"
    /// Уникальное имя устройства в сети (дефолт из Settings берем)
    private let myPeerID: MCPeerID

    // MARK: — Public API для получения имени

    var myDisplayName: String {
        myPeerID.displayName
    }

    /// Собственный адрес — отпечаток ключа, как и на релее.
    var myAddress: String {
        identity?.fingerprint ?? ""
    }

    // MARK: - Delegation

    weak var approvalDelegate: PeerConnectionApproving?

    // MARK: - Multipeer Components

    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    private var session: MCSession?

    // MARK: - State

    /// Обнаружение устройства (peerID -> displayName)
    private var discoveredPeers: [MCPeerID: String] = [:]

    /// Отпечаток ключа → устройство. Раньше здесь стояло имя устройства, и
    /// оно же служило адресом: писать «Борису» значило писать тому, кто так
    /// назвался. Теперь адрес выводится из ключа, и назваться чужим нельзя.
    private var discoveredPeerIDs: [String: MCPeerID] = [:]

    /// Устройство → его адрес.
    private var addresses: [MCPeerID: String] = [:]

    /// Ключ, которым устройство представилось в объявлении. Нужен, чтобы
    /// сверить его с тем, который придёт в ответе: иначе собеседник мог бы
    /// показаться в списке одним человеком, а в переписке оказаться другим.
    private var advertisedKeys: [MCPeerID: Data] = [:]

    /// Строка, которую мы выдали устройству на подпись.
    private var issuedNonces: [MCPeerID: Data] = [:]

    /// Кто подтвердил ключ подписью. До этого собеседник в списке есть, но
    /// обслуживать его нельзя: неизвестно, кто он.
    private var verifiedPeers: Set<MCPeerID> = []

    /// Шифр переписки с каждым подтверждённым. Заводится в момент
    /// рукопожатия — тогда же, когда становится известен ключ соглашения.
    private var ciphers: [MCPeerID: ConversationCipher] = [:]

    /// Свой сессионный ключ на каждое устройство. Создаётся при подключении,
    /// уходит в ответе на вызов, забывается при отключении: следующая сессия
    /// получит новый, и записанная прошлая не откроется даже нашими долгими
    /// ключами.
    private var sessionKeys: [MCPeerID: SessionKey] = [:]

    /// Свой ключ. Тот же, которым подписываемся на релее: личность у
    /// устройства одна, независимо от того, как идёт связь.
    private let identity: DeviceIdentity?

    private var connectingPeers: Set<MCPeerID> = []

    private var connectedPeers: Set<MCPeerID> = []

    private var peerUUIDs: [MCPeerID: UUID] = [:]

    private var peerRSSI: [MCPeerID: Int] = [:]

    private var peerDistances: [MCPeerID: Double] = [:]

    // MARK: - Streams

    /// Потоки мультикастовые: каждое обращение к свойству отдаёт новый
    /// независимый `AsyncStream`, и все подписчики получают одни и те же
    /// события.

    /// Для обнаружения устройств. Реплеит последний список: экран, открытый
    /// после начала поиска, сразу видит уже найденные устройства.
    private let peerBroadcast = AsyncBroadcast<[Peer]>(replaysLatest: true)
    var peerStream: AsyncStream<[Peer]> { peerBroadcast.stream }

    /// Для входящих сообщений
    private let messageBroadcast = AsyncBroadcast<Addressed<MessagePayload>>()
    var messageStream: AsyncStream<Addressed<MessagePayload>> { messageBroadcast.stream }

    /// Для typing-событий
    private let typingBroadcast = AsyncBroadcast<Addressed<TypingEvent>>()
    var typingStream: AsyncStream<Addressed<TypingEvent>> { typingBroadcast.stream }

    /// Для росчерков на стене
    private let strokeBroadcast = AsyncBroadcast<Addressed<Stroke>>()
    var strokeStream: AsyncStream<Addressed<Stroke>> { strokeBroadcast.stream }

    private let wallRequestBroadcast = AsyncBroadcast<String>()
    var wallRequestStream: AsyncStream<String> { wallRequestBroadcast.stream }

    private let wallStateBroadcast = AsyncBroadcast<Addressed<[Stroke]>>()
    var wallStateStream: AsyncStream<Addressed<[Stroke]>> { wallStateBroadcast.stream }

    // MARK: - Init

    /// - Parameter identity: чем подписываться. По умолчанию — ключ
    ///   устройства; снаружи задаётся ради тестов.
    init(identity: DeviceIdentity? = nil) {
        let displayName = UserSettings.displayName
        self.myPeerID = MCPeerID(displayName: displayName)
        self.identity = identity ?? (try? DeviceIdentity.current())

        super.init()
        observeAppLifecycle()
        Logger.lifecycle.debug("MultipeerService init")
    }

    // MARK: - Discovery

    /// Запускаем advertiser (объявляем себя) и browser (ищем других).
    /// Поиск включён человеком и не выключен. Отличается от «сейчас ищем»:
    /// в фоне MultipeerConnectivity не живёт, и мы его останавливаем сами,
    /// а при возврате поднимаем — если человек не выключал.
    private var wantsDiscovery = false

    func startDeviceDiscovery() {
        wantsDiscovery = true
        resumeDiscovery()
    }

    private func resumeDiscovery() {
        suspendDiscovery()

        session = MCSession(peer: myPeerID,
                            // Шифрует не сессия, а ConversationCipher поверх неё — см. seal.
                            securityIdentity: nil,
                            encryptionPreference: .required)

        session?.delegate = self

        // Ключ объявляется вместе с именем, поэтому адрес собеседника известен
        // ещё до подключения. Если бы он выяснялся только после рукопожатия,
        // адрес менялся бы на полпути, а к нему привязаны переписки.
        var info: [String: String]?
        if let identity {
            info = [NearbyHandshake.discoveryKey: identity.publicKey.base64EncodedString()]
        }

        advertiser = MCNearbyServiceAdvertiser(peer: myPeerID,
                                               discoveryInfo: info,
                                               serviceType: serviceType)

        advertiser?.delegate = self
        advertiser?.startAdvertisingPeer()

        browser = MCNearbyServiceBrowser(peer: myPeerID,
                                         serviceType: serviceType)

        browser?.delegate = self
        browser?.startBrowsingForPeers()

        startRSSISimulation()

        Logger.nearby.notice("Discovery started: advertising as '\(self.myPeerID.displayName)'")
    }

    func stopDeviceDiscovery() {
        wantsDiscovery = false
        suspendDiscovery()
    }

    private func suspendDiscovery() {
        stopRSSISimulation()

        advertiser?.stopAdvertisingPeer()
        advertiser?.delegate = nil
        advertiser = nil

        browser?.stopBrowsingForPeers()
        browser?.delegate = nil
        browser = nil

        session?.disconnect()
        session?.delegate = nil
        session = nil

        Logger.nearby.notice("Discovery stopped")
    }

    // MARK: - Жизненный цикл приложения

    /// В фоне Multipeer не работает — Apple рвёт сессии при уходе с экрана.
    /// Останавливаемся сами, чисто, а при возврате поднимаемся, если поиск
    /// не выключали. Раньше это делал главный экран, но для релея правило
    /// другое — там соединение в фоне ещё полминуты живёт, — поэтому
    /// каждый транспорт решает за себя.
    private func observeAppLifecycle() {
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(thermalStateDidChange),
                                               name: ProcessInfo.thermalStateDidChangeNotification,
                                               object: nil)
    }

    /// Уведомление приходит на потоке отправителя, поэтому оборачиваем —
    /// как в остальных делегатах выше.
    @objc
    nonisolated private func thermalStateDidChange() {
        Task { @MainActor [weak self] in
            self?.applyThermalState(ProcessInfo.processInfo.thermalState)
        }
    }

    @objc
    private func appDidEnterBackground() {
        guard wantsDiscovery else {
            return
        }
        suspendDiscovery()
    }

    @objc
    private func appWillEnterForeground() {
        guard wantsDiscovery else {
            return
        }
        resumeDiscovery()
    }

    // MARK: - Симуляция RSSI (сама симуляция — в extension ниже)

    /// Интервал между обновлениями. Меняется до старта — тесты ставят меньше;
    /// во время работы его двигает тепловой режим (`applyThermalState`).
    var rssiUpdateInterval: Duration = .seconds(3)

    /// Обновить интервал симуляции под тепловой режим. Внутренняя, чтобы
    /// держать `EnergyPolicy` единственным знающим правила; в проде вызывается
    /// из наблюдателя за `thermalStateDidChangeNotification`.
    func applyThermalState(_ thermal: ProcessInfo.ThermalState) {
        let interval = EnergyPolicy.rssiSimulationInterval(thermal: thermal)
        guard interval != rssiUpdateInterval else {
            return
        }
        rssiUpdateInterval = interval
        Logger.nearby.notice("RSSI simulation interval → \(interval) (thermal: \(String(describing: thermal), privacy: .public))")
    }

    /// Сколько раз крутилась симуляция. Диагностика для тестов на отмену.
    private(set) var rssiSimulationTicks = 0

    private var rssiSimulationTask: Task<Void, Never>?

    // MARK: - Manual Connection

    /// Сколько ждём ответа человека на входящее подключение. Дольше
    /// минуты алерт висит зря: приглашающая сторона уже отвалилась по
    /// своему таймауту (10 с у invitePeer), а `invitationHandler` обязан
    /// получить ответ — висеть с ним вечно нельзя. Меняется до старта —
    /// тесты ставят меньше.
    var approvalTimeout: Duration = .seconds(60)

    /// Ответ человека на инвайт с дедлайном. Молчание — это отказ:
    /// алерт мог остаться висеть за свёрнутым приложением, а соединение
    /// уже не ждёт. Internal ради теста на таймаут.
    func askApproval(from delegate: any PeerConnectionApproving, peerName: String) async -> Bool {
        do {
            return try await withTimeout(approvalTimeout) {
                await delegate.shouldAcceptConnection(from: peerName)
            }
        } catch {
            Logger.nearby.info("Advertiser: Approval timed out, declining '\(peerName, privacy: .private(mask: .hash))'")
            return false
        }
    }

    func connectToPeer(address: String) async throws {
        guard let peerID = discoveredPeerIDs[address] else {
            throw MultipeerError.peerNotFound
        }

        guard let browser = browser, let session = session else {
            throw MultipeerError.noSession
        }

        connectingPeers.insert(peerID)
        emitPeers()

        Logger.nearby.debug("Browser: Manually connecting to '\(address, privacy: .private(mask: .hash))'")
        browser.invitePeer(peerID,
                           to: session,
                           withContext: nil,
                           timeout: 10)
    }

    // MARK: - RSSI Calculation
    /// Приблизительное вычисление дистанции (пока без интеграции CoreBluetooth)
    private func calculateDistance(from rssi: Int) -> Double {
        let txPower: Double = -40
        let pathLossExponent = 2.5

        let ratio = (txPower - Double(rssi)) / (10 * pathLossExponent)
        let distance = pow(10, ratio)

        return max(1, min(distance, 100))
    }

    // MARK: - Connection Managment

    func disconnect(from address: String) {
        guard let session = session,
              let peerID = discoveredPeerIDs[address] else {
            return
        }

        Logger.nearby.info("Disconnecting from '\(peerID.displayName)'")

        // MCSession не имеет метода disconnect для одного peer
        // Нужно пересоздать session без этого peer
        // Или просто удалить из connectedPeers и обновить UI

        connectedPeers.remove(peerID)
        emitPeers()

        session.disconnect()
    }

    func disconnectAll() {
        session?.disconnect()

        connectedPeers.removeAll()
        connectingPeers.removeAll()
        emitPeers()
        Logger.nearby.notice("Disconnected from all peers")
    }

    // MARK: - Messaging

    func sendMessage(_ payload: MessagePayload, to address: String) async throws {
        guard let session = session else {
            throw MultipeerError.noSession
        }

        let peerID = try connectedPeerID(named: address)

        let packet = try MultipeerPacket(message: try seal(payload, kind: .message, for: peerID))
        let data = try JSONEncoder().encode(packet)

        try session.send(data, toPeers: [peerID], with: .reliable)

        Logger.nearby.debug("Session: Sent message to '\(address, privacy: .private(mask: .hash))'")
    }

    /// Общая проверка для адресной отправки: собеседник найден и на связи.
    ///
    /// Адрес здесь — имя устройства: другого идентификатора у Multipeer нет,
    /// `MCPeerID` за пределы устройства не выходит.
    private func connectedPeerID(named address: String) throws -> MCPeerID {
        guard let peerID = discoveredPeerIDs[address],
              connectedPeers.contains(peerID),
              verifiedPeers.contains(peerID) else {
            throw MultipeerError.peerNotFound
        }
        return peerID
    }

    // MARK: - Typing

    func sendTypingEvent(_ event: TypingEvent, to address: String) async throws {
        guard let session = session else {
            throw MultipeerError.noSession
        }

        let peerID = try connectedPeerID(named: address)

        let packet = try MultipeerPacket(typingEvent: event)
        let data = try JSONEncoder().encode(packet)

        try session.send(data, toPeers: [peerID], with: .unreliable)
        Logger.nearby.debug("Session: Sent typing event to '\(address, privacy: .private(mask: .hash))': \(String(describing: event.type), privacy: .public)")
    }

    /// Росчерк уходит одному — владельцу стены — и `.reliable`: индикатор
    /// набора можно потерять, а пропавший штрих оставит на стене дыру,
    /// которую нечем восполнить.
    func sendStroke(_ stroke: Stroke, to address: String) async throws {
        guard let session = session else {
            throw MultipeerError.noSession
        }

        let peerID = try connectedPeerID(named: address)

        let packet = try MultipeerPacket(stroke: try seal(stroke, kind: .stroke, for: peerID))
        let data = try JSONEncoder().encode(packet)

        try session.send(data, toPeers: [peerID], with: .reliable)
        Logger.nearby.debug("Session: Sent stroke to '\(address, privacy: .private(mask: .hash))' with \(stroke.points.count) points")
    }

    // MARK: - Рукопожатие

    /// Выдать собеседнику строку на подпись.
    ///
    /// Шлют оба конца независимо: каждый хочет убедиться в другом, и ждать,
    /// кто начнёт первым, незачем.
    private func sendChallenge(to peerID: MCPeerID) {
        guard let session else {
            return
        }

        let nonce = NearbyHandshake.newNonce()
        issuedNonces[peerID] = nonce

        do {
            let packet = MultipeerPacket(challenge: nonce)
            try session.send(try JSONEncoder().encode(packet),
                             toPeers: [peerID], with: .reliable)
        }
        catch {
            Logger.nearby.error("Session: Failed to challenge '\(peerID.displayName)': \(error, privacy: .public)")
        }
    }

    /// Сессионный ключ для устройства — тот, что уже есть, или новый.
    ///
    /// Лениво, а не строго в `.connected`: вызов от собеседника может
    /// прийти вплотную к подключению, и ключ должен быть готов к ответу.
    private func sessionKey(for peerID: MCPeerID) throws -> SessionKey {
        if let existing = sessionKeys[peerID] {
            return existing
        }
        guard let identity else {
            throw MultipeerError.noCipher
        }
        let fresh = try SessionKey(signedBy: identity)
        sessionKeys[peerID] = fresh
        return fresh
    }

    private func answerChallenge(_ nonce: Data, from peerID: MCPeerID) {
        guard let session, let identity else {
            return
        }

        do {
            let hello = try NearbyHandshake.answer(to: nonce,
                                                   as: identity,
                                                   session: try sessionKey(for: peerID))
            let packet = try MultipeerPacket(hello: hello)
            try session.send(try JSONEncoder().encode(packet),
                             toPeers: [peerID], with: .reliable)
        }
        catch {
            Logger.nearby.error("Session: Failed to answer '\(peerID.displayName)': \(error, privacy: .public)")
        }
    }

    /// Проверить ответ и закрепить за устройством адрес.
    private func acceptHello(_ hello: HelloPayload, from peerID: MCPeerID) {
        guard let nonce = issuedNonces[peerID] else {
            return  // мы его ни о чём не спрашивали
        }

        guard let peer = NearbyHandshake.verify(hello: hello,
                                                nonce: nonce,
                                                advertised: advertisedKeys[peerID]) else {
            Logger.nearby.error("Session: '\(peerID.displayName)' failed the challenge")
            return
        }

        // Шифр — часть рукопожатия: собеседник без него не подтверждён.
        guard let identity,
              let session = try? sessionKey(for: peerID),
              let cipher = try? ConversationCipher(identity: identity, session: session, peer: peer) else {
            Logger.nearby.error("Session: No cipher for '\(peerID.displayName)'")
            return
        }

        let address = peer.fingerprint
        issuedNonces.removeValue(forKey: peerID)
        addresses[peerID] = address
        discoveredPeerIDs[address] = peerID
        verifiedPeers.insert(peerID)
        ciphers[peerID] = cipher

        Logger.nearby.notice("Session: '\(peerID.displayName)' confirmed (\(address, privacy: .private(mask: .hash)))")
        emitPeers()
    }

    // MARK: - Wall

    func requestWall(from address: String) async throws {
        try await sendPacket(MultipeerPacket(wallRequest: ()), to: address)
        Logger.nearby.info("Session: Asked '\(address, privacy: .private(mask: .hash))' for their wall")
    }

    func sendWall(_ strokes: [Stroke], to address: String) async throws {
        let peerID = try connectedPeerID(named: address)
        try await sendPacket(try MultipeerPacket(wallState: try seal(strokes, kind: .wall, for: peerID)),
                             to: address)
        Logger.nearby.debug("Session: Sent own wall (\(strokes.count) strokes) to '\(address, privacy: .private(mask: .hash))'")
    }

    // MARK: - Шифр

    /// Запечатать для устройства. Шифр есть у каждого подтверждённого —
    /// он заводится в рукопожатии, — так что его отсутствие здесь означает
    /// не «ещё не договорились», а ошибку в порядке вызовов.
    private func seal<T: Encodable>(_ value: T, kind: SealedKind, for peerID: MCPeerID) throws -> SealedPayload {
        guard let cipher = ciphers[peerID], let address = addresses[peerID] else {
            throw MultipeerError.noCipher
        }
        return try cipher.seal(value, kind: kind, from: myAddress, to: address)
    }

    /// Открыть от устройства. Не открылось — значит, не от него или не нам.
    /// Открытый текст от старой сборки здесь не разберётся, и правильно:
    /// принимать его значило бы принимать подделку от кого угодно.
    private func open<T: Decodable>(_ sealed: SealedPayload,
                                    as type: T.Type,
                                    kind: SealedKind,
                                    from peerID: MCPeerID) throws -> T {
        guard let cipher = ciphers[peerID], let sender = addresses[peerID] else {
            throw MultipeerError.noCipher
        }
        return try cipher.open(sealed, as: type, kind: kind, from: sender, to: myAddress)
    }

    private func sendPacket(_ packet: MultipeerPacket, to address: String) async throws {
        guard let session = session else {
            throw MultipeerError.noSession
        }

        let peerID = try connectedPeerID(named: address)
        let data = try JSONEncoder().encode(packet)

        try session.send(data, toPeers: [peerID], with: .reliable)
    }

    // MARK: - Helpers

    private func getStableUUID(for peerID: MCPeerID) -> UUID {
        if let existing = peerUUIDs[peerID] {
            return existing
        }
        let newUUId = UUID()
        peerUUIDs[peerID] = newUUId
        return newUUId
    }

    /// Конвертирм internal state в модели Peer для ViewModel.
    private func emitPeers() {
        let peers = discoveredPeers.map { peerID, displayName in
            let status: PeerStatus

            // Подключённый, но не подтвердивший ключ — ещё не собеседник:
            // писать ему нельзя, и показывать его готовым нечестно.
            if connectedPeers.contains(peerID) && verifiedPeers.contains(peerID) {
                status = .connected
            } else if connectedPeers.contains(peerID) || connectingPeers.contains(peerID) {
                status = .connecting
            } else {
                status = .notConnected
            }
            return Peer(id: getStableUUID(for: peerID),
                        address: addresses[peerID],
                        displayName: displayName,
                        status: status,
                        lastSeen: Date(),
                        rssi: peerRSSI[peerID],
                        distance: peerDistances[peerID])
        }
        // Сортировка обязательна: `discoveredPeers` — словарь, порядок его
        // обхода меняется от вызова к вызову. Без стабильного порядка список
        // «дёргается» в UI, а `removeDuplicates` на стороне потребителя не
        // может опознать два одинаковых по сути обновления.
        .sorted { $0.displayName < $1.displayName }

        peerBroadcast.yield(peers)
    }

    /// `deinit` — `isolated`: обычный, вне главного актора, до изолированного
    /// состояния не дотягивается. Закрывать потоки руками не нужно: вместе с
    /// сервисом освобождаются броадкастеры, а `AsyncStream` завершается сам,
    /// когда его continuation деаллоцируется.
    /// Остановку advertiser/browser/session делает `stopDeviceDiscovery()`.
    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        // Таймер симуляции держит self слабо и сам бы не закончился никогда.
        rssiSimulationTask?.cancel()
        Logger.lifecycle.debug("MultipeerService deinit")
    }
}

// MARK: - Симуляция RSSI (пока нет Core Bluetooth)

extension MultipeerService {

    /// Одна отменяемая задача с таймером вместо цепочки
    /// `Task { sleep; simulateRSSIUpdates() }`, которая порождала себя заново
    /// после каждого тика. Та цепочка не отменялась вовсе: жила после
    /// остановки поиска, заводила вторую ветку на каждом возврате из фона
    /// и держала сервис в памяти вечно — `deinit` никогда не наступал.
    ///
    /// Internal ради тестов на отмену: в проде вызывается из
    /// `resumeDiscovery`/`suspendDiscovery`.
    func startRSSISimulation() {
        guard rssiSimulationTask == nil else {
            return
        }

        rssiSimulationTask = Task { [weak self] in
            // Паузу читаем на каждом тике, а не фиксируем при старте:
            // тепловой режим меняет интервал на лету, перезапуск не нужен.
            while !Task.isCancelled {
                guard let self else {
                    return
                }
                try? await Task.sleep(for: self.rssiUpdateInterval)
                guard !Task.isCancelled else {
                    return
                }
                self.simulateRSSIStep()
            }
        }
    }

    func stopRSSISimulation() {
        rssiSimulationTask?.cancel()
        rssiSimulationTask = nil
    }

    private func simulateRSSIStep() {
        rssiSimulationTicks += 1

        // Телефон не в курсе пустого списка: тик с нулём собеседников будил
        // бы процессор впустую. Счётчик тикает — тесты на отмену смотрят на
        // него, а вещать нечего.
        guard !discoveredPeers.isEmpty else {
            return
        }

        for peerID in discoveredPeers.keys {
            let rssi = Int.random(in: -90...(-40))
            peerRSSI[peerID] = rssi
            peerDistances[peerID] = calculateDistance(from: rssi)
        }
        emitPeers()
    }
}

// MARK: - MCNearbyServiceAdvertiserDelegate

extension MultipeerService: MCNearbyServiceAdvertiserDelegate {

    /// Кто-то нашёл нас и хочет подключиться (invite).
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                                didReceiveInvitationFromPeer peerID: MCPeerID,
                                withContext context: Data?,
                                invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        // Замыкание из MultipeerConnectivity не помечено `@Sendable`, но
        // фреймворк гарантирует, что вызвать его можно ровно один раз
        // с любой очереди. Оборачиваем явно, чтобы протащить на главный актор.
        let respond = UncheckedSendableBox(invitationHandler)
        Task { @MainActor in
            let invitationHandler = respond.value
            Logger.nearby.debug("Advertiser: Received invite from '\(peerID.displayName)'")
            guard let session = session else {
                invitationHandler(false, nil)
                return
            }

            if discoveredPeers[peerID] == nil {
                discoveredPeers[peerID] = peerID.displayName
                discoveredPeerIDs[peerID.displayName] = peerID
            }

            if let delegate = approvalDelegate {
                let shouldAccept = await askApproval(from: delegate, peerName: peerID.displayName)

                if shouldAccept {
                    connectingPeers.insert(peerID)
                    emitPeers()
                    invitationHandler(true, session)
                    Logger.nearby.info("Advertiser: Accepted invite from '\(peerID.displayName)'")
                } else {
                    invitationHandler(false, session)
                    Logger.nearby.info("Advertiser: Declined invite from '\(peerID.displayName)'")
                }
            } else {
                connectingPeers.insert(peerID)
                emitPeers()
                invitationHandler(true, session)
                Logger.nearby.info("Advertiser: Auto-accepted invite from '\(peerID.displayName)'")
            }
        }
    }

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                                didNotStartAdvertisingPeer error: any Error) {
        Task { @MainActor in
            Logger.nearby.error("Advertiser: Failed to start: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - MCNearbyServiceBrowserDelegate

extension MultipeerService: MCNearbyServiceBrowserDelegate {

    /// Устройство найдено.
    nonisolated func browser(_ browser: MCNearbyServiceBrowser,
                             foundPeer peerID: MCPeerID,
                             withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor in
            // Без ключа собеседник безадресный: писать ему некуда, отличить
            // его от тёзки нечем. Такие пропускаются — это старая сборка.
            guard let encoded = info?[NearbyHandshake.discoveryKey],
                  let key = Data(base64Encoded: encoded) else {
                Logger.nearby.info("Browser: '\(peerID.displayName)' has no key, ignoring")
                return
            }

            let address = DeviceIdentity.fingerprint(of: key)
            Logger.nearby.notice("Browser: Found peer '\(peerID.displayName)' (\(address, privacy: .private(mask: .hash)))")

            discoveredPeers[peerID] = peerID.displayName
            discoveredPeerIDs[address] = peerID
            addresses[peerID] = address
            advertisedKeys[peerID] = key

            if let rssiString = info?["RSSI"],
               let rssi = Int(rssiString) {
                peerRSSI[peerID] = rssi
                peerDistances[peerID] = calculateDistance(from: rssi)
                Logger.nearby.debug("RSSI for \(peerID.displayName): \(rssi) dBm (~\(Int(self.peerDistances[peerID] ?? 0))m)")
            }

            emitPeers()
        }
    }

    /// Устройство пропало из радиуса.
    nonisolated func browser(_ browser: MCNearbyServiceBrowser,
                             lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            Logger.nearby.notice("Browser: Lost peer: '\(peerID.displayName)'")
            discoveredPeers.removeValue(forKey: peerID)
            if let address = addresses.removeValue(forKey: peerID) {
                discoveredPeerIDs.removeValue(forKey: address)
            }
            advertisedKeys.removeValue(forKey: peerID)
            issuedNonces.removeValue(forKey: peerID)
            verifiedPeers.remove(peerID)
            ciphers.removeValue(forKey: peerID)
            sessionKeys.removeValue(forKey: peerID)
            connectedPeers.remove(peerID)

            peerRSSI.removeValue(forKey: peerID)
            peerDistances.removeValue(forKey: peerID)

            emitPeers()
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser,
                             didNotStartBrowsingForPeers error: any Error) {
        Task { @MainActor in
            Logger.nearby.error("Browser: Failed to start: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - MCSessionDelegate

extension MultipeerService: MCSessionDelegate {

    // Состояние подключения изменилось
    nonisolated func session(_ session: MCSession,
                 peer peerID: MCPeerID,
                 didChange state: MCSessionState) {
        Task { @MainActor in
            switch state {
            case .notConnected:
                Logger.nearby.notice("Session: '\(peerID.displayName)' disconnected")
                connectedPeers.remove(peerID)
                connectingPeers.remove(peerID)
                verifiedPeers.remove(peerID)
                // Новая сессия — новое рукопожатие, новый сессионный ключ и
                // новый шифр. Старый ключ забывается насовсем: в этом и
                // состоит прямая секретность.
                ciphers.removeValue(forKey: peerID)
                sessionKeys.removeValue(forKey: peerID)
                issuedNonces.removeValue(forKey: peerID)

            case .connecting:
                Logger.nearby.debug("Session: '\(peerID.displayName)' connecting...")
                connectingPeers.insert(peerID)

            case .connected:
                Logger.nearby.notice("Session: '\(peerID.displayName)' connected")
                connectingPeers.remove(peerID)
                connectedPeers.insert(peerID)

                if discoveredPeers[peerID] == nil {
                    // Подключились к нам первыми, объявления мы не видели.
                    // Адрес узнаем из ответа на вызов.
                    discoveredPeers[peerID] = peerID.displayName
                }

                sendChallenge(to: peerID)

            @unknown default:
                break
            }

            emitPeers()
        }
    }

    // Получили данные
    nonisolated func session(_ session: MCSession,
                 didReceive data: Data,
                 fromPeer peerID: MCPeerID) {
        Task { @MainActor in
            let decoder = JSONDecoder()

            do {
                let packet = try decoder.decode(MultipeerPacket.self, from: data)

                // Рукопожатие идёт до всего остального: пока собеседник не
                // подтвердил ключ, неизвестно, кто он.
                switch packet.type {
                case .challenge:
                    answerChallenge(packet.decodeChallenge(), from: peerID)
                    return

                case .hello:
                    acceptHello(try packet.decodeHello(), from: peerID)
                    return

                default:
                    break
                }

                // Отправитель — тот, чей ключ подтверждён подписью, а не тот,
                // кем он назвался внутри пакета.
                guard verifiedPeers.contains(peerID), let sender = addresses[peerID] else {
                    Logger.nearby.notice("Session: Ignoring \(String(describing: packet.type), privacy: .public) from unverified '\(peerID.displayName)'")
                    return
                }

                switch packet.type {
                case .message:
                    let payload = try open(try packet.decodeMessage(),
                                           as: MessagePayload.self, kind: .message, from: peerID)
                    Logger.nearby.debug("Session: Received message from \(sender, privacy: .private(mask: .hash))")
                    messageBroadcast.yield(Addressed(sender: sender, value: payload))

                case .typing:
                    Logger.nearby.debug("Session: Received typing event from \(sender, privacy: .private(mask: .hash))")
                    let event = try packet.decodeTypingEvent()
                    typingBroadcast.yield(Addressed(sender: sender, value: event))

                case .stroke:
                    let stroke = try open(try packet.decodeStroke(),
                                          as: Stroke.self, kind: .stroke, from: peerID)
                    Logger.nearby.debug("Session: Received stroke from \(sender, privacy: .private(mask: .hash))")
                    strokeBroadcast.yield(Addressed(sender: sender, value: stroke))

                case .wallRequest:
                    Logger.nearby.debug("Session: '\(sender, privacy: .private(mask: .hash))' asked for the wall")
                    wallRequestBroadcast.yield(sender)

                case .wallState:
                    let strokes = try open(try packet.decodeWallState(),
                                           as: [Stroke].self, kind: .wall, from: peerID)
                    Logger.nearby.debug("Session: Received wall from \(sender, privacy: .private(mask: .hash))")
                    wallStateBroadcast.yield(Addressed(sender: sender, value: strokes))

                case .challenge, .hello:
                    break  // разобрано выше
                }

            } catch {
                Logger.nearby.error("Session: Failed to decode message: \(error, privacy: .public)")
            }
        }
    }

    // MARK: — Unused MCSessionDelegate methods

    nonisolated func session(_ session: MCSession,
                 didReceive stream: InputStream,
                 withName streamName: String,
                 fromPeer peerID: MCPeerID) {
        // Не используется streams
    }

    nonisolated func session(_ session: MCSession,
                 didStartReceivingResourceWithName resourceName: String,
                 fromPeer peerID: MCPeerID,
                 with progress: Progress) {
        // Не используется file transfers
    }

    nonisolated func session(_ session: MCSession,
                 didFinishReceivingResourceWithName resourceName: String,
                 fromPeer peerID: MCPeerID,
                 at localURL: URL?,
                 withError error: (any Error)?) {
        // Не используется file transfers
    }
}

// MARK: - Errors

enum MultipeerError: LocalizedError {
    case noSession
    case noPeers
    case sendFailed
    case peerNotFound
    /// Собеседник подтверждён, а шифра нет. Не должно случаться: шифр
    /// заводится в момент подтверждения.
    case noCipher

    var errorDescription: String? {
        switch self {
        case .noSession:
            return String(localized: "MCSession не создана")

        case .noPeers:
            return String(localized: "Нет подключённых устройств")

        case .sendFailed:
            return String(localized: "Не удалось отправить сообщение")

        case .peerNotFound:
            return String(localized: "Устройство не найдено")

        case .noCipher:
            return String(localized: "Нет ключа переписки с этим устройством")
        }
    }
}
