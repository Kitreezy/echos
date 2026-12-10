//
//  Theme.swift
//  echos
//
//  Семантические токены: не «зелёный», а «связь есть».
//
//  Смысл слоя в том, что цвет в коде экрана не появляется никогда. Захотели
//  сменить всю палитру — правится Palette, экраны не трогаются вовсе.
//
//  Токены живут в двух темах. Тёмная остаётся основной, светлая включается
//  системным оформлением телефона: окно больше не заставляют быть тёмным,
//  а UIColor сам выбирает вариант под текущий traitCollection. SwiftUI берёт
//  те же токены через UIColor, чтобы оба стека не расходились.
//
//  Роли назначены так, чтобы цвет нёс информацию, а не украшал:
//
//    своё      золото     твои сообщения и штрихи
//    чужое     лиловый    входящее
//    живое     зелень     собеседник на связи
//    потеряно  охра       связь оборвалась
//    действие  синий      единственная яркая точка на экране
//

import SwiftUI
import UIKit

extension Color {

    // MARK: - Поверхности

    static let surface = Color(UIColor.surface)
    static let surfaceRaised = Color(UIColor.surfaceRaised)
    static let hairline = Color(UIColor.hairline)

    // MARK: - Текст

    static let ink = Color(UIColor.ink)
    static let inkMuted = Color(UIColor.inkMuted)

    // MARK: - Роли

    static let own = Color(UIColor.own)
    static let other = Color(UIColor.other)
    static let alive = Color(UIColor.alive)
    static let lost = Color(UIColor.lost)
    static let action = Color(UIColor.action)
}

extension UIColor {

    // Нейтральный стиль оставляем тёмным: до светлой темы приложение им
    // было, и так вид переключается без сюрприза для неопределённых окон.
    private static func token(light: String, dark: String) -> UIColor {
        UIColor { traitCollection in
            UIColor(hex: traitCollection.userInterfaceStyle == .light ? light : dark)
        }
    }

    // MARK: - Поверхности

    static let surface = token(light: Palette.paper, dark: Palette.sumi)
    static let surfaceRaised = token(light: Palette.paperRaised, dark: Palette.sumiRaised)
    static let hairline = token(light: Palette.hairlineOnPaper, dark: Palette.hairline)

    // MARK: - Текст

    static let ink = token(light: Palette.inkOnPaper, dark: Palette.washi)
    static let inkMuted = token(light: Palette.ashOnPaper, dark: Palette.ash)

    // MARK: - Роли

    static let own = token(light: Palette.goldOnPaper, dark: Palette.brightGold)
    static let other = token(light: Palette.lilacOnPaper, dark: Palette.pastelLilac)
    static let alive = token(light: Palette.aventurine, dark: Palette.aventurine)
    static let lost = token(light: Palette.redOchre, dark: Palette.redOchre)
    static let action = token(light: Palette.blue072, dark: Palette.blue072)
}
