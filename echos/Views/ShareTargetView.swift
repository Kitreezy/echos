//
//  ShareTargetView.swift
//  echos
//
//  Экран выбора собеседника для того, чем поделились из другого приложения.
//  Расширение только складывает вложение в общий ящик — показать список
//  переписок и отправить умеет приложение: у расширения нет Core Data.
//

import SwiftUI
import UIKit

struct ShareTargetView: View {
    @Bindable var viewModel: ChatViewModel

    /// Что показываем в превью. Отправляется всё содержимое ящика.
    let item: ShareInbox.Item
    let pendingCount: Int

    var onSelect: (ConversationSummary) -> Void
    var onCancel: () -> Void

    @State private var conversations: [ConversationSummary] = []
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            List {
                Section("Вложение") {
                    attachment
                }

                Section("Кому отправить") {
                    if isLoading {
                        ProgressView("Загрузка чатов...")
                    } else if conversations.isEmpty {
                        Text("Нет чатов. Начните переписку в echos, а затем поделитесь снова.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(conversations) { conversation in
                            Button {
                                onSelect(conversation)
                            } label: {
                                ConversationRow(conversation: conversation)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("Поделиться в echos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена", action: onCancel)
                }
            }
            .interactiveDismissDisabled()
            .task {
                conversations = await viewModel.getAllConversations()
                isLoading = false
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Вложение

    private var attachment: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image = item.image, let decoded = UIImage(data: image.data) {
                Image(uiImage: decoded)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel(String(localized: "изображение"))
            }

            if let text = item.text {
                Text(text)
                    .font(.body)
                    .lineLimit(4)
            } else if item.image != nil {
                Text("Фото")
                    .foregroundStyle(.secondary)
            }

            if pendingCount > 1 {
                Text("Вложений: \(pendingCount)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
