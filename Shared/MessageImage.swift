//
//  MessageImage.swift
//  echos
//
//  Картинка в сообщении. Живёт вне `echos/Models`, потому что тот же тип
//  нужен расширению «Поделиться»: оно пакует фото в общий контейнер, а
//  приложение потом показывает его в переписке.
//

import CoreGraphics
import Foundation

/// Фото сообщения: байты и исходный размер в пикселях.
///
/// Ширина и высота едут рядом с байтами, а не читаются из них при каждом
/// показе: ячейке нужны размеры, чтобы задать пропорции до декодирования.
struct MessageImage: Codable, Equatable, Sendable {
    /// Потолок payload: больше — уже не картинка в чате, а пересылка файла.
    static let maxPayloadBytes = 8 * 1024 * 1024

    let data: Data
    let width: Int
    let height: Int

    init(data: Data, width: Int, height: Int) {
        self.data = data
        self.width = max(1, width)
        self.height = max(1, height)
    }

    var pixelSize: CGSize {
        CGSize(width: width, height: height)
    }
}

/// Транспортная форма. Зеркало `MessageImage`: менять вместе, как у
/// голосового и мозаики.
struct MessageImagePayload: Codable, Equatable, Sendable {
    let data: String // base64
    let width: Int
    let height: Int

    init(from image: MessageImage) {
        data = image.data.base64EncodedString()
        width = image.width
        height = image.height
    }

    /// База64 не собрался или картинка больше потолка — вложения нет,
    /// текст сообщения остаётся.
    var image: MessageImage? {
        guard let bytes = Data(base64Encoded: data),
              !bytes.isEmpty,
              bytes.count <= MessageImage.maxPayloadBytes else {
            return nil
        }
        return MessageImage(data: bytes, width: width, height: height)
    }
}
