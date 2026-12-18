import SwiftUI

@main
struct XzDaoDaoApp: App {
    init() {
        // CI 自检开关：只要真的跑通一次 Opus 编解码，日志里就会留下 OPUS-SELFTEST OK
        if ProcessInfo.processInfo.environment["XZ_SELFTEST"] == "1" {
            NSLog("OPUS-SELFTEST %@", OpusCodec.selfTest())
            NSLog("UPLINK-SELFTEST %@", AudioEngine().selfTestUplink())
            // 心跳：CI 用它判断"活满 15 秒没闪退"，比 launchctl 取名可靠
            var beat = 0
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { t in
                beat += 1
                NSLog("XZ-ALIVE %d", beat)
                if beat > 20 { t.invalidate() }
            }
        }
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
