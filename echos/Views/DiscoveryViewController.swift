//
//  DiscoveryViewController.swift
//  echos
//
//  Created by Artem Rodionov on 13.03.2026.
//

import EchosCrypto
import SwiftUI
import UIKit

// Долг: тип вырос за лимит .swiftlint.yml. Разрезать, а не поднимать лимит.
// swiftlint:disable:next type_body_length
final class DiscoveryViewController: UIViewController {

    // MARK: - ViewModel

    let viewModel: ChatViewModel

    /// Переходы просим у координатора, а не двигаем навигацию сами.
    /// Слабо: координатор держит нас сильно, обратная сильная ссылка —
    /// цикл, который не разорвать. Просится через init нельзя: координатор
    /// создаёт нас до конца собственной инициализации, поэтому прикрепляем
    /// сразу после создания.
    weak var coordinator: AppCoordinator?

    private let radarState = RadarState()

    init(viewModel: ChatViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - UI Components

    private let titleLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.micro
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setTracked("echos", tracking: Typography.wide)
        return label
    }()

    /// Своё имя — под названием приложения, нажатием меняется.
    ///
    /// Место выбрано не от нехватки: имя это про вас, и стоять ему там же,
    /// где имя приложения. Отдельного экрана настроек в echos нет, а прятать
    /// единственную настройку в меню чужого экрана — верный способ, чтобы её
    /// не нашли.
    private lazy var nameButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.scalesTitle { Typography.micro }
        config.contentInsets = .zero
        config.baseForegroundColor = .ink

        let button = UIButton(configuration: config)
        button.contentHorizontalAlignment = .leading
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    /// Свой адрес — под именем. Это то, что собеседник сверяет со своим
    /// экраном, и единственный способ заметить посредника: имя можно
    /// повторить, отпечаток ключа — нет. Нажатием копируется.
    private lazy var addressButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.scalesTitle { Typography.micro }
        config.contentInsets = .zero
        config.baseForegroundColor = .inkMuted

        let button = UIButton(configuration: config)
        button.contentHorizontalAlignment = .leading
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    /// Сколько рядом. Пусто — значит ноль, и говорить об этом незачем.
    private let peerCountLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.micro
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private lazy var radarView: UIView = {
        let radarSwiftUI = RadarView(state: radarState)
        let hosting = UIHostingController(rootView: radarSwiftUI)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        // Радар — картинка: то же, что он показывает, словами говорит кнопка
        // «Рядом N — посмотреть» под ним. VoiceOver его пропускает.
        hosting.view.accessibilityElementsHidden = true
        addChild(hosting)
        hosting.didMove(toParent: self)
        return hosting.view
    }()

    /// Своя стена. Раньше открывалась только из меню чата, то есть была
    /// недоступна, пока рядом никого нет, — хотя смысл стены как раз в том,
    /// чтобы смотреть её, когда никого нет.
    private lazy var wallButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.scalesTitle { Typography.micro }
        config.attributedTitle = AttributedString(
            String(localized: "моя стена"),
            attributes: AttributeContainer([
                .kern: Typography.narrow
            ])
        )
        config.baseForegroundColor = .inkMuted

        let button = UIButton(configuration: config)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    /// Когда разговоров ещё не было. Отдельно от строки под радаром: та про
    /// то, кто вокруг, эта — про то, с кем вы говорили.
    private let noConversationsLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.caption
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.textAlignment = .center
        label.numberOfLines = 0
        label.text = String(localized: "Разговоров пока нет.")
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    /// Чем держим связь. Раньше выбора не было вовсе: приложение работало
    /// только с теми, кто рядом, а дальняя связь включалась аргументом
    /// запуска в схеме Xcode — то есть была доступна одному человеку в мире.
    private lazy var linkButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.scalesTitle { Typography.micro }
        config.baseForegroundColor = .inkMuted

        let button = UIButton(configuration: config)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    /// Одна строка вместо крутящейся иконки с надписью капсом.
    /// Показывается, только когда сказать действительно есть что.
    private let statusLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.caption
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private let tableView: UITableView = {
        let table = UITableView()
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.translatesAutoresizingMaskIntoConstraints = false
        return table
    }()

    /// Возобновлять поиск при возврате из фона только если он реально шёл.
    private var shouldResumeDiscovery = false

    /// Ваши люди. Главный экран отвечает на вопрос «с кем я разговариваю», а
    /// не «кто вокруг»: вокруг может не быть никого, а разговоры остаются.
    private var conversations: [ConversationSummary] = []

    /// Загрузка идёт из базы и асинхронно, а поводов обновиться много —
    /// без этого флага они бы наслаивались.
    private var isReloadingConversations = false

    // MARK: - Lifecycle

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        navigationController?.setNavigationBarHidden(true, animated: animated)

        // Возврат из чата — там могли написать, и последняя реплика в списке
        // уже другая.
        reloadConversations()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // У радара нет заголовка, поэтому кнопка возврата на вложенных
        // экранах называлась бы системным «Back».
        navigationItem.backButtonTitle = String(localized: "Назад")

        setupUI()
        setupTableView()
        bindViewModel()
        startAnimations()
        setupAppLifecycleObservers()

        updateNameButton()
        updateAddressButton()
        updateLinkButton()

        // Поиск не начинается, пока не спросили имя: иначе собеседники
        // увидят «Без имени», и переименование уже ничего не исправит —
        // они запомнят вас таким.
        Task {
            if !UserSettings.hasCompletedOnboarding {
                await askForName(
                    title: String(localized: "Как вас зовут?"),
                    message: String(localized: "Это имя увидят те, кто окажется рядом.")
                )
            }

            await startDiscovery()
        }
    }

    // MARK: - Связь

    private var usesRelay: Bool {
        PeerTransportFactory.kind(usesRelay: UserSettings.usesRelay,
                                  customURL: UserSettings.relayURL) != .nearby
    }

    private func updateLinkButton() {
        linkButton.configuration?.attributedTitle = AttributedString(
            usesRelay ? String(localized: "связь · через сервер") : String(localized: "связь · рядом"),
            attributes: AttributeContainer([
                .kern: Typography.narrow
            ])
        )
    }

    @objc
    private func chooseLink() {
        let sheet = UIAlertController(
            title: String(localized: "Как держать связь"),
            message: String(localized: """
                Рядом — напрямую между устройствами, без интернета, метров на сто. \
                Через сервер — с кем угодно, где есть сеть; кто рядом, останется рядом.
                """),
            preferredStyle: .actionSheet
        )

        sheet.addAction(UIAlertAction(title: String(localized: "Только рядом"), style: .default) { [weak self] _ in
            self?.setUsesRelay(false)
        })

        sheet.addAction(UIAlertAction(title: String(localized: "Рядом и через сервер"), style: .default) { [weak self] _ in
            self?.setUsesRelay(true)
        })

        sheet.addAction(UIAlertAction(title: String(localized: "Отмена"), style: .cancel))

        // На широком экране лист привязывается к кнопке, иначе упадёт.
        sheet.popoverPresentationController?.sourceView = linkButton
        sheet.popoverPresentationController?.sourceRect = linkButton.bounds

        present(sheet, animated: true)
    }

    private func setUsesRelay(_ enabled: Bool) {
        guard enabled != UserSettings.usesRelay else {
            return
        }

        UserSettings.usesRelay = enabled
        updateLinkButton()

        // Транспорт выбирается при создании, поэтому меняем не настройку
        // на лету, а собираем его заново.
        Task {
            viewModel.multipeerService?.stopDeviceDiscovery()
            await startDiscovery()
            updateUI()
        }
    }

    // MARK: - Имя

    private func updateNameButton() {
        nameButton.configuration?.attributedTitle = AttributedString(
            UserSettings.displayName,
            attributes: AttributeContainer([
                .kern: Typography.narrow
            ])
        )
    }

    // MARK: - Адрес

    private var ownAddress: String {
        (try? DeviceIdentity.current().fingerprint) ?? ""
    }

    private func updateAddressButton(text: String? = nil) {
        let address = ownAddress
        addressButton.isHidden = address.isEmpty
        addressButton.configuration?.attributedTitle = AttributedString(
            text ?? String(localized: "адрес · \(Fingerprint.display(address))"),
            attributes: AttributeContainer([
                .kern: Typography.narrow
            ])
        )
    }

    @objc
    private func copyAddress() {
        let address = ownAddress
        guard !address.isEmpty else {
            return
        }

        UIPasteboard.general.string = Fingerprint.display(address)
        updateAddressButton(text: String(localized: "адрес скопирован"))

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.updateAddressButton()
        }
    }

    @objc
    private func changeName() {
        Task {
            await askForName(title: String(localized: "Как вас зовут?"),
                             message: String(localized: "Имя увидят те, кто окажется рядом."))

            // Транспорт берёт имя при создании, поэтому пересобираем его
            // целиком. Заодно снимаются старые подписки.
            viewModel.multipeerService?.stopDeviceDiscovery()
            await startDiscovery()
        }
    }

    private func startDiscovery() async {
        viewModel.initialize()
        viewModel.multipeerService?.approvalDelegate = self
        await viewModel.startDeviceDiscovery()
        radarState.isScanning = true

        // Хранилища подключены — координатор может выполнить маршруты,
        // пришедшие раньше (ссылка, нажатие в поиске).
        coordinator?.markReady()
    }

    /// Спрашивает имя и не отпускает, пока не назовут.
    ///
    /// Отмены нет намеренно: без имени в echos делать нечего, а «Без имени»
    /// в списке у собеседника — не тот результат, ради которого стоит давать
    /// выбор.
    private func askForName(title: String, message: String) async {
        await withCheckedContinuation { continuation in
            presentNameAlert(title: title, message: message) {
                continuation.resume()
            }
        }
    }

    private func presentNameAlert(title: String,
                                  message: String,
                                  completion: @escaping () -> Void) {
        let alert = UIAlertController(title: title,
                                      message: message,
                                      preferredStyle: .alert)

        alert.addTextField { field in
            field.placeholder = String(localized: "Имя")
            field.text = UserSettings.userName
            field.autocapitalizationType = .words
            field.returnKeyType = .done
            field.clearButtonMode = .whileEditing
        }

        let confirm = UIAlertAction(title: String(localized: "Готово"), style: .default) { [weak self] _ in
            let entered = alert.textFields?.first?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            guard !entered.isEmpty else {
                // Пустое имя — не ответ. Спрашиваем заново.
                self?.presentNameAlert(title: title, message: message, completion: completion)
                return
            }

            UserSettings.userName = entered
            self?.updateNameButton()
            completion()
        }

        alert.addAction(confirm)
        alert.preferredAction = confirm
        present(alert, animated: true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)

        stopAnimations()

        // navigationController?.setNavigationBarHidden(false, animated: animated)  // ❌ НЕ НУЖНО
    }

    // MARK: - App Lifecycle

    /// Наблюдатели живут здесь, а не в ChatViewController: этот экран —
    /// root навигации и владелец ChatViewModel, он жив всё время работы
    /// приложения. ChatViewController существует только пока открыт чат,
    /// и свернуть приложение с экрана радара он бы не поймал.
    private func setupAppLifecycleObservers() {
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification,
                                               object: nil
        )

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification,
                                               object: nil
        )

        // Serious/critical — гасим анимации радара, пока телефон не остынет.
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(thermalStateDidChange),
                                               name: ProcessInfo.thermalStateDidChangeNotification,
                                               object: nil
        )
        updateCalmForThermalState()
    }

    @objc
    private func thermalStateDidChange() {
        updateCalmForThermalState()
    }

    /// Связь в фоне — дело транспортов: Multipeer останавливается сам,
    /// релей ещё полминуты живёт ради уведомлений. Здесь только экран.
    @objc
    private func appDidEnterBackground() {
        guard viewModel.isDiscovering else {
            return
        }

        shouldResumeDiscovery = true
        radarState.isScanning = false
        stopAnimations()
    }

    @objc
    private func appWillEnterForeground() {
        guard shouldResumeDiscovery else {
            return
        }

        shouldResumeDiscovery = false
        startAnimations()
        radarState.isScanning = true
    }

    deinit {
        widgetUpdateTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Status Bar

    override var preferredStatusBarStyle: UIStatusBarStyle {
        traitCollection.userInterfaceStyle == .light ? .darkContent : .lightContent
    }

    override var prefersStatusBarHidden: Bool {
        return false
    }

    // MARK: - Layout

    /// Наименьшая область нажатия — 44 пункта, как требует Apple.
    private static let minimumTarget: CGFloat = 44

    /// Сколько зона нажатия добавляет сверху и снизу к строке мелкого текста.
    private static let targetSlack: CGFloat = 15

    private lazy var layoutConstraints: [NSLayoutConstraint] = {
        [
            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor,
                                            constant: Space.room),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor,
                                                constant: Space.margin),

            // Имя, адрес и строка под радаром нажимаются, а текст у них в одну
            // мелкую строку — область нажатия выходила около 13 пунктов при
            // норме 44. Высота — не меньше 44, текст по центру, а отступы
            // меньше на ту же величину: текст стоит, где стоял, растёт только
            // невидимая зона нажатия.
            nameButton.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumTarget),
            addressButton.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumTarget),
            statusLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumTarget),

            nameButton.topAnchor.constraint(equalTo: titleLabel.bottomAnchor,
                                            constant: Space.tight - Self.targetSlack),
            nameButton.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            nameButton.trailingAnchor.constraint(lessThanOrEqualTo: peerCountLabel.leadingAnchor,
                                                 constant: -Space.step),

            addressButton.topAnchor.constraint(equalTo: nameButton.bottomAnchor,
                                               constant: Space.tight - 2 * Self.targetSlack),
            addressButton.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),

            peerCountLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            peerCountLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor,
                                                     constant: -Space.margin),

            radarView.topAnchor.constraint(equalTo: addressButton.bottomAnchor, constant: Space.ma - Self.targetSlack),
            radarView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            radarView.widthAnchor.constraint(equalToConstant: 240),
            radarView.heightAnchor.constraint(equalToConstant: 240),

            statusLabel.topAnchor.constraint(equalTo: radarView.bottomAnchor, constant: Space.room - Self.targetSlack),
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            tableView.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: Space.ma - Self.targetSlack),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: linkButton.topAnchor),

            linkButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            linkButton.bottomAnchor.constraint(equalTo: wallButton.topAnchor),

            noConversationsLabel.centerXAnchor.constraint(equalTo: tableView.centerXAnchor),
            noConversationsLabel.centerYAnchor.constraint(equalTo: tableView.centerYAnchor),
            noConversationsLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor,
                                                          constant: Space.margin),
            noConversationsLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor,
                                                           constant: -Space.margin),

            wallButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            wallButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                                               constant: -Space.step)
        ]
    }()

    // MARK: - Setup

    private func setupUI() {
        view.backgroundColor = UIColor.surface

        setupLayout()
    }

    private func setupLayout() {
        view.addSubview(titleLabel)
        view.addSubview(nameButton)
        view.addSubview(addressButton)
        view.addSubview(peerCountLabel)
        view.addSubview(radarView)
        view.addSubview(statusLabel)
        view.addSubview(tableView)
        view.addSubview(noConversationsLabel)
        view.addSubview(linkButton)
        view.addSubview(wallButton)

        wallButton.addTarget(self, action: #selector(showOwnWall), for: .touchUpInside)
        linkButton.addTarget(self, action: #selector(chooseLink), for: .touchUpInside)
        nameButton.addTarget(self, action: #selector(changeName), for: .touchUpInside)
        addressButton.addTarget(self, action: #selector(copyAddress), for: .touchUpInside)

        // Круг был украшением: он показывал, что поиск идёт, но нажать на
        // него было нельзя. Теперь это единственный вход к тем, кто вокруг.
        radarView.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(showNearby))
        )
        radarView.isUserInteractionEnabled = true

        let statusTap = UITapGestureRecognizer(target: self, action: #selector(showNearby))
        statusLabel.addGestureRecognizer(statusTap)
        statusLabel.isUserInteractionEnabled = true

        NSLayoutConstraint.activate(layoutConstraints)
    }

    private func setupTableView() {
        tableView.delegate = self
        tableView.register(ConversationCell.self,
                           forCellReuseIdentifier: ConversationCell.reuseIdentifier)
        tableView.dataSource = conversationsDataSource
    }

    /// Diffable: анимированные вставки/удаления вместо reloadData, а
    /// изменившаяся строка перерисовывается на месте — идентичность
    /// у ConversationSummary адресная.
    private lazy var conversationsDataSource =
        UITableViewDiffableDataSource<Int, ConversationSummary>(tableView: tableView) { tableView, indexPath, conversation in
        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: ConversationCell.reuseIdentifier,
            for: indexPath) as? ConversationCell else {
            return UITableViewCell()
        }
        cell.configure(with: conversation)
        return cell
    }

    /// Снапшот = текущее состояние списка. Пересобирается целиком на
    /// каждое обновление: data source сам вычисляет дельту.
    private func applyConversations() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, ConversationSummary>()
        snapshot.appendSections([0])
        snapshot.appendItems(conversations)
        conversationsDataSource.apply(snapshot, animatingDifferences: true)
    }

    @objc
    private func showOwnWall() {
        coordinator?.route(.ownWall)
    }

    // MARK: - Animations

    /// Вращение и пульсация ушли вместе с иконкой: единственное движение
    /// на экране — круг на воде в RadarView.
    private func startAnimations() {}

    private func stopAnimations() {}

    // MARK: - Binding

    private func bindViewModel() {
        updateUI()
        scheduleObservation()
        observeNotices()
    }

    // MARK: - Входящее

    /// Главный экран живёт всё время — корень навигации, — поэтому именно он
    /// слушает входящее и показывает баннер, на каком бы экране мы ни были.
    private var shownNoticeID: UUID?

    private func observeNotices() {
        withObservationTracking {
            _ = viewModel.latestNotice
            _ = viewModel.unreadCounts
            _ = viewModel.persistedBatches
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.handleNotice()
                self.observeNotices()
            }
        }
    }

    private func handleNotice() {
        // Список разговоров — с точками непрочитанного.
        reloadConversations()

        guard let notice = viewModel.latestNotice, notice.messageID != shownNoticeID else {
            return
        }
        shownNoticeID = notice.messageID

        // Свёрнутому приложению баннер не нужен: сообщение сохранится и
        // при возврате будет ждать числом в списке. Уведомлений на экране
        // блокировки нет намеренно — см. ADR 005.
        guard UIApplication.shared.applicationState == .active else {
            return
        }

        // Окно — у навигации, не у своей вью: когда сверху другой экран,
        // навигация снимает нашу вью с иерархии, и `view.window` пуст.
        guard let window = navigationController?.view.window ?? view.window else {
            return
        }
        NoticeBanner.show(notice, in: window) { [weak self] in
            self?.coordinator?.route(
                .conversation(address: notice.address, name: notice.name, focus: nil)
            )
        }
    }

    /// Всплески событий транспорта (присутствие, тики RSSI) иначе шли на
    /// экран по одному: каждый — пересборка списка и reloadData. Серия
    /// схлопывается в один проход: пока события идут, перерисовка ждёт.
    private var uiUpdateTask: Task<Void, Never>?

    private func scheduleUIUpdate() {
        uiUpdateTask?.cancel()
        uiUpdateTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else {
                return
            }
            self.updateUI()
        }
    }

    private func scheduleObservation() {
        withObservationTracking {
            _ = viewModel.peers
        } onChange: { [weak self] in
            // onChange прилетает вне главного актора и вне изоляции вьюхи,
            // поэтому возвращаемся на него явно через Task { @MainActor }.
            Task { @MainActor in
                guard let self else { return }
                self.scheduleUIUpdate()
                self.scheduleObservation()
            }
        }
    }

    /// Кольцо на воде — украшение: в serious/critical тепловом режиме
    /// замерзает, пока телефон не остынет. Пауза не меняет сам поиск.
    private func updateCalmForThermalState() {
        radarState.calm = !EnergyPolicy.allowsAmbientAnimation(
            ProcessInfo.processInfo.thermalState
        )
    }

    /// Что показывать в списке. Демо-список подставляется, только если его
    /// явно попросили аргументом запуска.
    private var displayedPeers: [Peer] {
        if viewModel.peers.isEmpty, UserSettings.showsDemoPeers {
            return demoPeers()
        }
        return viewModel.peers
    }

    private func updateUI() {
        let displayPeers = displayedPeers

        peerCountLabel.text = displayPeers.isEmpty ? "" : "\(displayPeers.count)"
        radarState.nearbyCount = displayPeers.count

        // Строка под кругом — про то, кто вокруг, и она же подсказывает, что
        // круг нажимается.
        // «Рядом» через сервер было бы неправдой: собеседник может быть в
        // другом городе.
        if displayPeers.isEmpty {
            statusLabel.text = usesRelay ? String(localized: "Пока никого на связи") : String(localized: "Пока никого рядом")
        } else {
            let count = displayPeers.count
            statusLabel.text = usesRelay
                ? String(localized: "На связи \(count) — посмотреть")
                : String(localized: "Рядом \(count) — посмотреть")
        }

        // Кто на связи, видно по точке в строке разговора, поэтому список
        // пересобирается и при изменении присутствия.
        reloadConversations()
    }

    /// Снапшот для виджета не пишется на каждое обновление: непрочитанное
    /// меняется пачками. Схлопываем серию в один проход, как перерисовку.
    private var widgetUpdateTask: Task<Void, Never>?

    private func scheduleWidgetUpdate() {
        widgetUpdateTask?.cancel()
        widgetUpdateTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else {
                return
            }
            WidgetSnapshotWriter.update(with: conversations)
        }
    }

    /// Перечитать разговоры и перерисовать список.
    private func reloadConversations() {        guard !isReloadingConversations else {
            return
        }

        isReloadingConversations = true

        Task { [weak self] in
            guard let self else {
                return
            }

            conversations = await viewModel.getAllConversations()
            isReloadingConversations = false
            scheduleWidgetUpdate()

            // Подсказка про круг зависит от способа связи: «кто рядом» через
            // сервер было бы неправдой.
            noConversationsLabel.text = usesRelay
                ? String(localized: "Разговоров пока нет.\nНажмите на круг, чтобы посмотреть, кто на связи.")
                : String(localized: "Разговоров пока нет.\nНажмите на круг, чтобы посмотреть, кто рядом.")
            noConversationsLabel.isHidden = !conversations.isEmpty
            applyConversations()
        }
    }

    @objc
    private func showNearby() {
        coordinator?.route(.nearby)
    }
}

// MARK: - TableView

extension DiscoveryViewController: UITableViewDelegate {

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        // Строку берём у data source: список мог обновиться после касания.
        guard let conversation = conversationsDataSource.itemIdentifier(for: indexPath) else {
            return
        }

        coordinator?.route(
            .conversation(address: conversation.peerAddress,
                          name: conversation.peerName,
                          focus: nil)
        )
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        UITableView.automaticDimension
    }
}

// MARK: - PeerConnectionApproving

extension DiscoveryViewController: PeerConnectionApproving {
    func shouldAcceptConnection(from peerName: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else {
                    continuation.resume(returning: false)
                    return
                }

                let alert = UIAlertController(
                    title: "INCOMING CONNECTION",
                    message: "\(peerName) wants to connect. Accept?",
                    preferredStyle: .alert
                )

                alert.view.tintColor = UIColor.alive

                alert.addAction(UIAlertAction(title: "ACCEPT", style: .default) { _ in
                    continuation.resume(returning: true)
                })

                alert.addAction(UIAlertAction(title: "DECLINE", style: .destructive) { _ in
                    continuation.resume(returning: false)
                })

                self.present(alert, animated: true)
            }
        }
    }
}

extension DiscoveryViewController {

    private func demoPeers() -> [Peer] {
        return [
            Peer(
                id: UUID(),
                displayName: "UNIT-7F3A",
                status: .connected,
                lastSeen: Date(),
                rssi: -45,
                distance: 12
            ),
            Peer(
                id: UUID(),
                displayName: "GHOST-9X",
                status: .notConnected,
                lastSeen: Date(),
                rssi: -68,
                distance: 45
            ),
            Peer(
                id: UUID(),
                displayName: "NEO_WORM",
                status: .connecting,
                lastSeen: Date(),
                rssi: -58,
                distance: 28
            ),
            Peer(
                id: UUID(),
                displayName: "UNKNOWN_E",
                status: .failed,
                lastSeen: Date(),
                rssi: -95,
                distance: 98
            )
        ]
    }
}
