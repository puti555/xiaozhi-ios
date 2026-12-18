import Foundation

/// 本机稳定身份。
/// 服务器（xiaozhi OTA）会校验设备标识必须是合法 MAC 格式，传 UUID 会直接回
/// "Invalid MAC address"，所以这里生成一个本地管理位固定为 1 的单播 MAC，
/// 存进 UserDefaults：覆盖安装不变，卸载重装才变（会需要重新绑定）。
final class DeviceIdentity {
    static let shared = DeviceIdentity()

    private let ud = UserDefaults.standard
    private let kDeviceId = "idvMac"
    private let kClientId = "clientId"

    private init() {
        // CI 自检：允许用已绑定测试设备的标识覆盖（只在设置了环境变量时生效）
        let env = ProcessInfo.processInfo.environment
        if let v = env["XZ_TEST_DEVICE_ID"], !v.isEmpty { ud.set(v, forKey: kDeviceId) }
        if let v = env["XZ_TEST_CLIENT_ID"], !v.isEmpty { ud.set(v, forKey: kClientId) }
    }

    /// 形如 "02:1A:3C:5E:7F:9B"
    var deviceId: String {
        if let v = ud.string(forKey: kDeviceId), !v.isEmpty { return v }
        let v = Self.makeMac()
        ud.set(v, forKey: kDeviceId)
        return v
    }

    var clientId: String {
        if let v = ud.string(forKey: kClientId), !v.isEmpty { return v }
        let v = UUID().uuidString.lowercased()
        ud.set(v, forKey: kClientId)
        return v
    }

    private static func makeMac() -> String {
        var b = [UInt8](repeating: 0, count: 6)
        let u = UUID().uuid
        withUnsafeBytes(of: u) { raw in
            for i in 0..<6 { b[i] = raw[i] }
        }
        // 第 6 位=0 单播；第 7 位=1 本地管理地址
        b[0] = (b[0] & 0xFC) | 0x02
        return b.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
