//
//  VoicePlaybackTests.swift
//  echosTests
//
//  Unit: фоновое воспроизведение — состояния плеера на поддельной ручке,
//  Now Playing info как чистая функция. Системные пульты (Remote Command
//  Center) и реальный звук — на устройстве.
//

import Foundation
import MediaPlayer
import Testing
@testable import echos

/// Поддельный плеер: запоминает команды, время крутит тест.
final class FakePlayingHandle: AudioPlayingHandle {

    private(set) var isPlaying = false
    var currentTime: TimeInterval = 0
    let duration: TimeInterval

    init(duration: TimeInterval = 10) {
        self.duration = duration
    }

    func play() -> Bool {
        isPlaying = true
        return true
    }

    func pause() {
        isPlaying = false
    }

    func stop() {
        isPlaying = false
    }
}

@MainActor
struct VoicePlaybackTests {

    private func makeService(_ handle: FakePlayingHandle) -> (VoicePlaybackService, [String: Any]?) {
        var published: [String: Any]?
        let service = VoicePlaybackService(
            makeHandle: { _ in handle },
            publishNowPlaying: { published = $0 },
            observeSystemCommands: false
        )
        return (service, published)
    }

    private func voiceMessage(duration: TimeInterval = 10) -> Message {
        Message(text: "🎤 Голосовое",
                voice: VoiceAttachment(duration: duration,
                                       samples: [0.5],
                                       audio: Data("m4a".utf8)),
                isFromMe: false)
    }

    @Test func toggle_newMessage_startsPlaying() {
        let handle = FakePlayingHandle()
        let (service, _) = makeService(handle)
        let message = voiceMessage()

        service.toggle(message, peerName: "Боб")

        #expect(handle.isPlaying)
        #expect(service.playingMessageID == message.id)
        #expect(service.progress == 0)
    }

    @Test func toggle_sameMessage_pausesAndResumes() {
        let handle = FakePlayingHandle()
        let (service, _) = makeService(handle)
        let message = voiceMessage()

        service.toggle(message, peerName: "Боб")
        handle.currentTime = 4
        service.toggle(message, peerName: "Боб")
        #expect(!handle.isPlaying, "Повторный тап — пауза")
        #expect(service.progress == 0.4, "Прогресс — на месте паузы")

        service.toggle(message, peerName: "Боб")
        #expect(handle.isPlaying, "Третий тап — продолжение с того же места")
    }

    @Test func toggle_anotherMessage_stopsPrevious() {
        let first = FakePlayingHandle()
        let second = FakePlayingHandle()
        var handles: [FakePlayingHandle] = []
        var published: [String: Any]?
        let service = VoicePlaybackService(
            makeHandle: { _ in
                let handle = handles.isEmpty ? first : second
                handles.append(handle)
                return handle
            },
            publishNowPlaying: { published = $0 },
            observeSystemCommands: false
        )

        service.toggle(voiceMessage(), peerName: "Боб")
        let secondMessage = voiceMessage()
        service.toggle(secondMessage, peerName: "Аня")

        #expect(!first.isPlaying, "Прежнее голосовое остановлено")
        #expect(second.isPlaying)
        #expect(service.playingMessageID == secondMessage.id)
    }

    @Test func stop_clearsNowPlaying() {
        let handle = FakePlayingHandle()
        var published: [String: Any]?
        let service = VoicePlaybackService(
            makeHandle: { _ in handle },
            publishNowPlaying: { published = $0 },
            observeSystemCommands: false
        )

        service.toggle(voiceMessage(), peerName: "Боб")
        #expect(published != nil)

        service.stopPlayback()
        #expect(published == nil, "Стоп убирает табличку с локскрина")
        #expect(service.playingMessageID == nil)
    }

    @Test func nowPlayingInfo_carriesPeerAndProgress() {
        let info = VoicePlaybackService.nowPlayingInfo(duration: 12, elapsed: 3, peerName: "Боб", rate: 1)

        #expect(info[MPMediaItemPropertyTitle] as? String == "Голосовое · Боб")
        #expect(info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval == 12)
        #expect(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval == 3)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
    }

    @Test func nowPlayingInfo_withoutPeer_stillSpeaks() {
        let info = VoicePlaybackService.nowPlayingInfo(duration: 5, elapsed: 0, peerName: nil, rate: 0)

        #expect(info[MPMediaItemPropertyTitle] as? String == "Голосовое сообщение")
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }
}
