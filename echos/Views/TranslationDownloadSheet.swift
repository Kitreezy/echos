//
//  TranslationDownloadSheet.swift
//  echos
//
//  Системный запрос на языковые файлы для перевода входящих.
//
//  Скачать языки может только сессия из `.translationTask`: она показывает
//  вопрос «скачать?». Поэтому сервис перевода лишь сообщает, что языков
//  нет, а окно и кнопку держит этот экран.
//

import SwiftUI
import Translation

struct TranslationDownloadSheet: View {
    let source: Locale.Language
    let target: Locale.Language
    let onReady: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    @State private var configuration: TranslationSession.Configuration?
    @State private var isDownloading = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.room) {
            Text(String(localized: "Нужны языки для перевода"))
                .font(Typography.titleText)

            Text(String(localized: "Перевод входящих идёт на этом телефоне. Переписка никуда не отправляется."))
                .font(Typography.bodyText)
                .foregroundStyle(Color.inkMuted)

            if isDownloading {
                HStack(spacing: Space.hair) {
                    ProgressView()
                    Text(String(localized: "Система скачивает языки…"))
                        .font(Typography.captionText)
                        .foregroundStyle(Color.inkMuted)
                }
            }

            if let failure {
                Text(failure)
                    .font(Typography.captionText)
                    .foregroundStyle(Color.lost)
            }

            Spacer(minLength: 0)

            HStack {
                Button(String(localized: "Позже")) {
                    onCancel()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button(String(localized: "Скачать")) {
                    failure = nil
                    isDownloading = true
                    configuration = TranslationSession.Configuration(source: source, target: target)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isDownloading)
            }
        }
        .padding(Space.room)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled()
        .translationTask(configuration) { @Sendable session in
            do {
                try await session.prepareTranslation()
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    isDownloading = false
                    failure = String(localized: "Не удалось скачать языки. Проверьте подключение и попробуйте ещё раз.")
                }
                return
            }
            await MainActor.run {
                isDownloading = false
                onReady()
            }
        }
    }
}
