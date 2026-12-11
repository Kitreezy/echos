//
//  ChatViewController.swift
//  echos
//
//  Created by Artem Rodionov on 16.02.2026.
//

import AVFoundation
import UIKit
import SwiftUI
import OSLog

// Долг: файл и тип выросли за лимиты .swiftlint.yml. Разрезать, а не
// поднимать лимиты.
// swiftlint:disable file_length
// swiftlint:disable:next type_body_length
final class ChatViewController: UIViewController {

    private let sharedViewModel: ChatViewModel

    // MARK: - ViewModel

    private var viewModel: ChatViewModel {
        return sharedViewModel
    }

    /// Диалоги резервной копии живут, пока открыт пароль или выбор файла.
    private var backupFlow: ConversationBackupFlow?

    // MARK: - UI

    private let tableView: UITableView = {
        let table = UITableView()
        table.separatorStyle = .none
        table.backgroundColor = .surface
        table.keyboardDismissMode = .interactive
        table.allowsSelection = false
        table.translatesAutoresizingMaskIntoConstraints = false
        table.estimatedRowHeight = 80
        table.rowHeight = UITableView.automaticDimension

        return table
    }()

    /// Последний показанный снимок сообщений. Состояние подключения и
    /// печать приходят тем же наблюдением, но таблицу из-за них перегружать
    /// не нужно — на длинной переписке это и есть заметный hitch.
    private var renderedMessages: [Message] = []
    private var renderedConversationPeer: String?
    private var renderedTranslationRevision = -1

    /// Показывать оригинал вместо перевода. Переключается кнопкой в ячейке
    /// на всю ленту сразу: иначе «перевод» в каждом пузыре пришлось бы
    /// нажимать отдельно. При смене чата возвращаемся к переводу.
    private var showsOriginalTranslation = false
    /// Экран скачивания языков, пока он открыт.
    private var translationDownload: UIViewController?
    /// Последняя ошибка перевода — чтобы не показывать один и тот же алерт
    /// на каждую перерисовку.
    private var shownTranslationFailure: String?

    /// Задачи prefetch для отмены, когда строки ушли с экрана раньше, чем
    /// успели подготовиться.
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]

    /// Цвета — токенами палитры, а не системными `secondaryLabel`: системные
    /// зависят от оформления элемента, и строка шифрования выходила тёмно-
    /// серой на почти чёрном — 2.4:1 по аудиту доступности.
    private let statusLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.scaled(.systemFont(ofSize: 12, weight: .medium), as: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.textAlignment = .center
        // При крупном тексте адрес не помещается в строку — переносится.
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false

        return label
    }()

    private let typingLabel: UILabel = {
        let label = UILabel()
        label.textColor = .inkMuted
        label.font = .italicSystemFont(ofSize: 13)
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false

        return label
    }()

    private let emptyStateView: UIView = {
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "bubble.left.and.bubble.right"))
        icon.tintColor = .inkMuted
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.text = String(localized: "Нет сообщений\nНачни общаться!")
        label.textColor = .inkMuted
        label.font = Typography.scaled(.systemFont(ofSize: 16, weight: .medium), as: .callout)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(icon)
        container.addSubview(label)

        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -30),
            icon.widthAnchor.constraint(equalToConstant: 60),
            icon.heightAnchor.constraint(equalToConstant: 60),

            label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 16),
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 40),
            label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -40),
        ])

        return container
    }()

    private let inputContainer: UIView = {
        // Панель отделена от переписки волосяной линией, а не тенью:
        // тень на чёрном всё равно не видна, зато добавляет слой.
        let view = UIView()
        view.backgroundColor = .surface
        view.translatesAutoresizingMaskIntoConstraints = false

        let hairline = UIView()
        hairline.backgroundColor = .hairline
        hairline.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hairline)

        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: view.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale)
        ])

        return view
    }()

    private let textField: UITextField = {
        let textField = UITextField()
        textField.attributedPlaceholder = NSAttributedString(
            string: String(localized: "Сообщение"),
            attributes: [.foregroundColor: UIColor.inkMuted]
        )
        textField.borderStyle = .none
        textField.backgroundColor = .clear
        textField.textColor = .ink
        textField.font = Typography.body
        textField.adjustsFontForContentSizeCategory = true
        textField.tintColor = .own
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.returnKeyType = .send

        return textField
    }()

    /// Вход в набор мозаики — слева от поля, где обычно живёт вложение.
    private let mosaicButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "square.grid.3x3")
        config.baseForegroundColor = .inkMuted
        let button = UIButton(configuration: config)
        // Без подписи VoiceOver читает имя картинки: «square.grid.3x3».
        button.accessibilityLabel = String(localized: "Мозаика")
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    /// Вход в запись голосового — справа от поля, рядом с отправкой.
    private let micButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "mic")
        config.baseForegroundColor = .inkMuted
        let button = UIButton(configuration: config)
        button.accessibilityLabel = String(localized: "Голосовое сообщение")
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    private let sendButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "arrow.up")
        config.baseForegroundColor = .own
        let button = UIButton(configuration: config)
        button.accessibilityLabel = String(localized: "Отправить")
        button.translatesAutoresizingMaskIntoConstraints = false

        return button
    }()

    // MARK: - Ответ

    /// На что отвечаем. `nil` — пишем просто сообщение.
    private var replyingTo: Message?

    private lazy var replyBar: ReplyBar = {
        let bar = ReplyBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.onClose = { [weak self] in
            self?.cancelReply()
        }
        bar.onTap = { [weak self] in
            if let id = self?.replyingTo?.id {
                self?.scrollToMessage(id)
            }
        }
        return bar
    }()

    /// Плашка спрятана нулевой высотой, а не `isHidden`: лента над ней
    /// привязана к ней же и сжимается сама, без ручных отступов.
    private lazy var replyBarHeight = replyBar.heightAnchor.constraint(equalToConstant: 0)

    // MARK: - Закреп

    /// Закреплённое сверху чата. Высота нулевая, пока пина нет — тот же
    /// приём, что у replyBar: лента привязана к нижней кромке плашки.
    private lazy var pinnedBanner: PinnedMessageBanner = {
        let banner = PinnedMessageBanner()
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.onClose = { [weak self] in
            guard let message = self?.viewModel.pinnedMessage else {
                return
            }
            Task {
                await self?.viewModel.togglePin(message)
            }
        }
        banner.onJump = { [weak self] in
            self?.jumpToPinned()
        }
        return banner
    }()

    private lazy var pinnedBannerHeight = pinnedBanner.heightAnchor.constraint(equalToConstant: 0)

    // MARK: - Пересказ

    /// Пересказ живёт, пока не сменилось пропущенное: открыть его снова —
    /// увидеть готовое, а не ждать модель второй раз.
    private var digestStore: DigestStore?
    private var digestKey: [UUID] = []
    private weak var digestButton: UIBarButtonItem?

    private var typingAnimationTimer: Timer?
    private var typingDots = 0
    private var currentTypingPeer: String?

    /// Кэш отрисованных мозаик. Получаем извне: координатор передаёт общий
    /// на граф экземпляр, тест — свой, без прикосновения к синглтону.
    private let mosaicCache: MosaicChatImageCache

    // MARK: - Мозаика

    /// Черновик живёт, пока его не отправили или не очистили: закрыть
    /// палитру и вернуться к нему можно сколько угодно.
    private var mosaicDraft = Mosaic(columns: 4, rows: 4)
    private var isComposingMosaic = false

    /// Ждём один эмодзи с настоящей клавиатуры — для кисти, которой нет в
    /// палитре. Пока ждём, набранное — не сообщение.
    private var awaitingCustomBrush = false

    private lazy var palette: MosaicPaletteView = {
        let palette = MosaicPaletteView()
        palette.delegate = self
        return palette
    }()

    private lazy var draftView: MosaicDraftView = {
        let view = MosaicDraftView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = true
        view.onTap = { [weak self] column, row in
            self?.paint(column: column, row: row, toggling: true)
        }
        view.onDrag = { [weak self] column, row in
            self?.paint(column: column, row: row, toggling: false)
        }
        return view
    }()

    // MARK: Init

    /// Сообщение, которое показать при открытии, — найденное поиском.
    var focusedMessageID: UUID?

    init(viewModel: ChatViewModel, cache: MosaicChatImageCache = .shared) {
        self.sharedViewModel = viewModel
        self.mosaicCache = cache
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Lifecycle

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        navigationController?.setNavigationBarHidden(false, animated: animated)

        // Системный свайп-назад выключаем на чате: возврат тянет
        // собственный жест ChatTransitionDelegate, и двое за один
        // переход не дёргаются. Остальные экраны не тронуты — жест
        // системный включим обратно на исчезновении.
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false

        restoreMosaicDraft()
        restoreTextDraft()

        // Пока экран чата на экране, входящее в него — прочитанное, и
        // баннер о нём не нужен.
        viewModel.isConversationOnScreen = true

        // Чат мог смениться из списка разговоров, не пересоздавая экран:
        // заголовок и кнопки — от нового собеседника, а начатый ответ
        // остаётся в своей переписке.
        if let replyingTo, replyingTo.peerAddress != viewModel.currentConversationPeer {
            cancelReply()
        }
        setupNavigationBar()
    }

    /// Набросок этой переписки — сразу на экран, без палитры: видно, что
    /// начатое не пропало, а дорисовать можно кнопкой сетки.
    private func restoreMosaicDraft() {
        guard let address = viewModel.currentConversationPeer,
              let saved = UserSettings.mosaicDraft(for: address) else {
            return
        }
        mosaicDraft = saved
        draftView.show(mosaicDraft)
        draftView.isHidden = false
        updateMosaicChrome()
        draftVisibilityChanged()
    }

    /// Текстовый черновик подставляется в поле, если только сейчас не
    /// открыта палитра: там `textField` обслуживает ввод кисти.
    private func restoreTextDraft() {
        guard !isComposingMosaic else {
            return
        }
        textField.text = viewModel.currentConversationPeer.flatMap(UserSettings.textDraft(for:))
    }

    /// Сохраняем не только при уходе: система может убить приложение
    /// из фона без `viewWillDisappear`, а набор каждого символа дешевле
    /// потери абзаца.
    private func saveTextDraft() {
        guard !isComposingMosaic, !awaitingCustomBrush,
              let address = viewModel.currentConversationPeer else {
            return
        }
        UserSettings.setTextDraft(textField.text, for: address)
    }

    /// Открытый чат начинается с конца — с последних сообщений. Крутить
    /// ленту до раскладки бесполезно: у неё ещё нет размера, — поэтому
    /// первый раз это делается здесь, после раскладки, без анимации.
    private var needsScrollToBottom = true

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let insetChanged = updateDraftInset()

        if needsScrollToBottom || insetChanged {
            needsScrollToBottom = false
            scrollToBottom(animated: false)
        }

        // Страница короче экрана — прокрутки до верха не будет, а история
        // ещё есть. Догружаем сами, иначе тупик.
        if viewModel.hasMoreHistory, tableView.contentSize.height <= tableView.bounds.height {
            maybeLoadOlderMessages()
        }
    }

    /// Черновик лежит поверх ленты и не должен закрывать последние
    /// сообщения: лента получает отступ снизу на его высоту.
    ///
    /// Зовётся и из раскладки, и руками — при каждом появлении и уходе
    /// черновика. Одной раскладки мало: после отправки черновик прячется,
    /// а размеры экрана не меняются, раскладка не случается, и отступ
    /// оставался висеть пустым местом под последним сообщением.
    @discardableResult
    private func updateDraftInset() -> Bool {
        let inset = draftView.isHidden ? 0 : draftView.bounds.height + Space.tight
        guard tableView.contentInset.bottom != inset else {
            return false
        }
        tableView.contentInset.bottom = inset
        tableView.verticalScrollIndicatorInsets.bottom = inset
        return true
    }

    /// Черновик показался или спрятался: пересчитать отступ и не оставить
    /// ленту сдвинутой.
    private func draftVisibilityChanged() {
        view.layoutIfNeeded()
        if updateDraftInset() {
            scrollToBottom(animated: false)
        }
    }

    private func saveMosaicDraft() {
        guard let address = viewModel.currentConversationPeer else {
            return
        }
        UserSettings.setMosaicDraft(mosaicDraft, for: address)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "echos"
        view.backgroundColor = .surface

        setupNavigationBar()
        setupLayout()
        setupTableView()
        setupGestures()
        bindViewModel()
        setupAppLifecycleObservers()
        viewModel.translation.onChange = { [weak self] in
            self?.updateUI()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let id = focusedMessageID {
            focusedMessageID = nil
            scrollToMessage(id)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        viewModel.isConversationOnScreen = false
        saveTextDraft()

        // Возвращаем системный свайп-назад соседним экранам: чат им
        // не пользуется, а «кто рядом» и стена — пользуются.
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true

        Logger.lifecycle.debug("ChatViewController viewWillDisappear (isMovingFromParent: \(self.isMovingFromParent))")
        stopTypingAnimation()
    }

    // MARK: - App Lifecycle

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
    }

    // MARK: - Navigation Bar

    private func setupNavigationBar() {
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "chevron.left"),
            style: .plain,
            target: self,
            action: #selector(backToDiscovery)
        )
        // Свои кнопки-значки VoiceOver называет по-английски («Back», «More»)
        // или именем картинки. Подписи — по-русски, как всё приложение.
        navigationItem.leftBarButtonItem?.accessibilityLabel = String(localized: "Назад")

        // В заголовке имя, а не адрес: отпечаток ключа человеку ни о чём
        // не говорит.
        if let peerName = viewModel.currentConversationName {
            title = peerName
            // Приписка над заголовком — если собеседника мы не узнаём.
            // Именно здесь она нужнее всего: обмануть можно того, кто пишет,
            // а не того, кто смотрит на список.
            navigationItem.prompt = conversationNote()
        } else {
            title = "echos"
        }

        let menuButton = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: createMainMenu()
        )
        menuButton.accessibilityLabel = String(localized: "Меню")

        // Стена — половина смысла переписки, а не служебный пункт. В меню
        // третьим сверху её никто не находил.
        var items = [menuButton]

        if viewModel.currentConversationPeer != nil {
            let wall = UIBarButtonItem(
                image: UIImage(systemName: "scribble.variable"),
                style: .plain,
                target: self,
                action: #selector(openPeerWall)
            )
            wall.accessibilityLabel = String(localized: "Стена собеседника")
            items.append(wall)
        }

        // Пересказ — только когда есть что пересказывать. Остаётся до
        // выхода из чата: прочитать пересказ можно и второй раз.
        if viewModel.canDigest {
            let digest = UIBarButtonItem(
                image: UIImage(systemName: "text.badge.star"),
                style: .plain,
                target: self,
                action: #selector(showDigest)
            )
            digest.accessibilityLabel = String(localized: "Что я пропустил")
            items.append(digest)
            digestButton = digest
            refreshDigestBadge()
        }

        navigationItem.rightBarButtonItems = items
    }

    @objc
    private func openPeerWall() {
        guard let address = viewModel.currentConversationPeer else {
            return
        }

        showWall(of: address)
    }

    // MARK: - Layout

    private lazy var layoutConstraints: [NSLayoutConstraint] = {
        [
            // Status label
            // Строка нажимается — объясняет, как сверить адрес, — а высотой
            // была в одну мелкую строку. Область нажатия — не меньше 44.
            statusLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),

            // Table — под плашкой закрепа, а не под строкой статуса:
            // высотой плашка сжимает ленту сама.
            tableView.topAnchor.constraint(equalTo: pinnedBanner.bottomAnchor),
            pinnedBanner.topAnchor.constraint(equalTo: statusLabel.bottomAnchor),
            pinnedBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pinnedBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pinnedBannerHeight,
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            emptyStateView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyStateView.widthAnchor.constraint(equalTo: tableView.widthAnchor),

            // Typing
            typingLabel.topAnchor.constraint(equalTo: tableView.bottomAnchor, constant: 4),
            typingLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            typingLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            typingLabel.bottomAnchor.constraint(equalTo: replyBar.topAnchor, constant: -4),

            // Ответ — между лентой и полем ввода
            replyBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            replyBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            replyBar.bottomAnchor.constraint(equalTo: inputContainer.topAnchor),
            replyBarHeight,

            // InputContainer
            inputContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            inputContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // Ровно, а не «не меньше»: вместе с нулевыми скрытыми
            // typingLabel/replyBar неравенство оставляло систему без
            // одного уравнения — AutoLayout отдавал весь свободный ход
            // контейнеру (вырождался на весь экран), а таблица сообщений
            // схлопывалась в ноль. Равенство фиксирует высоту цепочки.
            // textField ≥ 40 ⇒ контейнер ≥ 64; при крупном тексте
            // (Dynamic Type) растёт вместе с полем, обрезки нет.
            inputContainer.heightAnchor.constraint(equalTo: textField.heightAnchor, constant: 24),
            inputContainer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: 0),

            // Панель записи — накрывает поле ввода, пока пишем.
            recordingBar.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor),
            recordingBar.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor),
            recordingBar.topAnchor.constraint(equalTo: inputContainer.topAnchor),
            recordingBar.bottomAnchor.constraint(equalTo: inputContainer.bottomAnchor),

            // Черновик мозаики — над полем ввода, справа, как своё сообщение.
            draftView.bottomAnchor.constraint(equalTo: typingLabel.topAnchor, constant: -Space.tight),
            draftView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Space.margin),

            // Мозаика
            mosaicButton.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor, constant: 4),
            mosaicButton.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            mosaicButton.widthAnchor.constraint(equalToConstant: 40),
            mosaicButton.heightAnchor.constraint(equalToConstant: 40),

            // TextField
            textField.leadingAnchor.constraint(equalTo: mosaicButton.trailingAnchor, constant: 4),
            textField.trailingAnchor.constraint(equalTo: micButton.leadingAnchor, constant: -10),
            textField.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),

            // Mic
            micButton.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -4),
            micButton.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            micButton.widthAnchor.constraint(equalToConstant: 40),
            micButton.heightAnchor.constraint(equalToConstant: 40),

            // Send button
            sendButton.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor, constant: -12),
            sendButton.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 40),
            sendButton.heightAnchor.constraint(equalToConstant: 40)
        ]
    }()

    private func setupLayout() {
        view.addSubview(statusLabel)

        // Строка с адресом нажимается: объясняет, зачем он и как сверить.
        statusLabel.isUserInteractionEnabled = true
        statusLabel.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(explainAddress))
        )
        view.addSubview(tableView)
        view.addSubview(emptyStateView)
        view.addSubview(typingLabel)
        view.addSubview(replyBar)
        view.addSubview(pinnedBanner)
        view.addSubview(inputContainer)
        inputContainer.addSubview(mosaicButton)
        inputContainer.addSubview(textField)
        inputContainer.addSubview(micButton)
        inputContainer.addSubview(sendButton)
        inputContainer.addSubview(recordingBar)
        view.addSubview(draftView)

        NSLayoutConstraint.activate(layoutConstraints)

        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)
        mosaicButton.addTarget(self, action: #selector(composeMosaic), for: .touchUpInside)
        micButton.addTarget(self, action: #selector(recordVoice), for: .touchUpInside)
        recordingBar.delegate = self
        recordingBar.isHidden = true
        textField.delegate = self
        textField.addTarget(self, action: #selector(textFieldDidChange), for: .editingChanged)
    }

    /// Открытый ряд реакций — над одним сообщением за раз.
    private var reactionPicker: ReactionPickerView?

    private func setupTableView() {
        tableView.dataSource = self
        tableView.prefetchDataSource = self
        tableView.delegate = self

        // Нажатие на сообщение — ряд реакций. Одно нажатие свободно:
        // выделение — долгое, ссылки — свои, и они отсеиваются в делегате.
        let tap = UITapGestureRecognizer(target: self, action: #selector(messageTapped))
        tap.delegate = self
        tableView.addGestureRecognizer(tap)
        tableView.register(MessageCell.self, forCellReuseIdentifier: MessageCell.reuseID)
    }

    private func setupGestures() {
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tapGesture.cancelsTouchesInView = false
        tableView.addGestureRecognizer(tapGesture)
    }

    @objc
    private func dismissKeyboard() {
        view.endEditing(true)
    }

    // MARK: - Binding

    /// Подписка на @Observable ViewModel через withObservationTracking.
    /// При каждом изменении observed-свойства вызывается onChange -  перегружаем UI.
    private func bindViewModel() {
        // Первый показ: без этого вызова заглушка «Нет сообщений» висит
        // поверх уже загруженной переписки, пока что-нибудь не изменится.
        updateUI()
        scheduleObservation()
    }

    private func scheduleObservation() {
        withObservationTracking {
            _ = viewModel.messages
            _ = viewModel.connectionStatus
            _ = viewModel.typingPeerName
            _ = viewModel.pinnedMessage
        } onChange: { [weak self] in
            // onChange прилетает вне главного актора и вне изоляции вьюхи,
            // поэтому возвращаемся на него явно через Task { @MainActor }.
            Task { @MainActor in
                guard let self else { return }
                self.updateUI()
                self.scheduleObservation()  // переподписка
            }
        }
    }

    private func updateUI() {
        statusLabel.text = viewModel.connectionStatus
        emptyStateView.isHidden = !viewModel.messages.isEmpty
        updatePinnedBanner()

        // Подключение, печать и статусы приходят через то же наблюдение, что
        // и сообщения. Таблицу перегружаем только по смене самих сообщений:
        // на 5000 строк полный reload ради строки состояния — готовый hitch.
        let translationRevision = viewModel.translation.revision
        let translationChanged = renderedTranslationRevision != translationRevision
        renderedTranslationRevision = translationRevision

        if renderedMessages != viewModel.messages {
            let shouldFollowBottom = isNearBottom()
            let conversationChanged = renderedConversationPeer != viewModel.currentConversationPeer
            let structureChanged = renderedMessages.count != viewModel.messages.count
                || conversationChanged
            // Верх ленты сдвинулся, потому что дочитали старые сообщения.
            // Высота выросла, и без поправки экран прыгнул бы вниз.
            let isPrepending = !conversationChanged
                && !renderedMessages.isEmpty
                && viewModel.messages.count > renderedMessages.count
                && viewModel.messages.first?.id != renderedMessages.first?.id
            let oldContentSize = tableView.contentSize
            let oldOffset = tableView.contentOffset
            if conversationChanged {
                showsOriginalTranslation = false
                shownTranslationFailure = nil
            }
            renderedMessages = viewModel.messages
            renderedConversationPeer = viewModel.currentConversationPeer
            if structureChanged {
                prefetchTasks.values.forEach { $0.cancel() }
                prefetchTasks.removeAll()
            }
            tableView.reloadData()

            if isPrepending {
                preserveHistoryPosition(oldContentSize: oldContentSize, oldOffset: oldOffset)
            } else if view.window != nil && (conversationChanged || shouldFollowBottom) {
                // Новое сообщение догоняет ленту, только если человек уже был
                // у конца. Читающего старое не дёргаем обратно вниз.
                scrollToBottom(animated: !conversationChanged)
            }
        } else if translationChanged {
            // Текст тот же, но у строк появился перевод или кнопка
            // «перевод/оригинал» — обновляем только готовые ячейки.
            tableView.reloadData()
        }

        updateTranslationDownload()
        updateMenu()
        refreshDigestBadge()

        if let peerName = viewModel.typingPeerName {
            if currentTypingPeer != peerName {
                currentTypingPeer = peerName
                startTypingAnimation(peerName: peerName)
            }
        } else {
            currentTypingPeer = nil
            stopTypingAnimation()
        }
    }

    /// Человек у конца ленты и готов увидеть новое сообщение. Порог —
    /// примерно одна высота строки, чтобы обычное покачивание пальца не
    /// отключало следование.
    private func isNearBottom() -> Bool {
        guard tableView.contentSize.height > tableView.bounds.height else {
            return true
        }
        let visibleBottom = tableView.contentOffset.y + tableView.bounds.height
        return tableView.contentSize.height - visibleBottom <= 120
    }

    // MARK: - Actions

    /// Мозаика — часть печатания: вместо клавиатуры выезжает палитра, над
    /// полем появляется черновик. Повторное нажатие убирает палитру,
    /// черновик остаётся до отправки.
    @objc
    private func composeMosaic() {
        setComposingMosaic(!isComposingMosaic)
    }

    private func setComposingMosaic(_ composing: Bool) {
        isComposingMosaic = composing
        awaitingCustomBrush = false

        // Перезагрузка ввода нужна, только когда поле уже в фокусе: тогда
        // палитра подменяет открытую клавиатуру. Не в фокусе — палитру
        // возьмёт `becomeFirstResponder`, а при закрытии `reloadInputViews`
        // строил системную клавиатуру, которую следующей строкой убирали.
        // Time Profiler на сценарии с палитрой показал это как треть времени
        // переключения.
        if composing {
            saveTextDraft()
            textField.text = ""
            textField.inputView = palette
            if textField.isFirstResponder {
                textField.reloadInputViews()
            } else {
                textField.becomeFirstResponder()
            }
            draftView.show(mosaicDraft)
            draftView.isHidden = false
        } else {
            textField.resignFirstResponder()
            textField.inputView = nil
            restoreTextDraft()
            // Начатое остаётся на виду и без палитры: так видно, что оно
            // не пропало. Пустой черновик показывать незачем.
            draftView.isHidden = mosaicDraft.isEmpty
        }

        updateMosaicChrome()
        draftVisibilityChanged()
    }

    /// Кнопка сетки и подсказка в поле говорят, в каком мы режиме — и что
    /// черновик есть, даже когда палитра убрана.
    private func updateMosaicChrome() {
        let hasDraft = !mosaicDraft.isEmpty
        mosaicButton.configuration?.baseForegroundColor = isComposingMosaic || hasDraft ? .own : .inkMuted
        // Цвет кнопки VoiceOver не видит — состояние словами.
        mosaicButton.accessibilityValue = isComposingMosaic ? String(localized: "палитра открыта") : (hasDraft ? String(localized: "есть черновик") : nil)
        // Подсказка про отправку в плейсхолдер не помещается на крупном
        // шрифте — поле однострочное. VoiceOver прочитает её из hint.
        textField.attributedPlaceholder = NSAttributedString(
            string: isComposingMosaic ? String(localized: "мозаика") : String(localized: "Сообщение"),
            attributes: [.foregroundColor: UIColor.inkMuted]
        )
        textField.accessibilityHint = isComposingMosaic ? String(localized: "стрелка отправит мозаику") : nil
    }

    /// `toggling` — нажатие: та же кисть по той же клетке стирает.
    /// Протягивание не стирает: палец, прошедший по уже покрашенной
    /// клетке, не должен её снимать.
    private func paint(column: Int, row: Int, toggling: Bool) {
        let brush = palette.brush
        let current = mosaicDraft[column, row]
        let next: String
        if brush.isEmpty {
            next = ""
        } else if toggling && current == brush {
            next = ""
        } else {
            next = brush
        }

        guard next != current else {
            return
        }
        mosaicDraft = mosaicDraft.setting(column: column, row: row, to: next)
        draftView.show(mosaicDraft)
        UISelectionFeedbackGenerator().selectionChanged()
        updateMosaicChrome()
        saveMosaicDraft()
    }

    // MARK: - Реакции

    @objc
    private func messageTapped(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: tableView)

        // Ряд открыт — любое нажатие мимо него закрывает.
        if reactionPicker != nil {
            dismissReactionPicker()
            return
        }

        guard let indexPath = tableView.indexPathForRow(at: point),
              let cell = tableView.cellForRow(at: indexPath) else {
            return
        }
        let message = viewModel.messages[indexPath.row]

        let picker = ReactionPickerView(current: message.myReaction)
        picker.onPick = { [weak self] emoji in
            self?.dismissReactionPicker()
            Task {
                await self?.viewModel.react(to: message.id, with: emoji)
            }
        }
        tableView.addSubview(picker)
        reactionPicker = picker

        // Над сообщением, с его стороны: своё — справа, чужое — слева.
        var constraints = [
            picker.bottomAnchor.constraint(equalTo: cell.topAnchor, constant: -Space.hair),
            picker.heightAnchor.constraint(equalToConstant: 44)
        ]
        if message.isFromMe {
            constraints.append(picker.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -Space.margin))
        } else {
            constraints.append(picker.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Space.margin))
        }
        NSLayoutConstraint.activate(constraints)

        picker.alpha = 0
        picker.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
        pickerAnimator?.stopAnimation(true)
        pickerAnimator = SpringAnimation.appear(duration: 0.35, damping: 0.8) {
            picker.alpha = 1
            picker.transform = .identity
        }
        pickerAnimator?.startAnimation()
    }

    private var pickerAnimator: UIViewPropertyAnimator?

    // MARK: - Голосовые

    /// Запись: одна на экран, состояние — в рекордере, панель — только лицо.
    private let voiceRecorder = VoiceRecorder()
    private let recordingBar = VoiceRecordingBar()

    /// Проигрывание — сервис приложения: голосовое играет и после ухода
    /// из чата, экран только показывает его состояние.
    private let voicePlayback = VoicePlaybackService.shared

    /// Тикер перекраски видимой ячейки во время проигрывания.
    private var playbackTimer: Timer?

    private func dismissReactionPicker() {
        guard let picker = reactionPicker else {
            return
        }
        reactionPicker = nil
        pickerAnimator?.stopAnimation(true)
        pickerAnimator = SpringAnimation.fadeOut(duration: 0.15) {
            picker.alpha = 0
        }
        pickerAnimator?.addCompletion { _ in
            picker.removeFromSuperview()
        }
        pickerAnimator?.startAnimation()
    }

    @objc
    private func sendTapped() {
        if isComposingMosaic {
            guard !mosaicDraft.isEmpty else {
                return
            }
            let mosaic = mosaicDraft
            let original = replyingTo
            Task {
                await viewModel.sendMosaic(mosaic, replyingTo: original)
            }
            cancelReply()
            mosaicDraft = Mosaic(columns: mosaic.columns, rows: mosaic.rows)
            saveMosaicDraft()
            setComposingMosaic(false)
            return
        }

        guard let text = textField.text, !text.isEmpty else {
            return
        }
        let original = replyingTo
        Task {
            await viewModel.sendMessage(text, replyingTo: original)
        }
        textField.text = ""
        if let address = viewModel.currentConversationPeer {
            UserSettings.setTextDraft(nil, for: address)
        }
        cancelReply()
    }

    @objc
    private func textFieldDidChange() {
        if awaitingCustomBrush {
            guard let last = textField.text?.last else {
                return
            }
            // Один знак — и обратно к палитре.
            textField.text = ""
            awaitingCustomBrush = false
            palette.setBrush(String(last))
            textField.inputView = palette
            textField.reloadInputViews()
            return
        }

        saveTextDraft()

        guard let text = textField.text, !text.isEmpty else {
            viewModel.stopTyping()
            return
        }

        viewModel.startTyping()
    }

    @objc
    private func appDidEnterBackground() {
        saveTextDraft()
        stopTypingAnimation()
    }

    @objc
    private func appWillEnterForeground() {
    }

    @objc
    private func backToDiscovery() {
        navigationController?.popViewController(animated: true)
    }

    // MARK: - Main Menu (UIMenu)

    private func createMainMenu() -> UIMenu {
        let navigationSection = UIMenu(title: "", options: .displayInline, children: [
            UIAction(
                title: String(localized: "Все чаты"),
                image: UIImage(systemName: "bubble.left.and.bubble.right")
            ) { [weak self] _ in
                self?.showConversationsList()
            },

            UIAction(
                title: String(localized: "Устройства поблизости"),
                image: UIImage(systemName: "antenna.radiowaves.left.and.right")
            ) { [weak self] _ in
                self?.showPeersList()
            },

            UIAction(
                title: String(localized: "Связи"),
                image: UIImage(systemName: "point.3.connected.trianglepath.dotted")
            ) { [weak self] _ in
                self?.showPeersNetwork()
            },

            UIAction(
                title: String(localized: "Моя стена"),
                image: UIImage(systemName: "scribble")
            ) { [weak self] _ in
                self?.showWall(of: nil)
            }
        ])

        var chatSection: UIMenu?
        if let address = viewModel.currentConversationPeer {
            let peerName = viewModel.currentConversationName ?? address
            var chatActions: [UIMenuElement] = [
                UIAction(
                    title: String(localized: "Стена '\(peerName)'"),
                    image: UIImage(systemName: "scribble.variable")
                ) { [weak self] _ in
                    self?.showWall(of: address)
                },

                UIAction(
                    title: String(localized: "Отключиться"),
                    image: UIImage(systemName: "link.badge.minus"),
                    attributes: .destructive
                ) { [weak self] _ in
                    self?.confirmDisconnect()
                },

                UIAction(
                    title: String(localized: "Очистить историю"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { [weak self] _ in
                    self?.confirmClearCurrentConversation()
                }
            ]

            if IncomingTranslationSupport.isAvailable {
                chatActions.insert(
                    UIAction(
                        title: String(localized: "Переводить входящие"),
                        image: UIImage(systemName: "character.bubble"),
                        state: viewModel.translation.isEnabled ? .on : .off
                    ) { [weak self] _ in
                        guard let self else {
                            return
                        }
                        self.viewModel.translation.setEnabled(!self.viewModel.translation.isEnabled)
                        self.updateUI()
                    },
                    at: 0
                )
            }

            chatSection = UIMenu(title: String(localized: "Чат с '\(peerName)'"), options: .displayInline, children: chatActions)
        }

        var children: [UIMenuElement] = [navigationSection]
        if let chatSection = chatSection {
            children.append(chatSection)
        }
        children.append(makeGeneralSection())

        return UIMenu(title: "", children: children)
    }

    /// Не про конкретный чат: поиск, диагностика и вся история разом.
    private func makeGeneralSection() -> UIMenu {
        UIMenu(title: "", options: .displayInline, children: [
            UIAction(
                title: String(localized: "Переписка в поиске iPhone"),
                image: UIImage(systemName: "magnifyingglass"),
                state: viewModel.showsInSearch ? .on : .off
            ) { [weak self] _ in
                guard let self else {
                    return
                }
                Task {
                    await self.viewModel.setShowsInSearch(!self.viewModel.showsInSearch)
                    self.updateMenu()
                }
            },

            UIAction(
                title: String(localized: "Поделиться диагностикой"),
                image: UIImage(systemName: "stethoscope")
            ) { [weak self] _ in
                self?.shareDiagnostics()
            },

            UIAction(
                title: String(localized: "Экспорт переписки"),
                image: UIImage(systemName: "lock.doc")
            ) { [weak self] _ in
                self?.startBackup(exporting: true)
            },

            UIAction(
                title: String(localized: "Импорт переписки"),
                image: UIImage(systemName: "lock.open.doc")
            ) { [weak self] _ in
                self?.startBackup(exporting: false)
            },

            UIAction(
                title: String(localized: "Очистить всю историю"),
                image: UIImage(systemName: "trash.fill"),
                attributes: .destructive
            ) { [weak self] _ in
                self?.confirmClearAllMessages()
            }
        ])
    }

    // MARK: - Menu Update

    private func updateMenu() {
        if let menuButton = navigationItem.rightBarButtonItems?.first {
            menuButton.menu = createMainMenu()
        }
    }

    // MARK: - History Menu

    // MARK: - Disconnect Confirmation

    private func confirmDisconnect() {
        guard let peerName = viewModel.currentConversationName
                ?? viewModel.currentConversationPeer else {
            return
        }

        let alert = UIAlertController(title: String(localized: "Отключиться?"),
                                      message: String(localized: "Вы будете отключены от '\(peerName)'. История сохранится."),
                                      preferredStyle: .alert)

        let disconnectAction = UIAlertAction(title: String(localized: "Отключиться"),
                                             style: .destructive) { [weak self] _ in
            self?.viewModel.disconnectFromCurrentPeer()
            Logger.screens.info("Chat: disconnected from '\(peerName)'")
        }

        let cancelAction = UIAlertAction(title: String(localized: "Отмена"), style: .cancel)

        alert.addAction(disconnectAction)
        alert.addAction(cancelAction)

        present(alert, animated: true)
    }

    // MARK: - Clear Confirmations

    private func confirmClearCurrentConversation() {
        guard let peerName = viewModel.currentConversationName
                ?? viewModel.currentConversationPeer else {
            return
        }

        let alert = UIAlertController(title: String(localized: "Очистить чат?"),
                                      message: String(localized: "Вы действительно хотите очистить весь чат с \(peerName)?"),
                                      preferredStyle: .alert)

        let deleteAction = UIAlertAction(title: String(localized: "Очистить"),
                                         style: .destructive) { [weak self] _ in
            Task {
                do {
                    try await self?.viewModel.clearCurrentConversation()
                    await MainActor.run {
                        self?.updateUI()
                    }
                    Logger.screens.info("Chat: cleared conversation with '\(peerName)'")
                }
                catch {
                    Logger.screens.error("Chat: failed to clear: \(error)")
                    await MainActor.run {
                        self?.showError(String(localized: "Не удалось очистить историю"))
                    }
                }
            }
        }

        let cancelAction = UIAlertAction(title: String(localized: "Отмена"),
                                         style: .cancel)

        alert.addAction(deleteAction)
        alert.addAction(cancelAction)

        present(alert, animated: true)
    }

    private func confirmClearAllMessages() {
        let alert = UIAlertController(
            title: String(localized: "Очистить всю историю?"),
            message: String(localized: "Все сообщения со всеми устройствами будут удалены."),
            preferredStyle: .alert
        )

        let deleteAction = UIAlertAction(title: String(localized: "Удалить всё"), style: .destructive) { [weak self] _ in
            Task {
                do {
                    try await self?.viewModel.clearAllMessages()
                    await MainActor.run {
                        self?.updateUI()
                    }
                    Logger.screens.info("Chat: cleared all messages")
                } catch {
                    Logger.screens.error("Chat: failed to clear all: \(error)")
                    await MainActor.run {
                        self?.showError(String(localized: "Не удалось очистить историю"))
                    }
                }
            }
        }

        let cancelAction = UIAlertAction(title: String(localized: "Отмена"), style: .cancel)

        alert.addAction(deleteAction)
        alert.addAction(cancelAction)

        present(alert, animated: true)
    }

    // MARK: - Helpers

    private func scrollToBottom(animated: Bool) {
        guard !viewModel.messages.isEmpty else {
            return
        }
        let idx = IndexPath(row: viewModel.messages.count - 1, section: 0)
        tableView.scrollToRow(at: idx, at: .bottom, animated: animated)
    }

    /// Старые сообщения добавились сверху: сдвигаем содержимое на ту же
    /// высоту, чтобы человек остался читать ту же строку, а не прыгнул вниз.
    private func preserveHistoryPosition(oldContentSize: CGSize, oldOffset: CGPoint) {
        tableView.layoutIfNeeded()
        let addedHeight = tableView.contentSize.height - oldContentSize.height
        guard addedHeight > 0 else {
            return
        }
        let offset = CGPoint(x: oldOffset.x, y: max(0, oldOffset.y + addedHeight))
        tableView.setContentOffset(offset, animated: false)
    }

    /// Прокрутка у верхнего края просит следующую страницу. Решение и
    /// защиту от повторов держит ViewModel: экран только сообщает, что
    /// человек дошёл до верха.
    private func maybeLoadOlderMessages() {
        guard view.window != nil,
              viewModel.hasMoreHistory,
              tableView.contentOffset.y < 400 else {
            return
        }
        Task { [weak self] in
            await self?.viewModel.loadOlderMessages()
        }
    }

    private func showError(_ message: String) {
        let alert = UIAlertController(
            title: String(localized: "Ошибка"),
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: - Routing

    @objc
    private func showPeersList() {
        let peersView = PeersListView(viewModel: viewModel)
        let hostingVC = UIHostingController(rootView: peersView)
        navigationController?.pushViewController(hostingVC, animated: true)
    }

    /// Стена: своя (`owner == nil`) или собеседника.
    /// Что сказать о собеседнике над заголовком. `nil` — говорить нечего.
    private func conversationNote() -> String? {
        guard let address = viewModel.currentConversationPeer,
              let name = viewModel.currentConversationName else {
            return nil
        }

        let recognition = viewModel.recognizer.recognize(address: address, name: name)
        return recognition.deservesAttention ? recognition.note : nil
    }

    /// Зачем под именем адрес и что с ним делать.
    ///
    /// Показывается только когда адрес на экране есть: вне чата и без связи
    /// строка про другое, и объяснять там нечего.
    @objc
    private func explainAddress() {
        guard let address = viewModel.currentConversationPeer,
              viewModel.isConversationEncrypted else {
            return
        }

        let alert = UIAlertController(
            title: Fingerprint.display(address),
            message: String(localized: "Переписка зашифрована между вашими устройствами: сервер её переносит, но прочитать не может.")
                   + "\n\n" + Fingerprint.howToCheck,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Скопировать"), style: .default) { _ in
            UIPasteboard.general.string = Fingerprint.display(address)
        })
        alert.addAction(UIAlertAction(title: String(localized: "Понятно"), style: .cancel))
        present(alert, animated: true)
    }

    /// `owner` — адрес владельца стены, `nil` для своей.
    private func showWall(of owner: String?) {
        guard let transport = viewModel.multipeerService else {
            return
        }

        let wall = WallView(
            viewModel: WallViewModel(owner: owner, transport: transport),
            ownAddress: transport.myAddress
        )
        navigationController?.pushViewController(UIHostingController(rootView: wall),
                                                 animated: true)
    }

    /// Общая картина: кто на связи, кто рядом, с кем связь потеряна.
    /// В отличие от «Устройств поблизости», сгруппировано по состоянию.
    @objc
    private func showPeersNetwork() {
        let networkView = PeersNetworkView(
            viewModel: viewModel,
            onOpenChat: { [weak self] in
                self?.navigationController?.popViewController(animated: true)
            },
            onNewScan: { [weak self] in
                self?.navigationController?.popToRootViewController(animated: true)
            }
        )
        let hostingVC = UIHostingController(rootView: networkView)
        navigationController?.pushViewController(hostingVC, animated: true)
    }

    @objc
    private func showDigest() {
        let key = viewModel.missedMessages.map(\.id)
        if digestStore == nil || digestKey != key {
            digestStore = DigestStore(
                messages: viewModel.missedMessages,
                peerName: viewModel.currentConversationName ?? String(localized: "собеседник"),
                digester: viewModel.digester
            )
            digestKey = key
        }
        guard let digestStore else {
            return
        }
        digestStore.send(.syncAnswered(viewModel.answeredMessageIDs))

        let digestView = DigestView(
            store: digestStore,
            onReply: { [weak self] reply, messageID in
                self?.draftReply(reply, to: messageID)
            },
            onShowMessage: { [weak self] id in
                self?.scrollToMessage(id)
            }
        )
        let hostingVC = UIHostingController(rootView: digestView)
        if let sheet = hostingVC.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(hostingVC, animated: true)
    }

    /// Сколько вопросов пересказа ещё ждут ответа — числом на кнопке.
    /// Ответил на один — видно, что остались другие и где их взять.
    private func refreshDigestBadge() {
        guard #available(iOS 26.0, *), let digestButton else {
            return
        }
        guard let digestStore else {
            digestButton.badge = nil
            return
        }
        digestStore.send(.syncAnswered(viewModel.answeredMessageIDs))
        let count = digestStore.state.unansweredCount
        digestButton.badge = count > 0 ? .count(count) : nil
    }

    /// Готовый ответ из пересказа — в поле ввода, с клавиатурой и ссылкой
    /// на сообщение с вопросом: поправить и отправить, как обычный ответ.
    private func draftReply(_ reply: String, to messageID: UUID?) {
        if isComposingMosaic {
            setComposingMosaic(false)
        }
        if let messageID, let original = viewModel.messages.first(where: { $0.id == messageID }) {
            startReply(to: original)
        }
        textField.text = reply
        textFieldDidChange()
        textField.becomeFirstResponder()
    }

    // MARK: - Ответ на сообщение

    private func startReply(to message: Message) {
        replyingTo = message
        let quote = MessageReply(quoting: message)
        let author = message.isFromMe
            ? String(localized: "Вы")
            : (viewModel.currentConversationName ?? message.senderName ?? String(localized: "Собеседник"))
        replyBar.show(author: author,
                      preview: quote.preview,
                      isFromMe: message.isFromMe)
        setReplyBarVisible(true)
        if !isComposingMosaic {
            textField.becomeFirstResponder()
        }
    }

    private func cancelReply() {
        guard replyingTo != nil else {
            return
        }
        replyingTo = nil
        setReplyBarVisible(false)
    }

    private func setReplyBarVisible(_ visible: Bool) {
        replyBarHeight.constant = visible ? ReplyBar.height : 0
        UIView.animate(withDuration: 0.2) {
            self.view.layoutIfNeeded()
        }
    }

    /// Показать сообщение в ленте и мигнуть им.
    private func scrollToMessage(_ id: UUID) {
        guard let row = viewModel.messages.firstIndex(where: { $0.id == id }) else {
            // Оригинала нет — историю очистили. Цитата осталась, а
            // показать нечего.
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        let indexPath = IndexPath(row: row, section: 0)
        tableView.scrollToRow(at: indexPath, at: .middle, animated: true)
        // Ячейка может появиться только после прокрутки.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            (self?.tableView.cellForRow(at: indexPath) as? MessageCell)?.flash()
        }
    }

    // MARK: - Закреп

    /// Плашка показывает пин открытой переписки. Высота нулевая, когда
    /// пина нет: лента сжимается самой вёрсткой.
    private func updatePinnedBanner() {
        guard let pinned = viewModel.pinnedMessage else {
            pinnedBannerHeight.constant = 0
            return
        }
        let author = pinned.isFromMe
            ? String(localized: "Вы")
            : pinned.senderName ?? String(localized: "Собеседник")
        pinnedBanner.configure(with: pinned, author: author)
        pinnedBannerHeight.constant = PinnedMessageBanner.height
    }

    /// Прыжок к закреплённому оригиналу. Он может быть старше показанной
    /// страницы: дочитываем ленту вверх, пока не найдём или пока история
    /// не кончилась.
    private func jumpToPinned() {
        guard let id = viewModel.pinnedMessage?.id else {
            return
        }
        Task { [weak self] in
            guard let self else {
                return
            }
            while !self.viewModel.messages.contains(where: { $0.id == id }),
                  self.viewModel.hasMoreHistory {
                await self.viewModel.loadOlderMessages()
            }
            self.scrollToMessage(id)
        }
    }

    @objc
    private func showConversationsList() {
        let conversationsView = ConversationsListView(viewModel: viewModel)
        let hostingVC = UIHostingController(rootView: conversationsView)
        navigationController?.pushViewController(hostingVC, animated: true)
    }

    // MARK: - Typing Animation

    private func startTypingAnimation(peerName: String) {
        stopTypingAnimation()

        typingLabel.isHidden = false
        typingDots = 0

        // Serious/critical — таймер на 0,5 с будил бы телефон впустую:
        // показываем троеточие статичным текстом, пока не остынет.
        guard EnergyPolicy.allowsAmbientAnimation(
            ProcessInfo.processInfo.thermalState
        ) else {
            typingLabel.text = String(localized: "\(peerName) печатает") + "…"
            return
        }

        typingAnimationTimer = Timer.scheduledTimer(withTimeInterval: 0.5,
                                                    repeats: true) { [weak self] _ in
            // Timer со scheduledTimer всегда стреляет на главном run loop,
            // но замыкание для компилятора — @Sendable и nonisolated.
            // assumeIsolated фиксирует факт, который мы и так знаем.
            MainActor.assumeIsolated {
                guard let self = self else {
                    return
                }

                self.typingDots = (self.typingDots % 3) + 1
                let dots = String(repeating: ".", count: self.typingDots)
                self.typingLabel.text = String(localized: "\(peerName) печатает") + dots
            }
        }

        typingLabel.text = String(localized: "\(peerName) печатает") + "."
    }

    private func stopTypingAnimation() {
        typingAnimationTimer?.invalidate()
        typingAnimationTimer = nil
        typingLabel.isHidden = true
    }

    deinit {
        Logger.lifecycle.debug("ChatViewController deinit")
        NotificationCenter.default.removeObserver(self)
    }
}

// MARK: - UITableViewDataSource

extension ChatViewController: UITableViewDataSource {

    func tableView(_ tableView: UITableView,
                   numberOfRowsInSection section: Int) -> Int {
        viewModel.messages.count
    }

    func tableView(_ tableView: UITableView,
                   cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: MessageCell.reuseID,
            for: indexPath
        ) as? MessageCell else {
            return UITableViewCell()
        }
        let message = viewModel.messages[indexPath.row]
        cell.mosaicCache = mosaicCache
        let translation = message.isFromMe ? nil : viewModel.translation.translation(for: message.id)
        cell.configure(with: message,
                       quote: viewModel.quote(for: message),
                       translation: translation,
                       showsOriginal: showsOriginalTranslation)
        cell.onToggleTranslation = { [weak self] in
            self?.toggleTranslationDisplay()
        }
        if let id = message.replyTo?.id {
            cell.onQuoteTap = { [weak self] in
                self?.scrollToMessage(id)
            }
        }
        cell.onRetry = { [weak self] in
            Task {
                await self?.viewModel.resend(message.id)
            }
        }
        cell.onSwipeToReply = { [weak self] in
            self?.startReply(to: message)
        }
        cell.onPlayToggle = { [weak self] in
            self?.toggleVoicePlayback(message)
        }
        if let voice = message.voice, voicePlayback.playingMessageID == message.id {
            cell.setVoicePlayback(playing: voicePlayback.isPlaying,
                                  progress: voicePlayback.isPlaying ? voicePlayback.progress : 0)
        }
        return cell
    }
}

// MARK: - UITableViewDataSourcePrefetching

extension ChatViewController: UITableViewDataSourcePrefetching {

    /// Готовим изображения мозаик до того, как ячейка попросит их на
    /// главном потоке. Кэш общий с `MessageCell`, поэтому prefetch — это не
    /// отдельная отрисовка, а досрочное выполнение той же работы.
    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard viewModel.messages.indices.contains(indexPath.row) else {
                continue
            }

            if let mosaic = viewModel.messages[indexPath.row].mosaic,
               mosaicCache.image(for: mosaic) == nil,
               prefetchTasks[indexPath] == nil {
                prefetchTasks[indexPath] = Task { [weak self] in
                    await self?.mosaicCache.prepare(mosaic)
                    self?.prefetchTasks[indexPath] = nil
                }
            }
        }
    }

    /// Строки ушли с экрана раньше, чем дошла очередь: работу над ними
    /// больше не ждёт никто.
    func tableView(_ tableView: UITableView, cancelPrefetchingForRowsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchTasks[indexPath]?.cancel()
            prefetchTasks[indexPath] = nil
        }
    }
}

// MARK: - UITableViewDelegate

extension ChatViewController: UITableViewDelegate {

    // Свайп сообщения для ответа — интерактивный жест на самой ячейке
    // (`MessageCell`): тянем сообщение, индикатор подтягивается, от порога
    // открывается цитата. Системный trailing-swipe убран: два разных
    // «свайпа влево» на одном ряду конфликтуют, а интерактивный честнее
    // передаёт намерение — жест видно до отпускания.

    /// Меню сообщения: ответ, закреп, а у мозаики — её картинные действия.
    ///
    /// У текста выделение и копирование штатные, прямо в ленте, а
    /// «повторить» — нажатием на подпись «не отправлено».
    func tableView(_ tableView: UITableView,
                   contextMenuConfigurationForRowAt indexPath: IndexPath,
                   point: CGPoint) -> UIContextMenuConfiguration? {
        let message = viewModel.messages[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var actions: [UIAction] = []

            actions.append(UIAction(title: String(localized: "Ответить"),
                                    image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in
                self?.startReply(to: message)
            })

            if message.pinnedAt != nil {
                actions.append(UIAction(title: String(localized: "Открепить"),
                                        image: UIImage(systemName: "pin.slash")) { _ in
                    Task {
                        await self?.viewModel.togglePin(message)
                    }
                })
            } else {
                actions.append(UIAction(title: String(localized: "Закрепить"),
                                        image: UIImage(systemName: "pin")) { _ in
                    Task {
                        await self?.viewModel.togglePin(message)
                    }
                })
            }

            if message.isFromMe && message.status == .failed {
                actions.append(UIAction(title: String(localized: "Отправить снова"),
                                        image: UIImage(systemName: "arrow.clockwise")) { _ in
                    Task {
                        await self?.viewModel.resend(message.id)
                    }
                })
            }

            // Мозаичные действия — только у мозаики.
            if message.mosaic != nil {
                // Наружу — картинкой: сетку в другом мессенджере не повторить,
                // а картинку — можно.
                actions.append(UIAction(title: String(localized: "Поделиться картинкой"),
                                        image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    self?.share(mosaic: message.mosaic)
                })

                actions.append(UIAction(title: String(localized: "Сохранить картинку"),
                                        image: UIImage(systemName: "arrow.down.to.line")) { _ in
                    self?.saveToPhotos(mosaic: message.mosaic)
                })

                // Своя мозаика пригодится ещё раз: как основа или чтобы
                // послать другому.
                actions.append(UIAction(title: String(localized: "Сохранить мозаику"),
                                        image: UIImage(systemName: "square.grid.2x2")) { _ in
                    guard let mosaic = message.mosaic else { return }
                    UserSettings.saveMosaicTemplate(mosaic)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                })

                // В чужом мессенджере ровно не встанет, но это лучшее, что там
                // возможно текстом.
                actions.append(UIAction(title: String(localized: "Скопировать как текст"),
                                        image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = message.text
                })
            }

            return UIMenu(children: actions)
        }
    }
}

extension ChatViewController {

    /// Журнал и отчёты MetricKit — человеку, который поможет разобраться.
    /// Чтение журнала занимает заметное время, поэтому не на главном потоке.
    private func shareDiagnostics() {
        Task { [weak self] in
            let files = await Task.detached { DiagnosticsExport.files() }.value
            guard let self, !files.isEmpty else {
                return
            }
            let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = view
            present(sheet, animated: true)
        }
    }

    private func share(mosaic: Mosaic?) {
        guard let mosaic, !mosaic.isEmpty else {
            return
        }
        let image = MosaicImageRenderer.render(mosaic)
        let sheet = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        present(sheet, animated: true)
    }

    /// В фотоплёнку. Отдельно от «поделиться»: сохранить себе — не то же
    /// самое, что отправить кому-то, и через лист это лишние два нажатия.
    private func saveToPhotos(mosaic: Mosaic?) {
        guard let mosaic, !mosaic.isEmpty else {
            return
        }
        let image = MosaicImageRenderer.render(mosaic)
        UIImageWriteToSavedPhotosAlbum(image, self,
                                       #selector(imageSaved(_:error:contextInfo:)), nil)
    }

    @objc
    private func imageSaved(_ image: UIImage, error: Error?, contextInfo: UnsafeRawPointer?) {
        guard error == nil else {
            // Разрешения нет — сказать об этом и показать, где его дать.
            let alert = UIAlertController(
                title: String(localized: "Не сохранилось"),
                message: String(localized: "echos нужен доступ к фото, чтобы сохранить картинку. Его можно дать в настройках телефона."),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "Настройки"), style: .default) { _ in
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            })
            alert.addAction(UIAlertAction(title: String(localized: "Ладно"), style: .cancel))
            present(alert, animated: true)
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

// MARK: - UIGestureRecognizerDelegate

extension ChatViewController: UIGestureRecognizerDelegate {

    /// У текста свои распознаватели, и без этого они выигрывают у нашего:
    /// нажатие на текст до ряда реакций не доходило.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    /// Нажатие на ссылку — ссылке, на подпись «повторить» — ей, на сам
    /// ряд реакций — ему. Остальное — ряд реакций.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view = touch.view else {
            return true
        }
        if let picker = reactionPicker, view.isDescendant(of: picker) {
            return false
        }
        // Цитата — переход к оригиналу, а не реакция на ответ.
        if sequence(first: view, next: \.superview).contains(where: { $0 is QuoteView }) {
            return false
        }
        if view is UIControl {
            return false
        }
        if let textView = view as? UITextView {
            let point = touch.location(in: textView)
            if let position = textView.closestPosition(to: point),
               let range = textView.tokenizer.rangeEnclosingPosition(position, with: .character, inDirection: .layout(.left)),
               textView.textStyling(at: range.start, in: .forward)?[.link] != nil {
                return false
            }
        }
        if view.isUserInteractionEnabled, view is UILabel {
            // Подпись «повторить» — у неё свой обработчик.
            return false
        }
        return true
    }
}

// MARK: - UITextFieldDelegate

extension ChatViewController: UITextFieldDelegate {

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        // Пока ждём кисть с клавиатуры, Return — просто вернуться к палитре.
        if awaitingCustomBrush {
            awaitingCustomBrush = false
            textField.inputView = palette
            textField.reloadInputViews()
            return true
        }
        sendTapped()
        return true
    }
}

// MARK: - MosaicPaletteDelegate

extension ChatViewController: MosaicPaletteDelegate {

    func palette(_ palette: MosaicPaletteView, didPickBrush brush: String) {
        // Кисть сменилась — черновик тот же, перерисовывать нечего.
    }

    func palette(_ palette: MosaicPaletteView, didPickSide side: Int) {
        // Нарисованное переносится, насколько влезает: сменить размер на
        // ходу и потерять всё — обидно.
        var resized = Mosaic(columns: side, rows: side)
        for row in 0..<min(side, mosaicDraft.rows) {
            for column in 0..<min(side, mosaicDraft.columns) {
                resized = resized.setting(column: column, row: row, to: mosaicDraft[column, row])
            }
        }
        mosaicDraft = resized
        draftView.show(mosaicDraft)
        updateMosaicChrome()
        saveMosaicDraft()
    }

    func paletteDidAskToFill(_ palette: MosaicPaletteView) {
        let brush = palette.brush
        guard !brush.isEmpty else {
            return
        }
        for row in 0..<mosaicDraft.rows {
            for column in 0..<mosaicDraft.columns where mosaicDraft[column, row].isEmpty {
                mosaicDraft = mosaicDraft.setting(column: column, row: row, to: brush)
            }
        }
        draftView.show(mosaicDraft)
        UISelectionFeedbackGenerator().selectionChanged()
        updateMosaicChrome()
        saveMosaicDraft()
    }

    func paletteDidAskToClear(_ palette: MosaicPaletteView) {
        mosaicDraft = Mosaic(columns: mosaicDraft.columns, rows: mosaicDraft.rows)
        draftView.show(mosaicDraft)
        updateMosaicChrome()
        saveMosaicDraft()
    }

    /// Настоящая клавиатура на один знак: палитра уходит, набранное
    /// становится кистью, палитра возвращается.
    func paletteDidAskForKeyboard(_ palette: MosaicPaletteView) {
        awaitingCustomBrush = true
        textField.text = ""
        textField.inputView = nil
        textField.reloadInputViews()
    }

    // MARK: - Сохранённые мозаики

    func paletteDidAskToSaveTemplate(_ palette: MosaicPaletteView) {
        guard !mosaicDraft.isEmpty else {
            return
        }
        UserSettings.saveMosaicTemplate(mosaicDraft)
        // Показываем, куда она легла: иначе непонятно, сохранилось ли.
        palette.showTemplates()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    /// Взяли сохранённую за основу: она становится черновиком целиком,
    /// вместе с размером.
    func palette(_ palette: MosaicPaletteView, didPickTemplate mosaic: Mosaic) {
        mosaicDraft = mosaic
        palette.showSide(mosaic.columns)
        draftView.show(mosaicDraft)
        draftView.isHidden = false
        updateMosaicChrome()
        saveMosaicDraft()
        draftVisibilityChanged()
    }

    func palette(_ palette: MosaicPaletteView, didAskToDelete mosaic: Mosaic) {
        UserSettings.deleteMosaicTemplate(mosaic)
        palette.reloadTemplates()
    }

    // MARK: - Картинка

    func paletteDidAskToSaveImage(_ palette: MosaicPaletteView) {
        saveToPhotos(mosaic: mosaicDraft)
    }

    func paletteDidAskToShare(_ palette: MosaicPaletteView) {
        share(mosaic: mosaicDraft)
    }
}

// MARK: - PeerConnectionApproving

extension ChatViewController: PeerConnectionApproving {

    func shouldAcceptConnection(from peerName: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else {
                    continuation.resume(returning: false)
                    return
                }

                guard self.isViewLoaded && self.view.window != nil else {
                    Logger.screens.info("Chat: not in hierarchy, auto-accepting invite")
                    continuation.resume(returning: true)
                    return
                }

                let alert = UIAlertController(title: String(localized: "Новое подключение"),
                                              message: String(localized: "\(peerName) хочет подключиться к вам. Разрешить?"),
                                              preferredStyle: .alert)

                let acceptAction = UIAlertAction(title: String(localized: "Принять"), style: .default) { _ in
                    continuation.resume(returning: true)
                }

                let declineAction = UIAlertAction(title: String(localized: "Отклонить"), style: .default) { _ in
                    continuation.resume(returning: false)
                }

                alert.addAction(acceptAction)
                alert.addAction(declineAction)
                alert.preferredAction = acceptAction

                self.present(alert, animated: true)
            }
        }
    }
}

// MARK: - Голосовые

extension ChatViewController {

    @objc
    fileprivate func recordVoice() {
        textField.resignFirstResponder()
        guard voiceRecorder.state == .idle else {
            recordingBar.isHidden = false
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.voiceRecorder.start()
                self.recordingBar.isHidden = false
            } catch VoiceRecorderError.permissionDenied {
                self.showError(String(localized: "Нет доступа к микрофону. Разрешение — в Настройки → echos."))
            } catch {
                self.showError(String(localized: "Микрофон сейчас не записывает. Возможно, его заняло другое приложение."))
            }
        }
    }

    /// Завершить запись: отправить, если просили, а короткое — просто
    /// выбросить: сообщение из случайного щелчка никому не нужно.
    fileprivate func finishVoiceRecording(send: Bool) {
        if send {
            do {
                let voice = try voiceRecorder.finish()
                Task { await viewModel.sendVoice(voice) }
            } catch VoiceRecorderError.tooShort {
                // Меньше секунды — не сообщение.
            } catch {
                showError(String(localized: "Запись не получилась. Попробуйте ещё раз."))
            }
        } else {
            voiceRecorder.cancel()
        }
        recordingBar.isHidden = true
    }

    /// Кнопка у голосового в ленте. Сервис один на приложение: новый тап
    /// останавливает прежнее, повторный — пауза и продолжение. Играет и
    /// после ухода из чата — экран лишь перекрашивает ячейку.
    fileprivate func toggleVoicePlayback(_ message: Message) {
        guard message.voice != nil else {
            return
        }

        let wasPlayingThis = voicePlayback.playingMessageID == message.id && voicePlayback.isPlaying
        voicePlayback.toggle(message, peerName: viewModel.currentConversationName)

        if voicePlayback.isPlaying {
            startPlaybackTicker()
        } else if wasPlayingThis {
            playbackTimer?.invalidate()
            playbackTimer = nil
        }
        updateVoicePlaybackUI()
    }

    private func startPlaybackTicker() {
        playbackTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateVoicePlaybackUI()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }

    /// Прогресс — только у видимой ячейки: ленту не перегружаем ради
    /// перекраски полоски.
    private func updateVoicePlaybackUI() {
        guard let playingID = voicePlayback.playingMessageID,
              let index = viewModel.messages.firstIndex(where: { $0.id == playingID }),
              let cell = tableView.cellForRow(at: IndexPath(row: index, section: 0)) as? MessageCell else {
            return
        }
        if !voicePlayback.isPlaying && voicePlayback.progress >= 1 {
            playbackTimer?.invalidate()
            playbackTimer = nil
        }
        cell.setVoicePlayback(playing: voicePlayback.isPlaying,
                              progress: voicePlayback.isPlaying ? voicePlayback.progress : 0)
    }
}

extension ChatViewController: VoiceRecordingBarDelegate {

    func recordingBarDidAskToSend(_ bar: VoiceRecordingBar) {
        finishVoiceRecording(send: true)
    }

    func recordingBarDidAskToCancel(_ bar: VoiceRecordingBar) {
        finishVoiceRecording(send: false)
    }

    func recordingBarDidTogglePause(_ bar: VoiceRecordingBar) {
        if voiceRecorder.state == .recording {
            voiceRecorder.pause()
        } else if voiceRecorder.state == .paused {
            voiceRecorder.resume()
        }
    }

    func recordingBarElapsedTime(_ bar: VoiceRecordingBar) -> TimeInterval {
        voiceRecorder.elapsed
    }

    func recordingBarLevel(_ bar: VoiceRecordingBar) -> Float {
        voiceRecorder.level()
    }

    func recordingBarIsRecording(_ bar: VoiceRecordingBar) -> Bool {
        voiceRecorder.state == .recording
    }
}

// MARK: - Резервная копия

extension ChatViewController {

    /// Один вход на оба направления: пикер и пароль — это `ConversationBackupFlow`,
    /// экран только отдаёт хранилище и держит поток до конца диалога.
    private func startBackup(exporting: Bool) {
        guard let store = viewModel.messageStore else {
            return
        }

        let flow = ConversationBackupFlow(presenter: self, store: store)
        flow.onFinish = { [weak self] in
            self?.backupFlow = nil
        }
        flow.onImported = { [weak self] in
            guard let self, let address = self.viewModel.currentConversationPeer else {
                return
            }
            Task {
                await self.viewModel.switchToConversation(
                    with: address,
                    named: self.viewModel.currentConversationName
                )
            }
        }
        backupFlow = flow

        if exporting {
            flow.startExport()
        } else {
            flow.startImport()
        }
    }
}

// MARK: - Перевод входящих

extension ChatViewController {

    /// «Перевод/оригинал» — на всю ленту, а не на один пузырь: человек
    /// сравнивает смысл целиком, а не щёлкает по каждой строке.
    private func toggleTranslationDisplay() {
        showsOriginalTranslation.toggle()
        tableView.reloadData()
    }

    /// Языков нет — показываем системный запрос на скачивание. Как только
    /// сервис выходит из `needsDownload`, экран закрываем: продолжит он сам.
    private func updateTranslationDownload() {
        if case let .needsDownload(source, target) = viewModel.translation.phase {
            guard translationDownload == nil,
                  presentedViewController == nil else {
                return
            }
            let sheet = TranslationDownloadSheet(
                source: source,
                target: target,
                onReady: { [weak self] in
                    self?.viewModel.translation.downloadFinished()
                },
                onCancel: { [weak self] in
                    self?.viewModel.translation.setEnabled(false)
                }
            )
            let controller = UIHostingController(rootView: sheet)
            controller.modalPresentationStyle = .pageSheet
            if let presentation = controller.sheetPresentationController {
                presentation.detents = [.medium()]
                presentation.prefersGrabberVisible = true
            }
            translationDownload = controller
            present(controller, animated: true)
            return
        }

        if let controller = translationDownload {
            translationDownload = nil
            controller.dismiss(animated: true)
        }

        if case let .failed(message) = viewModel.translation.phase,
           shownTranslationFailure != message {
            shownTranslationFailure = message
            showTranslationError(message)
        }
    }

    /// Ошибка перевода: в отличие от общей, предлагает сразу повторить —
    /// чаще всего это отвалившаяся сеть, а не поломка.
    private func showTranslationError(_ message: String) {
        let alert = UIAlertController(
            title: String(localized: "Ошибка"),
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Повторить"), style: .default) { [weak self] _ in
            self?.shownTranslationFailure = nil
            self?.viewModel.translation.retry()
        })
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }
}

// MARK: - UIScrollViewDelegate

extension ChatViewController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === tableView else {
            return
        }
        maybeLoadOlderMessages()
    }
}
