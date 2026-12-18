import Foundation

/// OTA 探测：向服务器根 POST 协议协商，取回 websocket 地址 / token 或激活验证码。
/// 对齐安卓 XzCore.ota / activate。
final class OtaService {
    static let shared = OtaService()
    private let session = URLSession.shared
    private init() {}

    struct ProbeResult {
        var wsUrl: String?
        var token: String
        var activationCode: String?
        var challenge: String?
        var mqtt: MqttConfig?
        var error: String?
    }

    func probe(server: String, completion: @escaping (ProbeResult) -> Void) {
        let raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            completion(ProbeResult(token: "", error: "地址无效")); return
        }
        var urlString = raw.hasPrefix("http") ? raw : "https://" + raw
        if !urlString.hasSuffix("/") { urlString += "/" }
        guard let u = URL(string: urlString) else {
            completion(ProbeResult(token: "", error: "地址无效")); return
        }

        // 报文结构照官方 iOS 客户端：mac_address + application + board + protocol。
        // 服务器用 mac_address/Device-Id 建档案，格式不对就直接 4xx（Invalid MAC address）。
        let mac = DeviceIdentity.shared.deviceId
        let body: [String: Any] = [
            "mac_address": mac,
            "application": ["name": "iOS-Zhh", "version": "1.0.0"],
            "board": ["type": "ios-zhh-wifi", "ip": "127.0.0.1", "mac": "ff:ff:ff:ff:ff:ff"],
            "protocol": ["client": [
                "transport": ["websocket"],
                "audio": ["format": ["opus"], "sample_rate": 16000, "channels": 1, "frame_duration": 60]
            ]]
        ]
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Activation-Version")
        req.setValue(DeviceIdentity.shared.deviceId, forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
        req.setValue("xiaozhi-ios/10.319", forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let task = session.dataTask(with: req) { data, _, err in
            var res = ProbeResult(token: "", error: nil)
            if let err = err {
                res.error = err.localizedDescription
                DispatchQueue.main.async { completion(res) }
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                res.error = "响应解析失败"
                DispatchQueue.main.async { completion(res) }
                return
            }
            if let w = json["websocket"] as? [String: Any] {
                res.wsUrl = (w["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                res.token = w["token"] as? String ?? ""
            }
            if let act = json["activation"] as? [String: Any] {
                res.activationCode = (act["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                res.challenge = (act["challenge"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            }
            // 官方新通道：mqtt 块（endpoint/client_id/username/password/publish_topic）。
            // 服务器同时给 mqtt 与 websocket 时优先走 MQTT（websocket 通道已停用）。
            if let m = json["mqtt"] as? [String: Any],
               let ep = m["endpoint"] as? String, !ep.isEmpty,
               let cid = m["client_id"] as? String, !cid.isEmpty {
                res.mqtt = MqttConfig(
                    endpoint: ep,
                    clientId: cid,
                    username: m["username"] as? String ?? "",
                    password: m["password"] as? String ?? "",
                    publishTopic: (m["publish_topic"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "device-server"
                )
            }
            if res.wsUrl == nil && res.activationCode == nil && res.mqtt == nil {
                res.error = (json["message"] as? String) ?? (json["error"] as? String) ?? "服务器没下发可用通道"
            }
            DispatchQueue.main.async { completion(res) }
        }
        task.resume()
    }

    /// 轮询激活：200 已激活，202 仍等待，其余失败。
    func activate(base: String, challenge: String, completion: @escaping (Bool, Int) -> Void) {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        var b = trimmed.hasPrefix("http") ? trimmed : "https://" + trimmed
        if b.hasSuffix("/") { b.removeLast() }
        guard let url = URL(string: b + "/activate") else { completion(false, 0); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("1", forHTTPHeaderField: "Activation-Version")
        req.setValue(DeviceIdentity.shared.deviceId, forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
        if !challenge.isEmpty { req.setValue(challenge, forHTTPHeaderField: "Challenge") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [:])

        let task = session.dataTask(with: req) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { completion(err == nil && code == 200, code) }
        }
        task.resume()
    }
}

// MARK: - 语音 WebSocket
protocol VoiceSocketDelegate: AnyObject {
    func socketDidOpen()
    func socketDidClose(_ code: Int, reason: String)
    func socketDidFail(_ message: String)
    func socketText(_ frame: [String: Any])
    func socketAudio(_ data: Data)
}

/// 用 URLSessionWebSocketDelegate 的 didOpenWithProtocol 判握手完成（唯一可靠信号）。
/// 旧写法靠 sendPing 轮询猜连接好了没有——握手没完时 sendPing 会直接回
/// NSPOSIXErrorDomain 57「Socket 未连接」，这个错还会串到界面上。
final class VoiceSocket: NSObject {
    weak var delegate: VoiceSocketDelegate?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private(set) var sessionId: String = ""
    private var ready = false
    private var manualClose = false

    private let sr = 16000
    private let frameMs = 60

    func connect(wsUrl: String, token: String) {
        disconnect()
        guard let url = URL(string: wsUrl) else {
            delegate?.socketDidFail("websocket 地址无效"); return
        }
        manualClose = false
        var req = URLRequest(url: url)
        req.setValue("1", forHTTPHeaderField: "Protocol-Version")
        req.setValue(DeviceIdentity.shared.deviceId, forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let cfg = URLSessionConfiguration.default
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        let t = s.webSocketTask(with: req)
        session = s
        task = t
        ready = false
        sessionId = ""
        t.resume()
        listen(t)
        NSLog("XZ-WS CONNECT %@", wsUrl)
    }

    func disconnect() {
        manualClose = true
        sessionId = ""
        ready = false
        let t = task
        task = nil
        t?.cancel(with: .goingAway, reason: nil)
        let s = session
        session = nil
        s?.invalidateAndCancel()
    }

    // MARK: 收发
    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self = self, t === self.task else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let text):
                    self.handleText(text)
                case .data(let data):
                    self.delegate?.socketAudio(data)
                @unknown default: break
                }
                self.listen(t)
            case .failure(let err):
                // 真正的原因由 didCompleteWithError 统一报
                NSLog("XZ-WS RECVFAIL %@", err.localizedDescription)
            }
        }
    }

    private func handleText(_ text: String) {
        NSLog("XZ-WS FRAME %@", String(text.prefix(160)))
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let sid = json["session_id"] as? String, !sid.isEmpty { sessionId = sid }
        delegate?.socketText(json)
    }

    // MARK: 上行帧
    func sendHello() {
        let hello: [String: Any] = [
            "type": "hello", "version": 1, "transport": "websocket",
            "response_mode": "auto", "features": ["mcp": true],
            "audio_params": ["format": "opus", "sample_rate": sr,
                             "channels": 1, "frame_duration": frameMs]
        ]
        sendJSON(hello)
    }

    /// mode: manual / auto / realtime
    func sendListen(state: String, mode: String) {
        var frame: [String: Any] = ["type": "listen", "state": state, "mode": mode]
        if !sessionId.isEmpty { frame["session_id"] = sessionId }
        sendJSON(frame)
    }

    func sendAbort() {
        var frame: [String: Any] = ["type": "abort", "reason": "barge_in"]
        if !sessionId.isEmpty { frame["session_id"] = sessionId }
        sendJSON(frame)
    }

    func sendAudio(_ data: Data) {
        guard ready, let task = task else { return }
        task.send(.data(data)) { [weak self] err in
            if let err = err { self?.delegate?.socketDidFail(err.localizedDescription) }
        }
    }

    private func sendJSON(_ json: [String: Any]) {
        guard ready, let task = task,
              let data = try? JSONSerialization.data(withJSONObject: json),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] err in
            if let err = err { self?.delegate?.socketDidFail(err.localizedDescription) }
        }
    }

    func setReady(_ v: Bool) { ready = v }
}

extension VoiceSocket: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task else { return }
        ready = true
        NSLog("XZ-WS OPEN %@", `protocol` ?? "-")
        delegate?.socketDidOpen()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === task else { return }
        ready = false
        let r = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        NSLog("XZ-WS CLOSE code=%d reason=%@", closeCode.rawValue, r)
        delegate?.socketDidClose(closeCode.rawValue, reason: r)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task else { return }
        guard let error = error else { return }
        ready = false
        let ns = error as NSError
        NSLog("XZ-WS COMPLETE %@ %d %@", ns.domain, ns.code, ns.localizedDescription)
        if !manualClose { delegate?.socketDidFail(ns.localizedDescription) }
    }
}
