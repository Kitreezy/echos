//
//  ShareViewController.swift
//  echosShare
//
//  Принимает фото/текст из системного листа «Поделиться». Core Data и ключи
//  живут в приложении, поэтому расширение только кладёт вложение в общий
//  контейнер и просит открыть echos: выбор чата и отправка — там.
//

import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {

    private let statusLabel = UILabel()
    private let previewImageView = UIImageView()
    private let previewTextLabel = UILabel()
    private let chooseButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)

    private var loadedItem: ShareInbox.Item?
    private var didStartLoading = false

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .systemBackground
        configure()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartLoading else {
            return
        }
        didStartLoading = true
        Task { await loadSharedItem() }
    }

    // MARK: - UI

    private func configure() {
        let titleLabel = UILabel()
        titleLabel.text = "echos"
        titleLabel.font = .preferredFont(forTextStyle: .largeTitle)
        titleLabel.adjustsFontForContentSizeCategory = true

        statusLabel.text = "Готовим вложение…"
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        previewImageView.contentMode = .scaleAspectFill
        previewImageView.clipsToBounds = true
        previewImageView.layer.cornerRadius = 12
        previewImageView.layer.cornerCurve = .continuous
        previewImageView.isHidden = true
        previewImageView.heightAnchor.constraint(equalToConstant: 160).isActive = true

        previewTextLabel.font = .preferredFont(forTextStyle: .body)
        previewTextLabel.adjustsFontForContentSizeCategory = true
        previewTextLabel.numberOfLines = 4
        previewTextLabel.isHidden = true

        var chooseConfiguration = UIButton.Configuration.filled()
        chooseConfiguration.title = "Выбрать собеседника"
        chooseConfiguration.cornerStyle = .large
        chooseButton.configuration = chooseConfiguration
        chooseButton.isEnabled = false
        chooseButton.heightAnchor.constraint(equalToConstant: 50).isActive = true
        chooseButton.addTarget(self, action: #selector(sendToApp), for: .touchUpInside)

        cancelButton.setTitle("Отмена", for: .normal)
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            titleLabel,
            statusLabel,
            previewImageView,
            previewTextLabel,
            chooseButton,
            cancelButton
        ])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24)
        ])
    }

    // MARK: - Loading

    private func loadSharedItem() async {
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let providers = items.flatMap { $0.attachments ?? [] }

        var text: String?
        var imageData: Data?

        for provider in providers {
            if imageData == nil,
               provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                imageData = await loadImageData(from: provider)
            }
            if text == nil {
                text = await loadText(from: provider)
            }
        }

        let item = ShareInbox.Item(text: text,
                                   image: imageData.flatMap { ShareInbox.image(from: $0) })
        guard !item.isEmpty else {
            statusLabel.text = "Не удалось получить вложение. Вернитесь и выберите другое."
            return
        }

        loadedItem = item
        render(item)
    }

    private func render(_ item: ShareInbox.Item) {
        if let image = item.image, let decoded = UIImage(data: image.data) {
            previewImageView.image = decoded
            previewImageView.isHidden = false
        }
        if let text = item.text {
            previewTextLabel.text = text
            previewTextLabel.isHidden = false
        }
        statusLabel.text = "Можно отправить в echos"
        chooseButton.isEnabled = true
    }

    /// `NSItemProvider` приходит из системного хоста и не помечен Sendable.
    /// Box лишь проносит его через completion-замыкание, вызов остаётся тот же.
    private final class ProviderBox: @unchecked Sendable {
        let provider: NSItemProvider

        init(_ provider: NSItemProvider) {
            self.provider = provider
        }
    }

    private func loadImageData(from provider: NSItemProvider) async -> Data? {
        let box = ProviderBox(provider)
        return await withCheckedContinuation { continuation in
            box.provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func loadText(from provider: NSItemProvider) async -> String? {
        let box = ProviderBox(provider)

        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            return await withCheckedContinuation { continuation in
                box.provider.loadItem(forTypeIdentifier: UTType.plainText.identifier,
                                      options: nil) { item, _ in
                    continuation.resume(returning: Self.string(from: item))
                }
            }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            return await withCheckedContinuation { continuation in
                box.provider.loadItem(forTypeIdentifier: UTType.url.identifier,
                                      options: nil) { item, _ in
                    if let url = item as? URL {
                        continuation.resume(returning: url.absoluteString)
                    } else {
                        continuation.resume(returning: Self.string(from: item))
                    }
                }
            }
        }

        return nil
    }

    private nonisolated static func string(from item: NSSecureCoding?) -> String? {
        if let string = item as? String {
            return string
        }
        if let string = item as? NSString {
            return string as String
        }
        if let data = item as? Data {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    // MARK: - Actions

    @objc private func sendToApp() {
        guard let item = loadedItem else {
            return
        }
        do {
            try item.write()
        } catch {
            presentError("Не удалось сохранить вложение. Попробуйте ещё раз.")
            return
        }

        statusLabel.text = "Открываем echos…"
        chooseButton.isEnabled = false
        extensionContext?.open(ShareInbox.deepLink) { [weak self] success in
            Task { @MainActor in
                self?.handleOpenResult(success)
            }
        }
    }

    private func handleOpenResult(_ success: Bool) {
        if success {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }

        statusLabel.text = "Вложение сохранено. Откройте echos и выберите чат."
        chooseButton.isEnabled = true
        presentOpenFallback()
    }

    private func presentOpenFallback() {
        let alert = UIAlertController(
            title: "Откройте echos",
            message: "Вложение уже сохранено. Откройте приложение — echos предложит выбрать собеседника.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Открыть", style: .default) { [weak self] _ in
            self?.sendToApp()
        })
        alert.addAction(UIAlertAction(title: "Закрыть", style: .cancel) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        present(alert, animated: true)
    }

    private func presentError(_ message: String) {
        let alert = UIAlertController(title: "Поделиться не вышло",
                                      message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Закрыть", style: .cancel) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        present(alert, animated: true)
    }

    @objc private func cancel() {
        extensionContext?.cancelRequest(withError: NSError(domain: "echos.share",
                                                           code: NSUserCancelledError))
    }
}
