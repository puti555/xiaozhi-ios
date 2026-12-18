import Foundation

/// 本机稳定身份：设备 ID / 客户端 ID，卸载重装或清数据后会变，需重新绑定。
/// 覆盖安装设备 ID 不变。
final class DeviceIdentity {
    static let shared = DeviceIdentity()

    private let ud = UserDefaults.standard
    private let kDeviceId = "idv"
    private let kClientId = "clientId"

    private init() {}

    var deviceId: String {
        if let v = ud.string(forKey: kDeviceId), !v.isEmpty { return v }
        let v = Self.makeId()
        ud.set(v, forKey: kDeviceId)
        return v
    }

    var clientId: String {
        if let v = ud.string(forKey: kClientId), !v.isEmpty { return v }
        let v = Self.makeId()
        ud.set(v, forKey: kClientId)
        return v
    }

    private static func makeId() -> String {
        return UUID().uuidString.lowercased()
    }
}
