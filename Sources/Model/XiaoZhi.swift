import Foundation
import SwiftUI
import WebKit

struct NoticeAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let quitButton: Bool
}

/// 小智客户端核心：OTA 取配置 → wss 长连接 → Opus 双向语音 → 字幕/动作下发给形象页。
@MainActor
final class XiaoZhi: ObservableObject {

    // 官方（虾哥）服务端
    static let tenclassOTA = "https://api.tenclass.net/xiaozhi/ota/"
    static let tenclassWS  = "wss://api.tenclass.net/xiaozhi/v1/"

    // MARK: - 设置（持久化）

    @Published var wsAddr: String { didSet { d.set(wsAddr, forKey: "xz.wsAddr") } }
    @Published var otaAddr: String { didSet { d.set(otaAddr, forKey: "xz.otaAddr") } }
    @Published var macAddr: String { didSet { d.set(macAddr, forKey: "xz.macAddr") } }
    @Published var volume: Double {
        didSet {
            d.set(volume, forKey: "xz.volume")
            audio.volume = Float(volume)
        }
    }
    @Published var realTimeMode: Bool { didSet { d.set(realTimeMode, forKey: "xz.realtime") } }
    @Published var useTenclass: Bool { didSet { d.set(useTenclass, forKey: "xz.tenclass") } }
    @Published var activationInput: String { didSet { d.set(activationInput, forKey: "xz.activation") } }

    // MARK: - 运行状态

    @Published var connected = false
    @Published var connecting = false
    @Published var isSpeaking = false
    @Published var isCapturing = false
    @Published var statusText = "按按钮开始说话"
    @Published var assistantText = ""
    @Published var userText = ""
    @Published var emotion = ""
    @Published var level: Float = 0
    @Published var deviceCode = ""
    private var activationChallenge = ""
    private var activateTask: Task<Void, Never>?
    @Published var showSettings = false
    @Published var alert: NoticeAlert?
    @Published var lastError = ""

    weak var webView: WKWebView?

    private let d = UserDefaults.standard
    private let audio = AudioIO()
    private let codec = OpusCodec()
    private var session: URLSession!
    private var ws: URLSessionWebSocketTask?
    private let wsDelegate = WSDelegate()
    /// 服务端对握手细节（大小写 / 是否带 Authorization）可能挑剔：连续秒断就换一种发法，哪种能稳住就用哪种
    private var wsVariant = UserDefaults.standard.integer(forKey: "xz.wsVariant")
    private var quickFailStreak = 0
    /// 服务端说"没绑定码"（认为已绑定）却每次都掐线的次数
    @Published var staleBindCount = 0
    private var openedAt: Date?
    private var receiveTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var sessionId = ""
    private var token = ""
    private var downRate: Double = 16000
    private var autoRestart = false
    private var started = false
    private var stoppedByUser = false
    private var retryScheduled = false
    private var lastAnnouncementTs: Int

    // MARK: - MQTT + UDP 传输（官方服务端唯一还开着的语音通道）

    private var mqtt: MqttLink?
    private var udp: UdpAudioLink?
    private var mqttCreds: MqttLink.Creds?
    private var wsFallbackURL = ""
    private var udpUp = false
    /// 语音通道方式：0=自动（先 MQTT，失败再退 WebSocket）1=只用 MQTT 2=只用 WebSocket
    @Published var transportMode: Int {
        didSet { d.set(transportMode, forKey: "xz.transport") }
    }
    @Published var transportLabel = ""
    /// 上行/下行音频帧计数：界面直接显示，用户一眼能看出"到底有没有在发/收"
    @Published var upFrames = 0
    @Published var downFrames = 0
    @Published var selfTesting = false
    /// 启动参数 -XZSelfTest：CI 用它在无麦克风环境里自动跑一遍整条音频链
    private var autoSelfTestPending =
        ProcessInfo.processInfo.arguments.contains("-XZSelfTest")
        || ProcessInfo.processInfo.environment["XZ_SELFTEST"] == "1"
    @Published var micNote = ""

    init() {
        let ud = UserDefaults.standard
        wsAddr = ud.string(forKey: "xz.wsAddr") ?? Self.tenclassWS
        otaAddr = ud.string(forKey: "xz.otaAddr") ?? Self.tenclassOTA
        let savedMac = ud.string(forKey: "xz.macAddr") ?? DeviceIdentity.shared.deviceId
        macAddr = DeviceIdentity.isValidMac(savedMac) ? savedMac : DeviceIdentity.makeMac()
        let v = ud.object(forKey: "xz.volume") as? Double
        volume = v ?? 1.0
        realTimeMode = (ud.object(forKey: "xz.realtime") as? Bool) ?? true
        useTenclass = (ud.object(forKey: "xz.tenclass") as? Bool) ?? true
        activationInput = ud.string(forKey: "xz.activation") ?? ""
        lastAnnouncementTs = ud.integer(forKey: "xz.announcementTs")
        transportMode = ud.object(forKey: "xz.transport") as? Int ?? 0

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 20
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg, delegate: wsDelegate, delegateQueue: nil)

        audio.volume = Float(volume)
        audio.onFrame = { [weak self] data in
            Task { @MainActor in self?.sendBinary(data) }
        }
        audio.onSpeechEnd = { [weak self] in
            Task { @MainActor in self?.handleSpeechEnd() }
        }
        audio.onMicIssue = { [weak self] msg in
            Task { @MainActor in
                self?.statusText = msg
                self?.lastError = msg
                self?.isCapturing = false
            }
        }
        audio.onLevel = { [weak self] v in
            Task { @MainActor in self?.level = v }
        }
    }

    // MARK: - 对外动作

    func start() {
        guard !started else { return }
        XZLog("XZ-APP 启动 mac=\(macAddr) ota=\(effectiveOTA) ws=\(effectiveWS) tenclass=\(useTenclass)")
        started = true
        stoppedByUser = false
        audio.activateSession()
        audio.ensureMic { _ in }        // 启动就把麦克风权限问掉，别等按按钮时才弹
        Task { await ota() }
    }

    /// 把本机当成一台全新设备：新 MAC + 新 Client-Id，需要重新绑一次验证码
    func becomeNewDevice() {
        activateTask?.cancel(); activateTask = nil
        DeviceIdentity.shared.reset()
        let newMac = DeviceIdentity.shared.deviceId
        macAddr = newMac
        d.removeObject(forKey: "xz.macAddr")
        deviceCode = ""
        staleBindCount = 0
        XZLog("XZ-APP 重置为新设备 mac=\(newMac)")
        restart()
    }

    func restart() {
        stoppedByUser = false
        teardownSocket()
        Task { await ota() }
    }

    func stop() {
        stoppedByUser = true
        activateTask?.cancel(); activateTask = nil
        retryTask?.cancel(); retryTask = nil
        retryScheduled = false
        audio.shutdown()
        teardownSocket()
        statusText = "已断开"
    }

    /// 点一下麦克风：没连上就先连；正在说话就打断；否则开始/结束聆听。
    func tapMic() {
        if isSpeaking {
            abortSpeaking()
            return
        }
        if !connected {
            statusText = "连接服务器…"
            restart()
            return
        }
        if isCapturing {
            endListening(sendStop: true)
        } else {
            beginListening()
        }
    }

    // MARK: - OTA

    private var effectiveOTA: String {
        (useTenclass ? Self.tenclassOTA : otaAddr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var effectiveWS: String {
        (useTenclass ? Self.tenclassWS : wsAddr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var otaInFlight = false

    func ota() async {
        guard !stoppedByUser else { return }
        if otaInFlight { return }
        otaInFlight = true
        defer { otaInFlight = false }
        connecting = true
        if deviceCode.isEmpty { statusText = "连接服务器…" }

        guard let url = URL(string: effectiveOTA) else {
            lastError = "OTA 地址不合法"
            statusText = lastError
            connecting = false
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Protocol-Version")
        req.setValue(macAddr.uppercased(), forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
        req.setValue("\(lastAnnouncementTs)", forHTTPHeaderField: "Announcement-TimeStamp")

        let body: [String: Any] = [
            "mac_address": macAddr.uppercased(),
            "application": ["name": "iOS-Zhh", "version": "1.0.0"],
            "board": ["type": "ios-zhh-wifi", "ip": "127.0.0.1", "mac": "ff:ff:ff:ff:ff:ff"]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let t0 = Date()
        do {
            let (data, resp) = try await session.data(for: req)
            XZLog(String(format: "XZ-OTA 用时 %.2fs", Date().timeIntervalSince(t0)))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            XZLog("XZ-OTA http=\(code) bytes=\(data.count) mac=\(macAddr)")

            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                lastError = "服务器返回无法解析（http \(code)）"
                statusText = lastError
                connecting = false
                scheduleRetry(5)
                return
            }

            XZLog("XZ-OTA 返回字段=\(obj.keys.sorted().joined(separator: ",")) 有绑定码=\(obj["activation"] != nil)")
            // 绑定码：显示出来，但不阻断连接尝试（没绑定时服务端会立刻挂断，绑好之后自动连上）
            if let act = obj["activation"] as? [String: Any] {
                let c = (act["code"] as? String) ?? (act["challenge"] as? String) ?? ""
                if !c.isEmpty {
                    XZLog("XZ-OTA 未绑定 验证码=\(c)")
                    deviceCode = c
                    activationChallenge = (act["challenge"] as? String) ?? ""
                    statusText = "请登录控制台输入验证码：\(c)"
                    startActivationPolling()
                }
            }

            // 公告
            if let ann = obj["announcement"] as? [String: Any] {
                let ts = ann["timestamp"] as? Int ?? 0
                let always = ann["always_show"] as? Bool ?? false
                let title = ann["title"] as? String ?? "公告"
                let desc = ann["desc"] as? String ?? ""
                if (always || ts != lastAnnouncementTs) && !desc.isEmpty {
                    lastAnnouncementTs = ts
                    d.set(ts, forKey: "xz.announcementTs")
                    alert = NoticeAlert(title: title, message: desc, quitButton: false)
                }
            }

            // 强制更新
            if let fw = obj["firmware"] as? [String: Any],
               let ver = fw["version"] as? String,
               let force = fw["force"] as? Bool, force {
                alert = NoticeAlert(title: "发现新版本 \(ver)", message: "请更新后再使用。", quitButton: true)
            }

            if let wsObj = obj["websocket"] as? [String: Any],
               let wsURL = wsObj["url"] as? String, !wsURL.isEmpty {
                token = wsObj["token"] as? String ?? ""
                wsFallbackURL = wsURL
            }

            // MQTT 凭据：官方服务端现在把语音控制放在这条通道上（WebSocket 会被它自己 1.1 秒掐掉）
            if let mo = obj["mqtt"] as? [String: Any],
               let ep = mo["endpoint"] as? String, !ep.isEmpty,
               let cid = mo["client_id"] as? String, !cid.isEmpty,
               let usr = mo["username"] as? String,
               let pwd = mo["password"] as? String {
                let port = UInt16(truncatingIfNeeded: (mo["port"] as? Int) ?? 8883)
                mqttCreds = MqttLink.Creds(host: ep,
                                           port: port == 0 ? 8883 : port,
                                           clientId: cid,
                                           username: usr,
                                           password: pwd,
                                           publishTopic: (mo["publish_topic"] as? String) ?? "device-server",
                                           useTLS: true)
                XZLog("XZ-OTA 拿到 MQTT 凭据 \(ep):\(port) topic=\(mqttCreds?.publishTopic ?? "-")")
            }

            if !connected, !mqttIsBusy {
                let wantWS = (transportMode == 2) || (mqttCreds == nil)
                if wantWS {
                    if !wsFallbackURL.isEmpty { connect(wsFallbackURL) }
                } else {
                    connectMqtt()
                }
            } else if connected == false, wsFallbackURL.isEmpty, mqttCreds == nil {
                connecting = false
                if deviceCode.isEmpty {
                    lastError = "服务器未返回语音通道地址"
                    statusText = lastError
                }
                scheduleRetry(5)
            }
        } catch {
            let ns = error as NSError
            lastError = "连不上 \(url.host ?? "服务器")（\(ns.code)）\(ns.localizedDescription)"
            XZLog("XZ-OTA 失败 \(url.absoluteString) \(ns.domain)/\(ns.code) \(ns.localizedDescription)")
            statusText = lastError
            connecting = false
            scheduleRetry(5)
        }
    }

    /// 控制台里输完验证码后，靠这个轮询第一时间发现"绑定完成"，随即重新取配置并连上
    private func startActivationPolling() {
        guard activateTask == nil else { return }
        let otaBase = effectiveOTA.hasSuffix("/") ? effectiveOTA : effectiveOTA + "/"
        guard let url = URL(string: otaBase + "activate") else { return }
        XZLog("XZ-ACT 开始轮询绑定状态 \(url.absoluteString)")
        activateTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { return }
                if self.stoppedByUser || self.deviceCode.isEmpty { break }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 15
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(self.macAddr.uppercased(), forHTTPHeaderField: "Device-Id")
                req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
                req.setValue("1", forHTTPHeaderField: "Activation-Version")
                req.setValue("1", forHTTPHeaderField: "Protocol-Version")
                req.httpBody = Data("{}".utf8)
                do {
                    let (data, resp) = try await self.session.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    let body = String(data: data, encoding: .utf8) ?? ""
                    XZLog("XZ-ACT http=\(code) \(body.prefix(120))")
                    if code == 200 {
                        XZLog("XZ-ACT 绑定完成，重新取配置")
                        self.deviceCode = ""
                        self.activateTask = nil
                        await self.ota()
                        return
                    }
                } catch {
                    XZLog("XZ-ACT 失败 \(error.localizedDescription)")
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            self?.activateTask = nil
        }
    }

    /// 失败/未绑定时的自动重试（3~5 秒一次，直到连上或用户手动断开）
    private func scheduleRetry(_ seconds: UInt64) {
        guard !stoppedByUser, !retryScheduled else { return }
        retryScheduled = true
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard let self = self else { return }
            self.retryScheduled = false
            if Task.isCancelled || self.stoppedByUser { return }
            if self.connected { return }
            await self.ota()
        }
    }

    // MARK: - MQTT + UDP 传输

    private var mqttIsBusy: Bool { mqtt != nil }

    private func connectMqtt() {
        guard let creds = mqttCreds else {
            if !wsFallbackURL.isEmpty { connect(wsFallbackURL) }
            return
        }
        teardownSocket()
        connecting = true
        let link = MqttLink(creds: creds)
        mqtt = link
        transportLabel = "MQTT"
        XZLog("XZ-MQTT 开始连接 \(creds.host)")

        link.onReady = { [weak self] in
            Task { @MainActor in self?.sendUdpHello() }
        }
        link.onMessage = { [weak self] topic, data in
            let text = String(data: data, encoding: .utf8) ?? ""
            Task { @MainActor in
                guard let self = self, self.mqtt === link else { return }
                _ = topic
                self.handleJSON(text)
            }
        }
        link.onClosed = { [weak self] why in
            Task { @MainActor in
                guard let self = self, self.mqtt === link else { return }
                self.lastError = "MQTT \(why)"
                self.handleDisconnect()
            }
        }
        link.start()
    }

    /// 只在 UDP 通道上说话：hello 用 version 3 + transport=udp，服务端回 hello 里带 udp.key/nonce
    private func sendUdpHello() {
        let hello: [String: Any] = [
            "type": "hello",
            "version": 3,
            "transport": "udp",
            "features": ["mcp": true, "mcp_20260728": true, "udp_probe": true, "aec": false, "glyph_push": false],
            "audio_params": ["format": "opus", "sample_rate": 16000, "channels": 1, "frame_duration": 60]
        ]
        sendJSON(hello)
        XZLog("XZ-MQTT hello(v3,udp) 已发")
    }

    private func openUdp(_ obj: [String: Any]) {
        guard let u = obj["udp"] as? [String: Any],
              let host = u["server"] as? String,
              let port = u["port"] as? Int,
              let keyHex = u["key"] as? String,
              let nonceHex = u["nonce"] as? String,
              let key = Data(hex: keyHex), let nonce = Data(hex: nonceHex),
              key.count == 16, nonce.count == 16 else {
            XZLog("XZ-UDP hello 里没有可用的 udp 参数")
            return
        }
        udp?.stop()
        let link = UdpAudioLink(params: .init(host: host, port: UInt16(truncatingIfNeeded: port), key: key, nonce: nonce))
        udp = link
        udpUp = true
        link.onAudio = { [weak self] payload, _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.downFrames += 1
                self.handleAudio(payload)
            }
        }
        link.onClosed = { [weak self] why in
            Task { @MainActor in
                guard let self = self else { return }
                self.udpUp = false
                XZLog("XZ-UDP 关闭 \(why)")
                if why.contains("无响应") {
                    self.statusText = "音频通道不通（UDP 被挡）—— 换 Wi-Fi 再试"
                    self.lastError = "UDP 8800 段无响应，多为运营商 4G 挡 UDP"
                    self.connected = false
                    self.teardownSocket()
                    if !self.stoppedByUser { self.scheduleRetry(6) }
                }
            }
        }
        link.onHealthy = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                XZLog("XZ-通道 UDP 探测通过，可以说话了")
                self.statusText = "按按钮开始说话"
                self.lastError = ""
                if self.autoSelfTestPending {
                    self.autoSelfTestPending = false
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    XZLog("XZ-TEST 由启动参数触发自动自检")
                    self.selfTest()
                }
            }
        }
        link.start()
        transportLabel = "MQTT+UDP"
        XZLog("XZ-UDP 参数到位 \(host):\(port)")
    }

    // MARK: - WebSocket

    private func connect(_ serverURL: String) {
        teardownSocket()

        var base = serverURL
        if !base.contains("/xiaozhi/v1") && useTenclass { base = Self.tenclassWS }
        var comps = URLComponents(string: base)
        var items = comps?.queryItems ?? []
        let queryDeviceId = (wsVariant == 2)
            ? macAddr.replacingOccurrences(of: ":", with: "").lowercased()
            : macAddr.uppercased()
        items.append(URLQueryItem(name: "device-id", value: queryDeviceId))
        items.append(URLQueryItem(name: "client-id", value: DeviceIdentity.shared.clientId))
        if !token.isEmpty { items.append(URLQueryItem(name: "token", value: token)) }
        comps?.queryItems = items
        guard let url = comps?.url else {
            lastError = "语音通道地址不合法"
            statusText = lastError
            connecting = false
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        // 变体 1/2 只是发送细节差异，协议内容完全一样
        if wsVariant != 1, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("1", forHTTPHeaderField: "Protocol-Version")
        req.setValue(macAddr.uppercased(), forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")

        let task = session.webSocketTask(with: req)
        ws = task
        wsDelegate.host = url.host ?? ""
        wsDelegate.onOpen = { [weak self] in
            self?.openedAt = Date()
            self?.quickFailStreak = 0
        }
        task.resume()
        XZLog("XZ-WS 连接 \(url.host ?? "") token=\(token.isEmpty ? "无" : "有") 变体=\(wsVariant) device-id=\(queryDeviceId)")

        sendText("{\"type\":\"hello\",\"version\": 1,\"transport\":\"websocket\",\"audio_params\":{\"format\":\"opus\", \"sample_rate\":16000, \"channels\":1, \"frame_duration\":60}}")

        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { return }
                self?.ws?.sendPing { _ in }
            }
        }
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            guard let ws = ws else { return }
            do {
                let msg = try await ws.receive()
                switch msg {
                case .string(let s):
                    handleJSON(s)
                case .data(let data):
                    handleAudio(data)
                @unknown default:
                    break
                }
            } catch {
                // 自己这边主动拆除（ws 已置空）导致的取消不算断开，避免误触发重连
                if self.ws == nil { return }
                XZLog("XZ-WS 断开: \(error.localizedDescription) code=\((error as NSError).code) dom=\((error as NSError).domain)")
                handleDisconnect()
                return
            }
        }
    }

    private func handleDisconnect() {
        connected = false
        isSpeaking = false
        isCapturing = false
        audio.stopCapture()
        audio.stopPlayback()
        evaluateJS("window.xz && window.xz.setSpeaking(false)")
        teardownSocket()
        if !stoppedByUser {
            // 秒断（连上不到 2 秒就被掐）连续发生，说明服务端不吃这种握手细节，换一种再试
            let lived = openedAt.map { Date().timeIntervalSince($0) } ?? -1
            let quick = openedAt != nil && lived < 2.0
            openedAt = nil
            if quick {
                if deviceCode.isEmpty { staleBindCount += 1 }
                quickFailStreak += 1
                if quickFailStreak >= 2 {
                    wsVariant = (wsVariant + 1) % 3
                    UserDefaults.standard.set(wsVariant, forKey: "xz.wsVariant")
                    quickFailStreak = 0
                    XZLog("XZ-WS 连续秒断，改用握手变体 \(wsVariant)")
                    statusText = connected ? statusText : (deviceCode.isEmpty ? "连接已断开，正在重连…（换握手方式 \(wsVariant)）" : statusText)
                    scheduleRetry(2)
                    return
                }
            }
            if deviceCode.isEmpty { statusText = "连接已断开，正在重连…" }
            scheduleRetry(8)
        }
    }

    private func teardownSocket() {
        receiveTask?.cancel(); receiveTask = nil
        keepAliveTask?.cancel(); keepAliveTask = nil
        ws?.cancel(with: .goingAway, reason: nil)
        ws = nil
        udp?.stop(); udp = nil
        udpUp = false
        mqtt?.stop(); mqtt = nil
        connecting = false
    }

    private func sendText(_ s: String) {
        if let m = mqtt {
            m.publish(s)
            return
        }
        ws?.send(.string(s)) { err in
            if let err = err { XZLog("XZ-WS 发送失败: \(err.localizedDescription)") }
        }
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        sendText(s)
    }

    private func sendBinary(_ data: Data) {
        guard connected else { return }
        if let u = udp {
            u.send(opus: data, timestamp: UInt32(ProcessInfo.processInfo.systemUptime * 1000))
            upFrames += 1
            return
        }
        ws?.send(.data(data)) { _ in }
    }

    // MARK: - 下行消息

    private func handleAudio(_ packet: Data) {
        audio.play(opus: packet, codec: codec, sampleRate: downRate)
    }

    private func handleJSON(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let type = obj["type"] as? String ?? ""

        switch type {
        case "hello":
            connected = true
            connecting = false
            retryScheduled = false
            deviceCode = ""
            sessionId = obj["session_id"] as? String ?? ""
            if let p = obj["audio_params"] as? [String: Any],
               let rate = p["sample_rate"] as? Double { downRate = rate }
            statusText = "按按钮开始说话"
            if mqtt != nil, obj["udp"] != nil { openUdp(obj) }
            XZLog("XZ-通道 已连接(\(transportLabel)) session=\(sessionId)")

        case "stt":
            userText = obj["text"] as? String ?? ""

        case "tts":
            handleTTS(obj)

        case "llm":
            handleLLM(obj)

        case "iot", "mcp":
            break

        case "goodbye":
            connected = false
            teardownSocket()
            statusText = "会话结束，正在重连…"
            if !stoppedByUser { scheduleRetry(8) }

        default:
            XZLog("XZ-WS 收到未知类型: \(type)")
        }
    }

    private func handleTTS(_ obj: [String: Any]) {
        let state = obj["state"] as? String ?? ""
        let text = obj["text"] as? String ?? ""
        switch state {
        case "start":
            if let p = obj["audio_params"] as? [String: Any],
               let rate = p["sample_rate"] as? Double {
                downRate = rate
            }
            watchdogTask?.cancel()
            isSpeaking = true
            evaluateJS("window.xz && window.xz.setSpeaking(true)")
            statusText = "正在回答…"
        case "sentence_start":
            if !text.isEmpty { assistantText += text }
        case "stop":
            isSpeaking = false
            evaluateJS("window.xz && window.xz.setSpeaking(false)")
            statusText = "按按钮开始说话"
            if realTimeMode, autoRestart {
                autoRestart = false
                scheduleAutoListen()
            }
        default:
            break
        }
    }

    private func handleLLM(_ obj: [String: Any]) {
        let emo = obj["emotion"] as? String ?? ""
        if !emo.isEmpty {
            emotion = emo
            evaluateJS("window.xz && window.xz.motion('TapBody')")
        }
        if let t = obj["text"] as? String, !t.isEmpty {
            assistantText += t
        }
    }

    // MARK: - 自检（不依赖麦克风）

    /// 直接往 UDP 上行灌一段正弦测试音，看服务端是否回语音。
    /// 这条路一旦通，就证明"连接 + 音频上行 + 下行播放"整条链是好的，剩下的问题只可能在麦克风采集。
    func selfTest() {
        guard connected, udp != nil else {
            statusText = "还没连上，等左上角变绿点再自检"
            return
        }
        guard !selfTesting else { return }
        selfTesting = true
        upFrames = 0
        downFrames = 0
        assistantText = ""
        userText = ""
        audio.stopPlayback()
        statusText = "自检中：发测试音（不用麦克风）…"
        sendJSON(["type": "listen", "state": "start", "mode": "manual"])

        var frames: [Data] = []
        var phase = 0.0
        let step = 2.0 * Double.pi * 440.0 / 16000.0
        for _ in 0..<25 {
            var s = [Int16](repeating: 0, count: 960)
            for i in 0..<960 {
                s[i] = Int16(sin(phase) * 9000)
                phase += step
            }
            let pcm = s.withUnsafeBytes { Data($0) }
            if let op = codec?.encode(pcm: pcm) { frames.append(op) }
        }
        XZLog("XZ-TEST 自检开始 帧=\(frames.count)")

        Task { [weak self] in
            guard let self = self else { return }
            for f in frames {
                self.sendBinary(f)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            self.sendJSON(["type": "listen", "state": "stop"])
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            let up = self.upFrames, down = self.downFrames, stt = self.userText
            XZLog("XZ-TEST 自检结束 up=\(up) down=\(down) stt=\(stt)")
            await MainActor.run {
                self.selfTesting = false
                if down == 0 && stt.isEmpty {
                    self.statusText = "自检：上行发了 \(up) 帧，服务端没回声音"
                } else {
                    self.statusText = "自检通过：上行 \(up) 帧 / 下行 \(down) 帧"
                }
            }
        }
    }

    /// 开始采集后 2.5 秒还一帧都没上来，就直接在界面上说清楚，别让人对着"请说话…"干等
    private func startMicWatchdog() {
        let base = upFrames
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self = self else { return }
            await MainActor.run {
                guard self.isCapturing else { return }
                if self.upFrames - base < 5 {
                    let perm = self.audio.micPermissionText
                    self.statusText = "麦克风没采到声音（\(perm)）"
                    XZLog("XZ-MIC 2.5s 无上行帧 权限=\(perm)")
                }
            }
        }
    }

    // MARK: - 聆听

    private func beginListening() {
        guard connected, !isCapturing else { return }
        sessionId = ""
        assistantText = ""
        userText = ""
        audio.stopPlayback()
        isCapturing = true
        statusText = "请说话…"
        sendJSON(["type": "listen", "state": "start", "mode": realTimeMode ? "realtime" : "manual"])
        audio.startCapture()
        startMicWatchdog()
    }

    private func endListening(sendStop: Bool) {
        guard isCapturing else { return }
        audio.stopCapture()
        isCapturing = false
        if sendStop {
            sendJSON(["type": "listen", "state": "stop"])
        }
        statusText = "正在思考…"
        startReplyWatchdog()
    }

    /// 服务器 12 秒没有任何回应就放行按钮，避免界面卡在「正在思考」。
    private func startReplyWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self = self else { return }
            if !self.isSpeaking && !self.isCapturing {
                self.statusText = "没有回应，点按钮重试"
                XZLog("XZ-WS 12s 无回应，放行")
            }
        }
    }

    private func handleSpeechEnd() {
        guard isCapturing, !isSpeaking else { return }
        autoRestart = true
        endListening(sendStop: true)
    }

    private func scheduleAutoListen() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.beginListening()
        }
    }

    private func abortSpeaking() {
        audio.stopPlayback()
        isSpeaking = false
        evaluateJS("window.xz && window.xz.setSpeaking(false)")
        sendJSON(["type": "abort"])
        if connected { beginListening() }
    }

    // MARK: - 形象页

    func evaluateJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func logState() -> String {
        "connected=\(connected) speaking=\(isSpeaking) capturing=\(isCapturing)"
    }
}


/// 记录 WebSocket 真实握手/关闭码，用来区分"连不上"与"连上被服务端踢"
final class WSDelegate: NSObject, URLSessionWebSocketDelegate {
    var host = ""
    var onOpen: (() -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol proto: String?) {
        XZLog("XZ-WS 握手成功 \(host) proto=\(proto ?? "-")")
        onOpen?()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        let r = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XZLog("XZ-WS 服务端关闭 code=\(closeCode.rawValue) reason=\(r)")
    }
}

extension Data {
    /// "0a1b2c…" 十六进制串转字节
    init?(hex: String) {
        let s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count % 2 == 0, !s.isEmpty else { return nil }
        var out = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let b = UInt8(s[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        self = out
    }
}
