import SwiftUI

/// 配色主题：只换配色与背景，形象固定为 Live2D 雫（Hiyori）。
/// 默认 .deep 与原包观感一致（纯黑底 + 青蓝按钮）。
enum XzTheme: String, CaseIterable, Identifiable {
    case deep, moon, sand, night

    var id: String { rawValue }

    var title: String {
        switch self {
        case .deep:  return "深空"
        case .moon:  return "月白"
        case .sand:  return "暖砂"
        case .night: return "夜蓝"
        }
    }

    var isLight: Bool { self == .moon }
    var scheme: ColorScheme { isLight ? .light : .dark }

    /// 背景渐变两端
    var bg: Color {
        switch self {
        case .deep:  return Color(red: 0.00, green: 0.00, blue: 0.00)
        case .moon:  return Color(red: 0.95, green: 0.94, blue: 0.91)
        case .sand:  return Color(red: 0.10, green: 0.08, blue: 0.06)
        case .night: return Color(red: 0.02, green: 0.04, blue: 0.09)
        }
    }

    var bg2: Color {
        switch self {
        case .deep:  return Color(red: 0.04, green: 0.04, blue: 0.05)
        case .moon:  return Color(red: 0.87, green: 0.85, blue: 0.82)
        case .sand:  return Color(red: 0.15, green: 0.11, blue: 0.07)
        case .night: return Color(red: 0.05, green: 0.10, blue: 0.18)
        }
    }

    /// 主按钮（说话时）渐变
    var tint: Color {
        switch self {
        case .deep:  return Color(red: 0.10, green: 0.62, blue: 0.82)
        case .moon:  return Color(red: 0.16, green: 0.16, blue: 0.18)
        case .sand:  return Color(red: 0.78, green: 0.60, blue: 0.36)
        case .night: return Color(red: 0.24, green: 0.50, blue: 0.88)
        }
    }

    var tint2: Color {
        switch self {
        case .deep:  return Color(red: 0.05, green: 0.36, blue: 0.66)
        case .moon:  return Color(red: 0.32, green: 0.32, blue: 0.34)
        case .sand:  return Color(red: 0.54, green: 0.40, blue: 0.20)
        case .night: return Color(red: 0.11, green: 0.30, blue: 0.61)
        }
    }

    /// 正文与辅助文字
    var text: Color {
        isLight ? Color(red: 0.11, green: 0.10, blue: 0.09) : Color.white
    }

    var sub: Color {
        isLight ? Color.black.opacity(0.55) : Color.white.opacity(0.75)
    }

    /// 字幕块 / 卡片底
    var panel: Color {
        isLight ? Color.white.opacity(0.78) : Color.black.opacity(0.42)
    }

    var card: Color {
        isLight ? Color(red: 0.99, green: 0.99, blue: 0.98) : Color(white: 0.07)
    }

    /// 未激活时的按钮底
    var idleTop: Color {
        isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.16)
    }

    var idleBottom: Color {
        isLight ? Color.black.opacity(0.05) : Color.white.opacity(0.07)
    }

    /// 描边 / 分隔
    var ring: Color {
        isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.14)
    }

    /// 强强调色（验证码、波形）
    var accent: Color {
        switch self {
        case .deep:  return Color(red: 0.30, green: 0.85, blue: 0.95)
        case .moon:  return Color(red: 0.10, green: 0.42, blue: 0.68)
        case .sand:  return Color(red: 0.93, green: 0.75, blue: 0.45)
        case .night: return Color(red: 0.55, green: 0.78, blue: 0.99)
        }
    }

    static func from(_ raw: String) -> XzTheme {
        XzTheme(rawValue: raw) ?? .deep
    }
}

/// 主题的全局读写入口：所有视图共用同一个键，改一处全局生效。
enum ThemeStore {
    static let key = "xzTheme"
}

struct ThemeSwatch: View {
    let theme: XzTheme
    let selected: Bool

    var body: some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [theme.bg, theme.bg2],
                                     startPoint: .top, endPoint: .bottom))
                .frame(height: 46)
                .overlay(
                    Circle()
                        .fill(LinearGradient(colors: [theme.tint, theme.tint2],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: 15, height: 15)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(selected ? theme.accent : theme.ring,
                                lineWidth: selected ? 2 : 1)
                )
            Text(theme.title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundColor(.secondary)
        }
    }
}
