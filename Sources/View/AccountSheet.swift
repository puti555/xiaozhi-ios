import SwiftUI

struct AccountSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var account = AccountStore.shared

    @State private var code = ""
    @State private var result = ""

    private let perkNames: [String: String] = [
        "all_theme": "全部内置主题", "btn_style": "全部按钮风格",
        "theme_store": "主题商店", "bg_color": "自定义背景色",
        "import_img": "导入本地图片", "import_font": "导入本地字体"
    ]

    var body: some View {
        PanelCard(title: "账号 · 等级", onClose: { dismiss() }) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Lv.\(account.level)")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(.goldSoft)
                    Spacer()
                    Text(account.accName.isEmpty ? "未设置昵称" : account.accName)
                        .foregroundColor(.white.opacity(0.85))
                }
                Text("累计 \(account.totalDays) 天 · 邀请 \(account.inviteCount) 人")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.65))
            }

            SectionBlock(title: "已得权益") {
                let perks = AccountStore.perkLevel.keys.filter { account.has($0) }
                if perks.isEmpty {
                    Text("暂无额外权益，使用与成长后逐步解锁。")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.6))
                } else {
                    ForEach(perks, id: \.self) { p in
                        Label(perkNames[p] ?? p, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.85))
                    }
                }
            }

            SectionBlock(title: "兑换卡密") {
                TextField("输入卡密或彩蛋口令", text: $code)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("兑换") { redeem() }
                        .buttonStyle(.borderedProminent)
                    if !result.isEmpty {
                        Text(result).font(.footnote).foregroundColor(.white.opacity(0.7))
                    }
                }
            }
        }
    }

    private func redeem() {
        CloudClient.shared.redeemVerify(action: "", code: code, name: "") { res in
            switch res {
            case .success(let json):
                let ok = json["ok"] as? Bool
                if ok == false {
                    result = json["msg"] as? String ?? "兑换未通过"
                    return
                }
                let growth = json["growth"] as? [String: Any]
                let level = json["level"] as? Int
                let perks = json["perks"] as? [String]
                let name = json["name"] as? String
                let days = growth?["days"] as? Int
                let invites = growth?["invites"] as? Int
                account.mergeServer(level: level, perks: perks, name: name,
                                    days: days, invites: invites, inviteCode: nil)
                result = json["msg"] as? String ?? "已兑换"
            case .failure:
                result = "网络异常，请稍后再试"
            }
        }
    }
}
