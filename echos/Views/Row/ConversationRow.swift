//
//  ConversationRow.swift
//  echos
//
//  Строка разговора в SwiftUI-списке. Анатомия та же, что у UIKit-ячейки:
//  имя, последняя реплика, волосяная линия; кружок здесь нужен только
//  share-цели и превью, поэтому компактнее.
//

import SwiftUI

struct ConversationRow: View {

    let conversation: ConversationSummary

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(conversation.isActive ? Color.alive.opacity(0.18) : Color.inkMuted.opacity(0.14))
                    .frame(width: 50, height: 50)

                Text(String(conversation.peerName.prefix(1)))
                    .font(.title2)
                    .fontWeight(.semibold)
                    .foregroundStyle(conversation.isActive ? Color.alive : Color.inkMuted)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(conversation.peerName)
                        .font(.headline)
                        .foregroundStyle(Color.ink)

                    if conversation.isActive {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color.alive)
                    }

                    Spacer()

                    Text(conversation.lastMessageTime, style: .relative)
                        .font(.caption)
                        .foregroundStyle(Color.inkMuted)
                }

                HStack {
                    Text(conversation.lastMessage)
                        .font(.subheadline)
                        .foregroundStyle(Color.inkMuted)
                        .lineLimit(1)

                    Spacer()

                    if conversation.unreadCount > 0 {
                        Text("\(conversation.unreadCount)")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.surface)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.own)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

#Preview {
    NavigationStack {
        ConversationsListView(viewModel: ChatViewModel())
    }
}
