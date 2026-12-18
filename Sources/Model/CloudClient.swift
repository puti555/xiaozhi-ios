import Foundation

/// 云端网关（CloudBase）：兑换 / 权益 / 上报 / 版本清单。
/// 语音 WebSocket 不在本类，见 `VoiceSocket`。
final class CloudClient {
    static let shared = CloudClient()

    /// CloudBase 网关（规格 2.1）
    private let gw = "https://ytterbic-turtle-d6fynq1i4da32931-1381068246.ap-shanghai.app.tcloudbase.com"
    private let session = URLSession.shared

    private init() {}

    private var headers: [String: String] {
        [
            "Content-Type": "application/json",
            "Activation-Version": "1",
            "Device-Id": DeviceIdentity.shared.deviceId,
            "Client-Id": DeviceIdentity.shared.clientId,
            "User-Agent": "xiaozhi-ios/10.319",
            "Accept-Language": "zh-CN"
        ]
    }

    // MARK: - 兑换 / 权益
    /// action: probe / saveName / 空（兑换卡密）。字段对齐安卓：deviceId / appVersion。
    func redeemVerify(action: String, code: String, name: String,
                      completion: @escaping (Result<[String: Any], Error>) -> Void) {
        var body: [String: Any] = ["deviceId": DeviceIdentity.shared.deviceId,
                                    "appVersion": "10.319"]
        if !action.isEmpty { body["action"] = action }
        if !code.isEmpty { body["code"] = code }
        if !name.isEmpty { body["name"] = name }
        post(path: "/redeemVerify", body: body, completion: completion)
    }

    // MARK: - 事件上报
    func report(event: String, completion: @escaping (Bool) -> Void) {
        let body: [String: Any] = [
            "event": event,
            "deviceId": DeviceIdentity.shared.deviceId,
            "appVersion": "10.319",
            "platform": "ios",
            "level": AccountStore.shared.level
        ]
        post(path: "/report", body: body) { result in
            switch result {
            case .success: completion(true)
            case .failure: completion(false)
            }
        }
    }

    // MARK: - 版本清单
    func fetchUpdate(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        let url = URL(string: gw + "/update.json")!
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let task = session.dataTask(with: req) { data, _, err in
            Self.finish(data: data, err: err, completion: completion)
        }
        task.resume()
    }

    // MARK: - 内部
    private func post(path: String, body: [String: Any],
                      completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let url = URL(string: gw + path) else {
            completion(.failure(CloudError.badURL)); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            completion(.failure(error)); return
        }
        let task = session.dataTask(with: req) { data, _, err in
            Self.finish(data: data, err: err, completion: completion)
        }
        task.resume()
    }

    private static func finish(data: Data?, err: Error?,
                               completion: @escaping (Result<[String: Any], Error>) -> Void) {
        let result: Result<[String: Any], Error>
        if let err = err {
            result = .failure(err)
        } else if let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            result = .success(json)
        } else {
            result = .failure(CloudError.badPayload)
        }
        DispatchQueue.main.async { completion(result) }
    }
}

enum CloudError: Error {
    case badURL, badPayload
}
