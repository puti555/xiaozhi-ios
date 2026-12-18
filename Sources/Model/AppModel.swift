import SwiftUI
import Combine

/// 连接状态（对齐安卓）。
enum ConnStatus: String {
    case idle, connecting, online, reconnecting, paused
}

/// 对话模式。
enum TalkMode: String {
    case manual, auto, realtime
}

/// 灯色（对齐安卓四色）。
enum Lamp: String {
    case green, pink, orange, gray
}

final class AppModel: ObservableObject {
    static let shared = AppModel()

    private let socket = VoiceSocket()
    /// 真 Opus 编解码；包没链好时退回占位实现，至少不崩。
    private let codec: AudioCodec = (OpusCodec() as AudioCodec?) ?? PlaceholderCodec()
    private let engine = AudioEngine()

    @Published var status: ConnStatus = .idle
    @Published var speaking = false
    @Published var listening = false
    /// 未绑定设备的 6 位验证码，非空时主页显示绑定面板
    @Published var pendingCode = ""
    @Published var mood = "calm"
    @Published var caption = "请稍等…"
    @Published var lamp: Lamp = .gray
    @Published var error: String = ""

    @Published var mode: TalkMode = .auto

    /// 默认 OTA 服务器地址：打包前从安卓真机 / 安装包读出解码后的默认地址填入（见 Mac 编译手册 3.1）。
    static let defaultOtaURL = "https://api.tenclass.net/xiaozhi/ota/"

    private var sessionToken = ""
    private var otaServer = ""
    private var activationChallenge = ""
    private var downlinkSR = AudioConst.sr
    private var watchdog: Timer?
    private var keepalive: Timer?

    private init() {
        socket.delegate = self
        engine.attach(codec: codec)
        engine.onBargeIn = { [weak self] in
            DispatchQueue.main.async { self?.handleBargeIn() }
        }
        mode = PreferencesStore.shared.autoTalk ? .auto : .manual
    }

    // MARK: - 会话入口
    /// 探测 OTA，取回地址后建连；server 为空走默认地址 / 本机缓存。
    func start(server: String) {
        let stored = PreferencesStore.shared.serverURL
        otaServer = server.isEmpty ? (stored.isEmpty ? Self.defaultOtaURL : stored) : server
        status = .connecting
        lamp = .orange
        OtaService.shared.probe(server: otaServer) { [weak self] res in
            guard let self = self else { return }
            NSLog("XZ-OTA ws=%@ act=%@ err=%@", res.wsUrl ?? "-", res.activationCode ?? "-", res.error ?? "-")
            if let code = res.activationCode, !code.isEmpty {
                // 未绑定设备：服务端只回验证码，直接连 websocket 会被立刻关闭。
                self.activationChallenge = res.challenge ?? ""
                self.pendingActivation(code: code, challenge: res.challenge ?? "")
            } else if let ws = res.wsUrl, !ws.isEmpty {
                self.sessionToken = res.token
                self.socket.connect(wsUrl: ws, token: res.token)
            } else {
                self.status = .idle
                self.lamp = .gray
                self.error = res.error ?? "连接失败"
            }
        }
    }

    /// 激活等待：轮询 /activate，200 后重连。
    private func pendingActivation(code: String, challenge: String) {
        status = .reconnecting
        lamp = .orange
        // 轮询由调用面板触发；此处仅记录验证码，等待用户在控制台绑定后点「我已绑定」重试。
        pendingCode = code
        error = ""
    }

    /// 设置页里显示的一句话状态（不暴露内部枚举名）
    var statusText: String {
        switch status {
        case .idle:       return error.isEmpty ? "未连接" : error
        case .connecting: return "连接中… \(otaServer)"
        case .online:     return "已连接 \(otaServer)"
        case .reconnecting: return error.isEmpty ? "重连中…" : error
        case .paused:     return "已暂停（连接保留）"
        }
    }

    func retryActivate() {
        OtaService.shared.activate(base: otaServer, challenge: activationChallenge) { [weak self] ok, code in
            guard let self = self else { return }
            NSLog("XZ-ACT ok=%d http=%d", ok ? 1 : 0, code)
            if ok { self.pendingCode = ""; self.start(server: self.otaServer) }
            else { self.error = "还没绑定成功，去 xiaozhi.me 输入验证码后再点一次" }
        }
    }

    func disconnect() {
        stopTimers()
        engine.stopMic()
        socket.disconnect()
        speaking = false
        listening = false
        status = .idle
        lamp = .gray
    }

    // MARK: - 麦克风手势（规格 10）
    /// 轻点：打断 / 开始听；未连上顺手拉起连接。
    func tapMic() {
        if status == .online {
            socket.sendAbort()
            toggleListen()
        } else {
            start(server: otaServer)
        }
    }

    /// 按住约 0.5s：暂停 / 继续，连接保留。
    func togglePause() {
        if status == .paused {
            status = .online
            lamp = speaking ? .green : .pink
        } else {
            status = .paused
            lamp = .gray
            listening = false
        }
    }

    /// 按住约 2s：强制重连。
    func forceReconnect() {
        socket.disconnect()
        start(server: otaServer)
    }

    private func toggleListen() {
        listening.toggle()
        if listening {
            socket.sendListen(state: "start", mode: mode.rawValue)
        } else {
            socket.sendListen(state: "stop", mode: mode.rawValue)
        }
    }

    // MARK: - 帧处理
    private func handleFrame(_ f: [String: Any]) {
        let type = f["type"] as? String ?? ""
        switch type {
        case "hello":
            socket.setReady(true)
            if let ap = f["audio_params"] as? [String: Any],
               let sr = ap["sample_rate"] as? Int { downlinkSR = sr }
            status = .online
            lamp = .pink
            startMicCapture()
            startTimers()
        case "goodbye":
            engine.stopMic()
            speaking = false
            listening = false
            status = .idle
            lamp = .gray
        case "stt":
            if let t = f["text"] as? String, !t.isEmpty { caption = t }
            kickWatchdog()
        case "llm":
            if let m = f["emotion"] as? String { mood = Self.mapMood(m) }
        case "tts":
            handleTts(f)
        case "listen":
            if let t = f["text"] as? String, !t.isEmpty { caption = t }
        case "alert":
            error = f["message"] as? String ?? ""
        default: break
        }
    }

    private func handleTts(_ f: [String: Any]) {
        guard let state = f["state"] as? String else { return }
        switch state {
        case "start":
            speaking = true
            lamp = .green
        case "sentence_start":
            if let t = f["text"] as? String, !t.isEmpty { caption = t }
        case "stop":
            speaking = false
            lamp = status == .paused ? .gray : .pink
        default: break
        }
    }

    /// 打断小智回复：上行 abort，停播放，切到聆听。
    private func handleBargeIn() {
        guard status == .online, speaking else { return }
        socket.sendAbort()
        speaking = false
        listening = true
        socket.sendListen(state: "start", mode: mode.rawValue)
        lamp = .pink
    }

    /// 开启麦克风采集：PCM 编码后上行。
    private func startMicCapture() {
        do {
            try engine.startMic { [weak self] pcm in
                guard let self = self, let opus = self.codec.encode(pcm: pcm) else { return }
                self.socket.sendAudio(opus)
            }
        } catch {
            self.error = "麦克风启动失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 保活 / 看门狗（规格 8.3）
    private func startTimers() {
        stopTimers()
        // 保活巡检 59s
        keepalive = Timer.scheduledTimer(withTimeInterval: 59, repeats: true) { [weak self] _ in
            self?.kickKeepalive()
        }
        kickWatchdog()
    }

    private func stopTimers() {
        watchdog?.invalidate(); watchdog = nil
        keepalive?.invalidate(); keepalive = nil
    }

    /// 告别轮 / 静默看门狗：63s 静默判定，队列有音频时重挂不误杀。
    private func kickWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 63, repeats: false) { [weak self] _ in
            guard let self = self, !self.speaking else { return }
            self.socket.sendListen(state: "start", mode: self.mode.rawValue)
        }
    }

    private func kickKeepalive() {
        if status == .online {
            socket.sendListen(state: "start", mode: mode.rawValue)
        }
    }

    /// 情绪归一化（对齐安卓 XzCore.mapMood），服务端可能下发短语或中文。
    private static func mapMood(_ e: String) -> String {
        let s = e.lowercased()
        if s.contains("laugh") || s.contains("funny") { return "laughing" }
        if s.contains("happy") || s.contains("joy") || s.contains("smile") || s.contains("loving")
            || s.contains("开心") || s.contains("高兴") { return "happy" }
        if s.contains("sad") || s.contains("sorrow") || s.contains("cry")
            || s.contains("难过") || s.contains("悲伤") { return "sad" }
        if s.contains("wronged") || s.contains("aggrieved") || s.contains("委屈") { return "wronged" }
        if s.contains("confident") || s.contains("cool") || s.contains("得意") || s.contains("自信") { return "confident" }
        if s.contains("embarrass") || s.contains("shy") || s.contains("尴尬") || s.contains("害羞") { return "embarrassed" }
        if s.contains("surprise") || s.contains("shock") || s.contains("惊讶") || s.contains("震惊") { return "surprised" }
        if s.contains("angry") || s.contains("生气") || s.contains("愤怒") { return "angry" }
        if s.contains("think") || s.contains("curious") || s.contains("confus")
            || s.contains("思考") || s.contains("疑惑") || s.contains("困惑") { return "thinking" }
        return "calm"
    }
}

// MARK: - VoiceSocketDelegate
extension AppModel: VoiceSocketDelegate {
    func socketDidOpen() {
        DispatchQueue.main.async {
            self.status = .online
            self.pendingCode = ""
            self.error = ""
            self.socket.sendHello()
        }
    }

    func socketDidClose(_ code: Int, reason: String) {
        DispatchQueue.main.async {
            self.stopTimers()
            self.speaking = false
            self.listening = false
            self.status = .reconnecting
            self.lamp = .orange
            self.error = "断开 \(code) \(reason)"
        }
    }

    func socketDidFail(_ message: String) {
        DispatchQueue.main.async {
            self.status = .reconnecting
            self.lamp = .orange
            self.error = message
        }
    }

    func socketText(_ frame: [String: Any]) {
        DispatchQueue.main.async { self.handleFrame(frame) }
    }

    func socketAudio(_ data: Data) {
        // 下行 Opus：解码后送音频引擎播放，采样率按 hello 帧 audio_params。
        DispatchQueue.main.async {
            self.engine.play(opus: data, sampleRate: self.downlinkSR)
        }
    }
}
