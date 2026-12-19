import Foundation

/// 本机稳定身份。
/// xiaozhi OTA 要求设备标识是合法 MAC 格式，这里生成一个本地管理位为 1 的单播 MAC，
/// 存进 UserDefaults：覆盖安装不变，卸载重装才变（需要重新绑定）。
final class DeviceIdentity {
    static let shared = DeviceIdentity()

    private let ud = UserDefaults.standard
    private let kDeviceId = "xz.mac"
    private let kClientId = "xz.clientId"

    private init() {}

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

    func reset() {
        ud.removeObject(forKey: kDeviceId)
        ud.removeObject(forKey: kClientId)
    }

    static func makeMac() -> String {
        var b = [UInt8](repeating: 0, count: 6)
        let u = UUID().uuid
        withUnsafeBytes(of: u) { raw in
            for i in 0..<6 { b[i] = raw[i] }
        }
        // 第 6 位=0 单播；第 7 位=1 本地管理地址
        b[0] = (b[0] & 0xFC) | 0x02
        return b.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func isValidMac(_ s: String) -> Bool {
        let parts = s.split(separator: ":")
        guard parts.count == 6 else { return false }
        return parts.allSatisfy { p in p.count == 2 && UInt8(p, radix: 16) != nil }
    }
}
