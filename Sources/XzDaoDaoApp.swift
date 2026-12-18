import SwiftUI

@main
struct XzDaoDaoApp: App {
    init() {
        // 开机自助恢复：按设备标识反查已绑卡密与权益并集。
        CloudClient.shared.redeemVerify(action: "probe", code: "", name: "") { res in
            if case .success(let json) = res {
                let growth = json["growth"] as? [String: Any]
                AccountStore.shared.mergeServer(
                    level: json["level"] as? Int,
                    perks: json["perks"] as? [String],
                    name: json["name"] as? String,
                    days: growth?["days"] as? Int,
                    invites: growth?["invites"] as? Int,
                    inviteCode: nil
                )
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .preferredColorScheme(.dark)
        }
    }
}
