//
//  DesignTokens.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  统一视觉设计规范 Tokens（色彩、圆角、间距）
//

import SwiftUI
import AppKit

enum CDColor {
    enum Surface {
        static let window = Color(NSColor.windowBackgroundColor)
        static let card = Color(NSColor.textBackgroundColor)
        static let sidebar = Color(NSColor.controlBackgroundColor)
        static let canvas = Color(NSColor.windowBackgroundColor)
        static let elevated = Color.primary.opacity(0.04)
        static let subtle = Color.secondary.opacity(0.08)
    }

    enum Border {
        static let subtle = Color(NSColor.separatorColor).opacity(0.45)
        static let strong = Color(NSColor.separatorColor).opacity(0.6)
    }

    enum Status {
        private static func adaptive(light: NSColor, dark: NSColor) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            })
        }
        static let mounted = adaptive(light: NSColor(srgbRed: 0.10, green: 0.42, blue: 0.22, alpha: 1), dark: NSColor(srgbRed: 0.42, green: 0.87, blue: 0.56, alpha: 1))
        static let locked = adaptive(light: NSColor(srgbRed: 0.55, green: 0.29, blue: 0.04, alpha: 1), dark: NSColor(srgbRed: 1, green: 0.72, blue: 0.36, alpha: 1))
        static let syncing = Color.accentColor
        static let unmounted = Color.secondary
        static let error = adaptive(light: NSColor(srgbRed: 0.72, green: 0.12, blue: 0.15, alpha: 1), dark: NSColor(srgbRed: 1, green: 0.48, blue: 0.48, alpha: 1))
    }
}

enum CDRadius {
    /// 6pt: 徽章、状态胶囊、输入框、侧边栏选中底色
    static let sm: CGFloat = 6
    /// 10pt: 按钮、图标底座、网盘行、普通卡片
    static let md: CGFloat = 10
    /// 14pt: 保险库主卡片、引导卡片
    static let lg: CGFloat = 14
}

enum CDSpacing {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
}
