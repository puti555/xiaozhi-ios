import Foundation
import Combine

/// 成长等级与权益（与安卓 v10.319 服务端对称）。
/// 已解锁 / 拥有的成长福利不溯及既往：本地保留并集，服务端下调也不收回。
final class AccountStore: ObservableObject {

    // MARK: 门槛表（对齐 cloudbase redeemVerify）
    static let levelDays: [Int]     = [0, 3, 7, 15, 30, 60, 90, 120, 180]
    static let levelInvites: [Int] = [0, 2, 3, 5, 8, 12, 16, 20, 30]

    /// perk -> 所需等级
    static let perkLevel: [String: Int] = [
        "all_theme": 2, "btn_style": 3, "theme_store": 5,
        "bg_color": 6, "import_img": 7, "import_font": 8
    ]

    /// 锁定主题 -> 所需等级（对齐安卓 builtinThemeLevel：neon/nova/meteor 挂档，其余开放）。
    static let themeLock: [String: Int] = ["neon": 2, "nova": 3, "meteor": 4]

    // MARK: 本地状态
    private let ud = UserDefaults.standard
    private let kPrefix = "acc."

    var level: Int = 1
    var accName: String = ""
    var totalDays: Int = 0
    var streakDays: Int = 0
    var inviteCount: Int = 0
    var inviteCode: String = ""
    var lastActiveDate: String = ""
    /// 已获权益并集（含服务端下发与本地历史持有）
    private var perks: Set<String> = []

    private init() {
        load()
    }
    static let shared = AccountStore()

    // MARK: 等级计算
    /// 两条轨取较高者（1..9）
    static func levelOf(days: Int, invites: Int) -> Int {
        var d = 1
        for (i, threshold) in levelDays.enumerated() where days >= threshold { d = i + 1 }
        var v = 1
        for (i, threshold) in levelInvites.enumerated() where invites >= threshold { v = i + 1 }
        return max(d, v)
    }

    // MARK: 权益判定
    func has(_ perk: String) -> Bool {
        if perks.contains(perk) { return true }
        guard let need = Self.perkLevel[perk] else { return false }
        return level >= need
    }

    func themeUnlocked(_ theme: String) -> Bool {
        if let need = Self.themeLock[theme] { return level >= need }
        return true
    }

    /// 服务端下发权益：合并取并集，只增不减（确权不溯及既往）。
    func mergeServer(level: Int?, perks: [String]?, name: String?,
                     days: Int?, invites: Int?, inviteCode: String?) {
        if let level = level { self.level = max(1, min(9, level)) }
        if let perks = perks { self.perks.formUnion(perks) }
        if let name = name { self.accName = name }
        if let days = days { self.totalDays = days }
        if let invites = invites { self.inviteCount = invites }
        if let inviteCode = inviteCode { self.inviteCode = inviteCode }
        persist()
    }

    // MARK: 持久化
    private func load() {
        level = ud.integer(forKey: k("level"))
        if level == 0 { level = 1 }
        accName = ud.string(forKey: k("accName")) ?? ""
        totalDays = ud.integer(forKey: k("totalDays"))
        streakDays = ud.integer(forKey: k("streakDays"))
        inviteCount = ud.integer(forKey: k("inviteCount"))
        inviteCode = ud.string(forKey: k("inviteCode")) ?? ""
        lastActiveDate = ud.string(forKey: k("lastActiveDate")) ?? ""
        if let arr = ud.stringArray(forKey: k("rewards")) { perks = Set(arr) }
    }

    private func persist() {
        ud.set(level, forKey: k("level"))
        ud.set(accName, forKey: k("accName"))
        ud.set(totalDays, forKey: k("totalDays"))
        ud.set(streakDays, forKey: k("streakDays"))
        ud.set(inviteCount, forKey: k("inviteCount"))
        ud.set(inviteCode, forKey: k("inviteCode"))
        ud.set(lastActiveDate, forKey: k("lastActiveDate"))
        ud.set(Array(perks), forKey: k("rewards"))
        objectWillChange.send()
    }

    private func k(_ field: String) -> String { kPrefix + field }
}
