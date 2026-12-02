//
//  VoicePlaybackService.swift
//  echos
//
//  Проигрывание голосовых — фоновое, с пультом на локскрине.
//
//  Плеер один на приложение, а не на экран: голосовое играет после ухода
//  из чата и при свёрнутом приложении (UIBackgroundModes: audio), а
//  Remote Command Center и Now Playing info дают управление с экрана
//  блокировки. Ручка плеера спрятана за протоколом по той же причине,
//  что и у записи: состояния play/pause/finish проверяются на подделке,
//  системные пульты — на устройстве.
//

import AVFoundation
import Foundation
import MediaPlayer
import OSLog

/// Что умеет ручка плеера. AVAudioPlayer умеет больше — нам хватает.
protocol AudioPlayingHandle: AnyObject {
    var isPlaying: Bool { get }
    var currentTime: TimeInterval { get }
    var duration: TimeInterval { get }
    func play() -> Bool
    func pause()
    func stop()
}

extension AVAudioPlayer: AudioPlayingHandle {}

@MainActor
final class VoicePlaybackService: NSObject {

    /// Один на приложение: голосовое не должно умирать вместе с чатом.
    static let shared = VoicePlaybackService()

    private let makeHandle: @MainActor (Data) throws -> any AudioPlayingHandle
    /// Куда публиковать Now Playing info. В тестах — в переменную,
    /// в проде — в MPNowPlayingInfoCenter.
    private let publishNowPlaying: @MainActor ([String: Any]?) -> Void

    private var handle: (any AudioPlayingHandle)?
    private(set) var playingMessageID: UUID?
    private var playingPeerName: String?
    private var playingDuration: TimeInterval = 0

    init(makeHandle: @escaping @MainActor (Data) throws -> any AudioPlayingHandle = VoicePlaybackService.makeRealHandle,
         publishNowPlaying: @escaping @MainActor ([String: Any]?) -> Void = { MPNowPlayingInfoCenter.default().nowPlayingInfo = $0 },
         observeSystemCommands: Bool = true) {
        self.makeHandle = makeHandle
        self.publishNowPlaying = publishNowPlaying
        super.init()
        if observeSystemCommands {
            configureRemoteCommands()
            observeInterruptions()
        }
    }

    @MainActor
    private static func makeRealHandle(data: Data) throws -> any AudioPlayingHandle {
        let player = try AVAudioPlayer(data: data)
        player.prepareToPlay()
        return player
    }

    // MARK: - Состояние для ячеек

    var isPlaying: Bool {
        handle?.isPlaying == true
    }

    /// Доля сыгранного, 0...1.
    var progress: CGFloat {
        guard let handle, handle.duration > 0 else {
            return 0
        }
        return CGFloat(handle.currentTime / handle.duration)
    }

    // MARK: - Управление

    /// Кнопка у голосового: новое — играть, своё — пауза/продолжение.
    func toggle(_ message: Message, peerName: String?) {
        guard let voice = message.voice else {
            return
        }

        if playingMessageID == message.id {
            if isPlaying {
                pausePlayback()
            } else {
                resumePlayback()
            }
            return
        }

        stopPlayback()
        do {
            let handle = try makeHandle(voice.audio)
            if let player = handle as? AVAudioPlayer {
                player.delegate = self
            }
            self.handle = handle
            playingMessageID = message.id
            playingPeerName = peerName
            playingDuration = voice.duration
            activateSession()
            handle.play()
            publishNowPlaying(Self.nowPlayingInfo(duration: voice.duration,
                                                  elapsed: 0,
                                                  peerName: peerName,
                                                  rate: 1))
        } catch {
            Logger.screens.error("Voice playback unavailable: \(error, privacy: .public)")
        }
    }

    func pausePlayback() {
        handle?.pause()
        publishNowPlaying(Self.nowPlayingInfo(duration: playingDuration,
                                              elapsed: handle?.currentTime ?? 0,
                                              peerName: playingPeerName,
                                              rate: 0))
    }

    func resumePlayback() {
        guard handle != nil else {
            return
        }
        activateSession()
        handle?.play()
        publishNowPlaying(Self.nowPlayingInfo(duration: playingDuration,
                                              elapsed: handle?.currentTime ?? 0,
                                              peerName: playingPeerName,
                                              rate: 1))
    }

    /// Полная остановка: плеер и табличка на локскрине убираются.
    func stopPlayback() {
        handle?.stop()
        handle = nil
        playingMessageID = nil
        playingPeerName = nil
        playingDuration = 0
        publishNowPlaying(nil)
    }

    /// Дорожка доиграла сама: как остановка, но без повторного stop.
    private func playbackDidFinish() {
        handle = nil
        playingMessageID = nil
        playingPeerName = nil
        playingDuration = 0
        publishNowPlaying(nil)
    }

    // MARK: - Now Playing

    /// Табличка на локскрине. Чистая функция: ключи и значения
    /// проверяются тестом, системе верим на устройстве.
    static func nowPlayingInfo(duration: TimeInterval,
                               elapsed: TimeInterval,
                               peerName: String?,
                               rate: Double) -> [String: Any] {
        [
            MPMediaItemPropertyTitle: peerName.map { String(localized: "Голосовое · \($0)") }
                ?? String(localized: "Голосовое сообщение"),
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: rate
        ]
    }

    // MARK: - Система

    /// Пульт на локскрине: play/pause/переключение ведут тот же сервис.
    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumePlayback()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pausePlayback()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying ? self.pausePlayback() : self.resumePlayback()
            }
            return .success
        }
    }

    /// Звонок или другая сессия перебила звук — встаём на паузу, а не
    /// играем в никуда.
    private func observeInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Notification не Sendable — вытаскиваем из него значение до
            // перескока на главный актор, сам объект дальше не несём.
            let began = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                == AVAudioSession.InterruptionType.began.rawValue
            guard began else {
                return
            }
            Task { @MainActor [weak self] in
                self?.pausePlayback()
            }
        }
    }

    /// Категория та же, что у записи: разговор и прослушивание делят
    /// одну сессию, и фоновое воспроизведение ей разрешено.
    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)
    }
}

extension VoicePlaybackService: AVAudioPlayerDelegate {

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.playbackDidFinish()
        }
    }
}
