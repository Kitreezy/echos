//
//  PinnedMessageBanner.swift
//  echos
//
//  Плашка закреплённого сообщения под строкой статуса чата.
//
//  Зачем: пин живёт вне ленты — скроллить вверх за ним незачем. Нажатие
//  ведёт к оригиналу в ленте, крестик снимает закреп. Цитата — тот же
//  `QuoteView`, что и в ответах: человек узнаёт форму с первого взгляда.
//

import UIKit

final class PinnedMessageBanner: UIView {

    /// Крестик: снять закреп.
    var onClose: (() -> Void)?

    /// Нажатие по самой плашке: прыгнуть к оригиналу в ленте.
    var onJump: (() -> Void)?

    /// Высота раскрытой плашки. Пин — одна строка текста; два автора
    /// подряд разворачивать незачем, строка обрезается.
    static let height: CGFloat = 44

    private let icon: UIImageView = {
        let view = UIImageView(image: UIImage(systemName: "pin.fill"))
        view.tintColor = .inkMuted
        view.contentMode = .scaleAspectFit
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private let quote = QuoteView()

    private let closeButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "xmark")
        config.baseForegroundColor = .inkMuted
        let button = UIButton(configuration: config)
        button.accessibilityLabel = String(localized: "Открепить")
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .surfaceRaised

        quote.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(quote)
        addSubview(closeButton)

        let tap = UITapGestureRecognizer(target: self, action: #selector(jumpTapped))
        addGestureRecognizer(tap)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Space.margin),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),

            quote.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Space.tight),
            quote.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor,
                                            constant: -Space.tight),
            quote.topAnchor.constraint(equalTo: topAnchor, constant: Space.tight),
            quote.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Space.tight),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Space.margin),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            // Область нажатия — не меньше 44, иначе палец промахивается.
            closeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            closeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(with message: Message, author: String) {
        quote.show(author: author,
                   preview: message.text,
                   isFromMe: message.isFromMe)
        accessibilityLabel = String(localized: "Закреплено: \(message.text)")
    }

    @objc
    private func closeTapped() {
        onClose?()
    }

    @objc
    private func jumpTapped() {
        onJump?()
    }
}
