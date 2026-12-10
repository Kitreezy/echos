//
//  MessageCell.swift
//  echos
//
//  Created by Artem Rodionov on 17.02.2026.
//

import UIKit

/// Сообщение без пузыря.
///
/// Было: скруглённый контейнер с заливкой, цветная полоса слева, время и
/// статус капсом внутри — «SENT», «RECEIVED». Стало: текст и время под ним.
///
/// Кто написал, видно по цвету и стороне: своё золотом справа, чужое лиловым
/// слева. Подпись «RECEIVED» под входящим сообщением не сообщала ничего —
/// раз оно на экране, значит получено. Статус остался только у своих и только
/// пока он что-то значит: отправляется или не ушло.
final class MessageCell: UITableViewCell {

    static let reuseID = "MessageCell"

    // MARK: - UI

    private let senderNameLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.micro
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isHidden = true
        return label
    }()

    /// Текст — в `UITextView`, а не в `UILabel`: так его можно выделить
    /// прямо в ленте и скопировать штатным меню, а ссылки в нём живые.
    /// Не редактируется, не прокручивается, размер задаёт содержимое.
    private let messageLabel: UITextView = {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.font = Typography.body
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = [.link]
        view.linkTextAttributes = [
            .foregroundColor: UIColor.action,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        view.tintColor = .own
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    /// Что делать по нажатию на «не отправлено». `nil` — нажимать нечего.
    var onRetry: (() -> Void)?

    /// Перевод/оригинал под входящим текстом. Кнопка — часть содержимого,
    /// а не отдельный ряд: так она не отрывается от пузыря при крупном
    /// тексте и не ломает высоту ячейки.
    private let translationButton: UIButton = {
        var configuration = UIButton.Configuration.plain()
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .action
        configuration.scalesTitle(with: { Typography.micro })
        let button = UIButton(configuration: configuration)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isHidden = true
        return button
    }()

    /// Нажали «перевод/оригинал» — экран переключает показ.
    var onToggleTranslation: (() -> Void)?

    /// Нажатие на цитату — показать оригинал.
    var onQuoteTap: (() -> Void)?

    /// Цитата оригинала, если сообщение — ответ.
    private let quoteView: QuoteView = {
        let view = QuoteView()
        view.isHidden = true
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    /// Интерактивный свайп для ответа: сам — в `SwipeReplyController`,
    /// ячейка только передаёт направление и срабатывание.
    private var swipeReply: SwipeReplyController?

    /// Срабатывание свайпа — контроллер открывает цитату над полем ввода.
    var onSwipeToReply: (() -> Void)?



    /// Мозаика — вместо текста, когда сообщение ею и является. В ленте это
    /// уже отрисованная картинка: сетка из UILabel внутри dequeue была
    /// основной работой ячейки на длинной переписке.
    private let mosaicImageView: UIImageView = {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isAccessibilityElement = true
        view.isHidden = true
        return view
    }()

    /// Откуда брать отрисованные мозаики. Контроллер чата присваивает общий
    /// на граф экземпляр; дефолт — синглтон, чтобы ячейка не падала вне
    /// чата (превью, будущие экраны).
    var mosaicCache: MosaicChatImageCache = .shared

    /// Фото из сообщения. Размеры задаются по пикселям вложения, но не
    /// больше 240×320: портрет на весь экран вытесняет переписку.
    private let imageMessageView: UIImageView = {
        let view = UIImageView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.layer.cornerRadius = 12
        view.layer.cornerCurve = .continuous
        view.isAccessibilityElement = true
        view.accessibilityLabel = String(localized: "изображение")
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = true
        return view
    }()

    private lazy var imageMessageWidth = imageMessageView.widthAnchor.constraint(equalToConstant: 0)
    private lazy var imageMessageHeight = imageMessageView.heightAnchor.constraint(equalToConstant: 0)

    /// Текст или мозаика — что-то одно; скрытое в стеке не занимает места.
    private let body: UIStackView = {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()

    /// Голосовое: волна и кнопка. Проигрыванием владеет контроллер.
    private let voiceView = VoiceMessageView()

    /// Нажали кнопку у голосового — контроллер решает, играть или стоять.
    var onPlayToggle: (() -> Void)?

    /// Состояние проигрывания приезжает с контроллера: у ячейки нет плеера.
    func setVoicePlayback(playing: Bool, progress: CGFloat) {
        voiceView.setPlaying(playing, progress: progress)
    }

    private let footnoteLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.micro
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .inkMuted
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    /// Реакции под сообщением: сначала собеседника, потом своя. Пусто —
    /// метки нет и места она не занимает.
    private let reactionsLabel: UILabel = {
        let label = UILabel()
        label.font = Typography.scaled(.systemFont(ofSize: 15), as: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.backgroundColor = .surfaceRaised
        label.layer.cornerRadius = 11
        label.layer.masksToBounds = true
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private lazy var reactionsGap = footnoteLabel.topAnchor.constraint(equalTo: reactionsLabel.bottomAnchor,
                                                                        constant: Space.tight)
    private lazy var noReactionsGap = footnoteLabel.topAnchor.constraint(equalTo: body.bottomAnchor,
                                                                          constant: Space.tight)

    /// Подпись нажимается только у неотправленного — там она и есть кнопка.
    private lazy var retryTap = UITapGestureRecognizer(target: self, action: #selector(retryTapped))

    private let column = UIView()

    private var columnLeading: NSLayoutConstraint?
    private var columnTrailing: NSLayoutConstraint?

    // MARK: - Init

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupLayout()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layout

    private func setupLayout() {
        backgroundColor = .clear
        selectionStyle = .none

        column.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(column)
        column.addSubview(senderNameLabel)
        column.addSubview(body)
        column.addSubview(reactionsLabel)
        column.addSubview(footnoteLabel)
        footnoteLabel.addGestureRecognizer(retryTap)
        body.addArrangedSubview(quoteView)
        body.setCustomSpacing(Space.tight, after: quoteView)
        body.addArrangedSubview(imageMessageView)
        body.setCustomSpacing(Space.tight, after: imageMessageView)
        body.addArrangedSubview(messageLabel)
        body.addArrangedSubview(translationButton)
        body.setCustomSpacing(Space.hair, after: messageLabel)
        translationButton.addTarget(self, action: #selector(translationTapped), for: .touchUpInside)
        body.addArrangedSubview(mosaicImageView)
        body.addArrangedSubview(voiceView)
        voiceView.onPlayToggle = { [weak self] in
            self?.onPlayToggle?()
        }
        quoteView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(quoteTapped)))

        let swipe = SwipeReplyController(contentView: contentView, column: column)
        swipe.onTrigger = { [weak self] in
            self?.onSwipeToReply?()
        }
        swipeReply = swipe

        columnLeading = column.leadingAnchor.constraint(equalTo: contentView.leadingAnchor,
                                                        constant: Space.margin)
        columnTrailing = column.trailingAnchor.constraint(equalTo: contentView.trailingAnchor,
                                                          constant: -Space.margin)

        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Space.tight),
            column.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Space.tight),
            column.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.8),

            senderNameLabel.topAnchor.constraint(equalTo: column.topAnchor),
            senderNameLabel.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            senderNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: column.trailingAnchor),

            body.topAnchor.constraint(equalTo: senderNameLabel.bottomAnchor, constant: Space.hair),
            body.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            messageLabel.widthAnchor.constraint(equalTo: body.widthAnchor),
            imageMessageView.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
            imageMessageView.heightAnchor.constraint(lessThanOrEqualToConstant: 320),
            imageMessageView.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor),

            reactionsLabel.topAnchor.constraint(equalTo: body.bottomAnchor, constant: Space.tight),
            reactionsLabel.heightAnchor.constraint(equalToConstant: 22),
            noReactionsGap,

            footnoteLabel.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            footnoteLabel.trailingAnchor.constraint(lessThanOrEqualTo: column.trailingAnchor),
            footnoteLabel.bottomAnchor.constraint(equalTo: column.bottomAnchor)
        ])
    }

    // MARK: - Configure

    func configure(with message: Message,
                   quote: ChatViewModel.Quote? = nil,
                   translation: String? = nil,
                   showsOriginal: Bool = true) {
        showReactions(of: message)
        translationButton.isHidden = true

        if let quote, let reply = message.replyTo {
            quoteView.show(author: quote.author, preview: quote.preview, isFromMe: reply.isFromMe)
            quoteView.isHidden = false
        } else {
            quoteView.isHidden = true
        }

        if let voice = message.voice {
            voiceView.show(duration: voice.duration, samples: voice.samples)
            voiceView.isHidden = false
            messageLabel.isHidden = true
            mosaicImageView.isHidden = true
            mosaicImageView.image = nil
            hideImageMessage()
        } else if let mosaic = message.mosaic {
            voiceView.isHidden = true
            // Prefetch обычно успевает первым. Если нет — рисуем один раз
            // синхронно, и следующая показанная копия возьмёт картинку из
            // кэша.
            if let cached = mosaicCache.image(for: mosaic) {
                mosaicImageView.image = cached
            } else {
                let rendered = MosaicChatImageRenderer.render(mosaic)
                mosaicCache.insert(rendered, for: mosaic)
                mosaicImageView.image = rendered
            }
            // VoiceOver видит мозаику одним элементом, а не набором клеток:
            // рисунок из эмодзи на слух не складывается.
            mosaicImageView.accessibilityLabel = String(localized: "мозаика \(mosaic.columns) на \(mosaic.rows)")
            mosaicImageView.accessibilityValue = String(localized: "закрашено клеток: \(mosaic.cells.filter { !$0.isEmpty }.count)")
            mosaicImageView.isHidden = false
            messageLabel.isHidden = true
            hideImageMessage()
        } else if let image = message.image {
            voiceView.isHidden = true
            mosaicImageView.isHidden = true
            mosaicImageView.image = nil
            showImageMessage(image)
            // Подпись «фото» — техническая: она нужна старым сборкам и
            // поиску, а под самой картинкой читается как дубль.
            messageLabel.text = message.text
            messageLabel.isHidden = message.text == String(localized: "фото")
            if translation != nil {
                var configuration = translationButton.configuration
                configuration?.title = showsOriginal
                    ? String(localized: "Перевод")
                    : String(localized: "Оригинал")
                translationButton.configuration = configuration
                translationButton.accessibilityLabel = showsOriginal
                    ? String(localized: "Показать перевод")
                    : String(localized: "Показать оригинал")
                translationButton.isHidden = true
            }
        } else {
            let showsTranslation = translation != nil && !showsOriginal
            messageLabel.text = showsTranslation ? translation : message.text
            messageLabel.isHidden = false
            mosaicImageView.isHidden = true
            mosaicImageView.image = nil
            voiceView.isHidden = true
            hideImageMessage()
            if translation != nil {
                var configuration = translationButton.configuration
                configuration?.title = showsOriginal
                    ? String(localized: "Перевод")
                    : String(localized: "Оригинал")
                translationButton.configuration = configuration
                translationButton.accessibilityLabel = showsOriginal
                    ? String(localized: "Показать перевод")
                    : String(localized: "Показать оригинал")
                translationButton.isHidden = false
            }
        }

        let time = Self.timeFormatter.string(from: message.timestamp)

        swipeReply?.configure(direction: message.isFromMe ? -1 : 1)
        // VoiceOver не тянет пальцем: ему — явное действие, тем же каналом,
        // что раньше давал системный свайп.
        accessibilityCustomActions = [UIAccessibilityCustomAction(
            name: String(localized: "Ответить"),
            actionHandler: { [weak self] _ in
                self?.onSwipeToReply?()
                return true
            }
        )]

        if message.isFromMe {
            alignRight()
            messageLabel.textColor = .own
            senderNameLabel.isHidden = true
            footnoteLabel.text = footnote(time: time, status: message.status)
            footnoteLabel.textColor = message.status == .failed ? .lost : .inkMuted
            footnoteLabel.isUserInteractionEnabled = message.status == .failed
        } else {
            alignLeft()
            messageLabel.textColor = .other
            footnoteLabel.text = time
            footnoteLabel.textColor = .inkMuted
            footnoteLabel.isUserInteractionEnabled = false

            senderNameLabel.text = message.senderName
            senderNameLabel.isHidden = message.senderName == nil
        }
    }

    // MARK: - Image message

    private func showImageMessage(_ image: MessageImage) {
        guard let decoded = UIImage(data: image.data) else {
            hideImageMessage()
            return
        }
        imageMessageView.image = decoded
        imageMessageView.isHidden = false

        // Пиксели в точки не переводим: картинка из share уже ограничена
        // 1600 px, а на экране её всё равно режет потолок 240×320.
        let maxWidth: CGFloat = 240
        let maxHeight: CGFloat = 320
        let scale = min(1, maxWidth / CGFloat(image.width), maxHeight / CGFloat(image.height))
        imageMessageWidth.constant = max(1, CGFloat(image.width) * scale)
        imageMessageHeight.constant = max(1, CGFloat(image.height) * scale)
        imageMessageWidth.priority = UILayoutPriority(999)
        imageMessageHeight.priority = UILayoutPriority(999)
        imageMessageWidth.isActive = true
        imageMessageHeight.isActive = true
    }

    private func hideImageMessage() {
        imageMessageView.isHidden = true
        imageMessageView.image = nil
        imageMessageWidth.isActive = false
        imageMessageHeight.isActive = false
    }

    private var reactionsLeading: NSLayoutConstraint?
    private var reactionsTrailing: NSLayoutConstraint?

    private func showReactions(of message: Message) {
        let reactions = [message.peerReaction, message.myReaction].compactMap { $0 }
        reactionsLabel.isHidden = reactions.isEmpty
        reactionsLabel.text = reactions.isEmpty ? nil : " " + reactions.joined(separator: " ") + " "
        reactionsGap.isActive = !reactions.isEmpty
        noReactionsGap.isActive = reactions.isEmpty

        reactionsLeading?.isActive = false
        reactionsTrailing?.isActive = false
        if message.isFromMe {
            reactionsTrailing = reactionsLabel.trailingAnchor.constraint(equalTo: column.trailingAnchor)
            reactionsTrailing?.isActive = true
        } else {
            reactionsLeading = reactionsLabel.leadingAnchor.constraint(equalTo: column.leadingAnchor)
            reactionsLeading?.isActive = true
        }
    }

    /// Время говорит всегда, статус — только когда он новость.
    private func footnote(time: String, status: MessageStatus) -> String {
        switch status {
        case .sending:
            return String(localized: "\(time) · отправляется")

        case .sent:
            return time

        case .failed:
            return String(localized: "\(time) · не отправлено · повторить")
        }
    }

    @objc
    private func retryTapped() {
        onRetry?()
    }

    @objc
    private func quoteTapped() {
        onQuoteTap?()
    }

    @objc
    private func translationTapped() {
        onToggleTranslation?()
    }

    /// Мигнуть: «вот оно» — после перехода к оригиналу по цитате.
    func flash() {
        contentView.backgroundColor = .surfaceRaised
        UIView.animate(withDuration: 0.9, delay: 0.3, options: [.allowUserInteraction]) {
            self.contentView.backgroundColor = .clear
        }
    }

    private func alignLeft() {
        columnTrailing?.isActive = false
        columnLeading?.isActive = true
        messageLabel.textAlignment = .left
        footnoteLabel.textAlignment = .left
        body.alignment = .leading
    }

    private func alignRight() {
        columnLeading?.isActive = false
        columnTrailing?.isActive = true
        messageLabel.textAlignment = .right
        footnoteLabel.textAlignment = .right
        body.alignment = .trailing
    }

    // MARK: - Reuse

    override func prepareForReuse() {
        super.prepareForReuse()

        senderNameLabel.isHidden = true
        quoteView.isHidden = true
        mosaicImageView.image = nil
        hideImageMessage()
        translationButton.isHidden = true
        onQuoteTap = nil
        onToggleTranslation = nil
        onSwipeToReply = nil
        swipeReply?.reset()
        contentView.layer.removeAllAnimations()
        contentView.backgroundColor = .clear
        columnLeading?.isActive = false
        columnTrailing?.isActive = false
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}
