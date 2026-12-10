//
//  SwipeReplyController.swift
//  echos
//
//  Интерактивный жест «свайп сообщения для ответа».
//
//  Тянем сообщение к середине экрана — со стороны, откуда тянут,
//  подтягивается индикатор ответа; отпускаем за порогом — срабатывает
//  ответ, до порога — пружинный возврат. Как в Telegram, только без
//  системного контекстного действия: нам нужен перенос сообщения за
//  пальцем, а не кнопка, выезжающая на весь ряд.
//
//  Отдельным объектом, а не размазанным по ячейке: тело MessageCell
//  и так на грани лимита swiftlint, а жест самодостаточен — у него своё
//  состояние (порог, отклик, индикатор) и один исходящий канал `onTrigger`.
//

import UIKit

@MainActor
final class SwipeReplyController: NSObject {

    /// Срабатывание свайпа за порог — ячейка пересылает контроллеру чата.
    var onTrigger: (() -> Void)?

    /// Куда тянуть: чужое сообщение — вправо, своё — влево, как в Telegram.
    private(set) var direction: CGFloat = 1

    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))

    /// Круг со стрелкой со стороны, к которой тянут сообщение. Декоративен:
    /// VoiceOver-альтернатива жесту — custom action «Ответить» на ячейке.
    private let indicator: UIView = {
        let circle = UIView()
        circle.backgroundColor = .surfaceRaised
        circle.layer.cornerRadius = 18
        circle.layer.masksToBounds = true
        circle.isAccessibilityElement = false
        circle.translatesAutoresizingMaskIntoConstraints = false
        let icon = UIImageView(image: UIImage(systemName: "arrowshape.turn.up.left.fill"))
        icon.tintColor = .action
        icon.translatesAutoresizingMaskIntoConstraints = false
        circle.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            circle.widthAnchor.constraint(equalToConstant: 36),
            circle.heightAnchor.constraint(equalToConstant: 36)
        ])
        return circle
    }()

    /// Порог срабатывания: дотянули — ответ, не дотянули — возврат.
    /// Примерно половина короткой строки: дальше уже смысл «точно хотел».
    private let threshold: CGFloat = 60

    private weak var contentView: UIView?
    private let column: UIView
    private var indicatorLeading: NSLayoutConstraint?
    private var indicatorTrailing: NSLayoutConstraint?

    /// Фиксируем пересечение порога, чтобы тикнуть отклик один раз.
    private var pastThreshold = false
    private lazy var impact = UIImpactFeedbackGenerator(style: .medium)

    init(contentView: UIView, column: UIView) {
        self.contentView = contentView
        self.column = column
        super.init()
        pan.delegate = self
        contentView.addGestureRecognizer(pan)
        contentView.addSubview(indicator)
        indicator.alpha = 0
        indicator.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        indicatorLeading = indicator.leadingAnchor.constraint(
            equalTo: contentView.leadingAnchor, constant: Space.margin - 4)
        indicatorTrailing = indicator.trailingAnchor.constraint(
            equalTo: contentView.trailingAnchor, constant: -(Space.margin - 4))
        NSLayoutConstraint.activate([
            indicator.centerYAnchor.constraint(equalTo: column.centerYAnchor)
        ])
    }

    /// Кто автор сообщения — оттуда и тянут; вызывается из `configure`.
    func configure(direction: CGFloat) {
        self.direction = direction
        indicatorLeading?.isActive = direction == 1
        indicatorTrailing?.isActive = direction == -1
    }

    /// Ячейка ушла в переиспользование: жест обязан не оставить её сдвинутой.
    func reset() {
        column.transform = .identity
        indicator.alpha = 0
        indicator.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        pastThreshold = false
    }

    @objc
    private func panned(_ pan: UIPanGestureRecognizer) {
        guard let contentView else {
            return
        }
        let offset = max(0, pan.translation(in: contentView).x * direction)

        switch pan.state {
        case .began:
            pastThreshold = false

        case .changed:
            // За порогом сообщение едет вполсилы: ответ уже выбран,
            // лишний ход пальца после щелчка не должен догонять.
            let rubber = pastThreshold
                ? threshold + (offset - threshold) * 0.3
                : offset
            column.transform = CGAffineTransform(translationX: direction * rubber, y: 0)
            let progress = min(1, rubber / threshold)
            indicator.alpha = progress
            indicator.transform = CGAffineTransform(scaleX: 0.6 + 0.4 * progress,
                                                    y: 0.6 + 0.4 * progress)
            if rubber > threshold, !pastThreshold {
                pastThreshold = true
                impact.impactOccurred()
            }

        case .ended, .cancelled, .failed:
            let triggered = pastThreshold
            // Срабатывает от порога, а не от флага направления: решение
            // приняли выше, здесь — только вернуть ячейку пружиной.
            springBack(velocityX: pan.velocity(in: contentView).x)
            if triggered {
                onTrigger?()
            }

        default:
            break
        }
    }

    /// Пружинный возврат: отпустили — сообщение догоняет ноль с той
    /// скоростью, с какой его отпустили. Блоковая анимация: аниматор тут
    /// не нужен, держать его до ручек некому, а висеть после конца не должен
    /// (см. SpringAnimation).
    private func springBack(velocityX: CGFloat) {
        let velocity = abs(velocityX / max(1, column.bounds.width)) * 2
        UIView.animate(withDuration: 0.45,
                       delay: 0,
                       usingSpringWithDamping: 0.8,
                       initialSpringVelocity: min(velocity, 6)) {
            self.column.transform = .identity
            self.indicator.alpha = 0
            self.indicator.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        }
    }
}

// Жест начинается только когда палец тянет в сторону ответа явно:
// вертикаль остаётся скроллу ленты, выделение текста — короткому
// нажатию (пан отменяет тачи только после того, как решил начаться).
extension SwipeReplyController: UIGestureRecognizerDelegate {

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan,
              let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let contentView else {
            return true
        }
        let translation = pan.translation(in: contentView)
        return translation.x * direction > abs(translation.y)
    }
}
