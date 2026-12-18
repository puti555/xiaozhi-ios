import SwiftUI

/// 主题 / 按钮风格目录。映射与档位对齐安卓 MainActivity 3840 行与 builtinThemeLevel。
enum ThemeCatalog {
    /// 映射对齐安卓 MainActivity 3840 行 bk/bn 顺序。
    static let themes: [(id: String, name: String)] = [
        ("nezha", "小吒"), ("zhidong", "知冬"), ("lanjian", "蓝笺"),
        ("leizong", "主播"), ("girl", "小棉"), ("trump", "小柏"),
        ("bigeyedyn", "青芽"), ("neon", "光环"), ("alien", "绿眸星宝"),
        ("astro", "银盔宇航"), ("nova", "星环能量体"), ("genius", "天才童声"),
        ("naituan", "奶气萌娃"), ("meteor", "流星雨"), ("longwan", "龙婉"),
        ("longcheng", "龙橙")
    ]

    static let styles: [String] = [
        "cn", "eu", "metal", "marble", "jade", "ink",
        "porcelain", "lacquer", "bronze", "paper", "brocade", "ceramic"
    ]

    /// Lv.1 开放的按钮风格（对齐安卓 FREE_STYLES），其余需 btn_style 权益。
    static let freeStyles: Set<String> = ["cn", "eu", "ceramic"]
}

struct ThemeGrid: View {
    @ObservedObject private var prefs = PreferencesStore.shared
    @ObservedObject private var account = AccountStore.shared

    private let cols = [GridItem(.adaptive(minimum: 64), spacing: 12)]

    var body: some View {
        LazyVGrid(columns: cols, spacing: 12) {
            ForEach(ThemeCatalog.themes, id: \.id) { item in
                let locked = !account.themeUnlocked(item.id)
                Button {
                    if !locked { prefs.theme = item.id; prefs.persist() }
                } label: {
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(prefs.theme == item.id ? Color.goldSoft.opacity(0.25)
                                                         : Color.white.opacity(0.08))
                            .frame(height: 52)
                            .overlay(Image(systemName: locked ? "lock.fill" : "person.fill")
                                .foregroundColor(.white.opacity(0.7)))
                        Text(item.name.isEmpty ? item.id : item.name)
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(locked ? 0.4 : 0.85))
                        if locked {
                            Text("Lv.\(AccountStore.themeLock[item.id] ?? 0)")
                                .font(.system(size: 9))
                                .foregroundColor(.orange)
                        }
                    }
                }
                .disabled(locked)
            }
        }
    }
}

struct StyleGrid: View {
    @ObservedObject private var prefs = PreferencesStore.shared
    @ObservedObject private var account = AccountStore.shared

    private let cols = [GridItem(.adaptive(minimum: 64), spacing: 12)]

    var body: some View {
        LazyVGrid(columns: cols, spacing: 12) {
            ForEach(ThemeCatalog.styles, id: \.self) { id in
                let locked = !(ThemeCatalog.freeStyles.contains(id) || account.has("btn_style"))
                Button {
                    if !locked { prefs.btnStyle = id; prefs.persist() }
                } label: {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(prefs.btnStyle == id ? Color.goldSoft.opacity(0.25)
                                                     : Color.white.opacity(0.08))
                        .frame(height: 48)
                        .overlay(Text(id).font(.system(size: 10))
                            .foregroundColor(.white.opacity(locked ? 0.4 : 0.85)))
                }
                .disabled(locked)
            }
        }
    }
}
