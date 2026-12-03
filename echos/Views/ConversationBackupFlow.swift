//
//  ConversationBackupFlow.swift
//  echos
//
//  Диалоги резервной копии: пароль → файл наружу и файл → пароль.
//
//  Вынесено из ChatViewController: экран уже за лимитами, а здесь своё
//  состояние (выбор файла, ожидание шифрования) и свои ошибки. Экран
//  отдаёт только хранилище и забирает результат, чтобы перечитать ленту.
//

import EchosCrypto
import UniformTypeIdentifiers
import UIKit

@MainActor
final class ConversationBackupFlow: NSObject, UIDocumentPickerDelegate {

    private weak var presenter: UIViewController?
    private let service: MessageBackupService

    /// Экран забывает поток, когда диалог закончился: держать его дальше
    /// незачем, а пикер и алерты уже отпустили свои ссылки.
    var onFinish: (() -> Void)?
    /// Импорт мог добавить сообщения в открытый чат — ленту надо перечитать.
    var onImported: (() -> Void)?

    init(presenter: UIViewController, store: any MessageStoring) {
        self.presenter = presenter
        self.service = MessageBackupService(store: store)
    }

    // MARK: - Экспорт

    func startExport() {
        guard let presenter else {
            return finish()
        }

        let alert = UIAlertController(
            title: String(localized: "Экспорт переписки"),
            message: String(localized: "История будет зашифрована паролем. Без него файл не открыть — сохраните его."),
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = String(localized: "Пароль")
            field.isSecureTextEntry = true
        }
        alert.addTextField { field in
            field.placeholder = String(localized: "Повторите пароль")
            field.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Отмена"), style: .cancel) { [weak self] _ in
            self?.finish()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Экспортировать"), style: .default) { [weak self] _ in
            guard let self else {
                return
            }
            let passphrase = alert.textFields?.first?.text ?? ""
            let confirmation = alert.textFields?.last?.text ?? ""
            if let problem = Self.problem(with: passphrase, confirmation: confirmation) {
                self.present(message: problem, title: String(localized: "Пароль не подошёл"))
                return
            }
            Task { await self.export(passphrase: passphrase) }
        })

        presenter.present(alert, animated: true)
    }

    private func export(passphrase: String) async {
        guard let presenter else {
            return finish()
        }
        do {
            let data = try await service.export(passphrase: passphrase)
            let url = FileManager.default.temporaryDirectory.appending(path: Self.fileName())
            try data.write(to: url, options: .atomic)

            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = presenter.view
            presenter.present(sheet, animated: true)
            finish()
        } catch {
            present(error: error, title: String(localized: "Не удалось экспортировать"))
        }
    }

    // MARK: - Импорт

    func startImport() {
        guard let presenter else {
            return finish()
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            return finish()
        }
        let data: Data
        do {
            // `asCopy` уже положил файл в песочницу — доступ к чужому
            // контейнеру не нужен, а копию можно сразу убрать.
            data = try Data(contentsOf: url)
            try? FileManager.default.removeItem(at: url)
        } catch {
            present(error: error, title: String(localized: "Не удалось прочитать файл"))
            return
        }
        promptImportPassphrase(for: data)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish()
    }

    private func promptImportPassphrase(for data: Data) {
        guard let presenter else {
            return finish()
        }

        let alert = UIAlertController(
            title: String(localized: "Импорт переписки"),
            message: String(localized: "Введите пароль, которым зашифрован файл. Уже известные сообщения не изменятся."),
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = String(localized: "Пароль")
            field.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Отмена"), style: .cancel) { [weak self] _ in
            self?.finish()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Импортировать"), style: .default) { [weak self] _ in
            guard let self else {
                return
            }
            let passphrase = alert.textFields?.first?.text ?? ""
            guard !passphrase.isEmpty else {
                self.present(message: String(localized: "Пароль не может быть пустым"),
                             title: String(localized: "Пароль не подошёл"))
                return
            }
            Task { await self.importBackup(data, passphrase: passphrase) }
        })

        presenter.present(alert, animated: true)
    }

    private func importBackup(_ data: Data, passphrase: String) async {
        guard let presenter else {
            return finish()
        }
        do {
            let imported = try await service.importBackup(data, passphrase: passphrase)
            onImported?()

            let alert = UIAlertController(
                title: String(localized: "Импорт завершён"),
                message: String(localized: "Добавлено сообщений: \(imported)"),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "Готово"), style: .default) { [weak self] _ in
                self?.finish()
            })
            presenter.present(alert, animated: true)
        } catch {
            present(error: error, title: String(localized: "Не удалось импортировать"))
        }
    }

    // MARK: - Сообщения

    private func present(error: Error, title: String) {
        present(message: Self.describe(error), title: title)
    }

    private func present(message: String, title: String, then completion: (() -> Void)? = nil) {
        guard let presenter else {
            return finish()
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Готово"), style: .default) { [weak self] _ in
            self?.finish()
            completion?()
        })
        presenter.present(alert, animated: true)
    }

    private func finish() {
        onFinish?()
        onFinish = nil
    }

    // MARK: - Проверки

    private static let minimumPassphraseLength = 8

    private static func problem(with passphrase: String, confirmation: String) -> String? {
        if passphrase.isEmpty {
            return String(localized: "Пароль не может быть пустым")
        }
        if passphrase.count < minimumPassphraseLength {
            return String(localized: "Пароль должен быть не короче 8 символов")
        }
        if passphrase != confirmation {
            return String(localized: "Пароли не совпадают")
        }
        return nil
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? BackupCipherError {
            switch error {
            case .emptyPassphrase:
                return String(localized: "Пароль не может быть пустым")
            case .malformedFile:
                return String(localized: "Это не файл резервной копии echos")
            case .unsupportedVersion:
                return String(localized: "Файл создан более новой версией приложения")
            case .authenticationFailed:
                return String(localized: "Пароль не подходит или файл повреждён")
            }
        }
        if let error = error as? MessageBackupError {
            switch error {
            case .emptyHistory:
                return String(localized: "В истории нет сообщений")
            case .unsupportedSchema(let schema):
                return String(localized: "Формат копии \(schema) не поддерживается")
            }
        }
        return error.localizedDescription
    }

    private static func fileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "echos-\(formatter.string(from: Date())).\(MessageBackupService.fileExtension)"
    }
}
