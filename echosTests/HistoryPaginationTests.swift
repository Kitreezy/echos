//
//  HistoryPaginationTests.swift
//  echosTests
//
//  Unit: чат открывается хвостом истории, а старое дочитывает порциями.
//

import Foundation
import Testing
@testable import echos

@MainActor
struct HistoryPaginationTests {

    private func seed(store: SpyMessageStore, count: Int) async throws -> [Message] {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var messages: [Message] = []
        for index in 0..<count {
            let message = Message(
                text: "сообщение \(index)",
                peerAddress: "bob",
                isFromMe: index.isMultiple(of: 2),
                timestamp: base.addingTimeInterval(Double(index / 2)),
                status: .sent
            )
            messages.append(message)
            try await store.saveMessage(message)
        }
        return messages
    }

    @Test func openingChat_loadsNewestPage_andOlderPagesArriveOnDemand() async throws {
        let store = SpyMessageStore()
        let seeded = try await seed(store: store, count: 120)
        let expected = seeded.sorted {
            ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString)
        }

        let viewModel = ChatViewModel()
        viewModel.messageStore = store
        await viewModel.switchToConversation(with: "bob")

        #expect(viewModel.messages.count == ChatViewModel.historyPageSize,
                "Открытие чата не должно читать всю переписку")
        #expect(viewModel.messages.map(\.id) == Array(expected.suffix(ChatViewModel.historyPageSize)).map(\.id))
        #expect(viewModel.hasMoreHistory)

        var loads = 0
        while viewModel.hasMoreHistory {
            await viewModel.loadOlderMessages()
            loads += 1
            #expect(loads < 10, "Подгрузка не должна зациклиться")
        }

        #expect(viewModel.messages.map(\.id) == expected.map(\.id))
        #expect(viewModel.messages.count == seeded.count)
    }

    @Test func switchingConversation_forgetsPreviousHistoryWindow() async throws {
        let store = SpyMessageStore()
        _ = try await seed(store: store, count: 60)
        for index in 0..<3 {
            try await store.saveMessage(Message(
                text: "кэрол \(index)",
                peerAddress: "carol",
                isFromMe: false,
                timestamp: Date(timeIntervalSince1970: Double(index)),
                status: .sent
            ))
        }

        let viewModel = ChatViewModel()
        viewModel.messageStore = store
        await viewModel.switchToConversation(with: "bob")
        await viewModel.loadOlderMessages()
        #expect(viewModel.messages.count == 60)

        await viewModel.switchToConversation(with: "carol")

        #expect(viewModel.messages.count == 3)
        #expect(!viewModel.hasMoreHistory)
        await viewModel.loadOlderMessages()
        #expect(viewModel.messages.count == 3, "Чужой хвост не должен дописаться после перехода")
    }
}
