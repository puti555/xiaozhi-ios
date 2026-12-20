import AVFoundation
import SwiftUI
import Combine
import Network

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
    /// 官方现役通道：MQTT 信令 + UDP 加密语音（WebSocket 通道已被官方停用，回落用）。
    private let mqtt = MqttVoiceLink()
    private var usingMqtt = false
    private var selftestTimer: Timer?
    /// 真 Opus 编解码；包没链好时退回占位实现，至少不崩。
    private let codec: AudioCodec = (OpusCodec() as AudioCodec?) ?? PlaceholderCodec()
    private let engine = AudioEngine()

    @Published var status: ConnStatus = .idle
    @Published var speaking = false
    @Published var listening = false
    /// 未绑定设备的 6 位验证码，非空时主页显示绑定面板
    @Published var pendingCode = ""
    @Published var mood = "calm"
    @Published var caption = ""
    @Published var lamp: Lamp = .gray
    @Published var error: String = ""
    /// 最近一次真实连接的阶段流水（诊断面板展示，最多 12 条）
    @Published var linkStages: [String] = []
    /// 诊断三件套：已上行帧数、麦克风峰值、服务端回识别次数
    @Published var micFrames = 0
    @Published var micPeak: Double = 0
    @Published var sttCount = 0
    /// 下行诊断：UDP 收到的加密语音包数 / 成功入队播放的帧数 / 最后丢弃原因
    @Published var rxPackets = 0
    @Published var playFrames = 0
    @Published var lastDrop = ""
    /// UDP 原始包（收到就算）/ 头不合法包，用来区分「没到」和「到了解不开」
    @Published var udpRaw = 0
    @Published var udpBad = 0
    /// 网络自检
    let diag = NetDiagnostics.shared

    @Published var mode: TalkMode = .auto
    /// 最近收到的服务端帧类型（诊断用，不含内容）
    @Published var frameLog: [String] = []
    private var lastServerAt = Date()
    /// 每次收到服务端 hello（= 开了一轮新会话）就 +1，用来判断"新会话到底来没来"
    private var sessionEpoch = 0
    private var lastVoiceAt = Date.distantPast

    /// 默认 OTA 服务器地址：打包前从安卓真机 / 安装包读出解码后的默认地址填入（见 Mac 编译手册 3.1）。
    static let defaultOtaURL = "https://api.tenclass.net/xiaozhi/ota/"

    private var sessionToken = ""
    private(set) var otaServer = ""
    /// MQTT 连不上时用于回落 443 WebSocket（大叔版走的正是这条，运营商不拦 443）
    private var fallbackWsUrl = ""
    private var fallbackWsToken = ""
    /// 一旦确认 8883 被拦，本会话后续都优先走 443，不再反复撞墙
    /// 链路策略：照参考包（大叔版）——只走 wss 443，音频也从 WebSocket 二进制回来。
    /// 那个包里没有任何 UDP 代码；我们之前走 MQTT + UDP，文字能到、声音到不了。
    private var preferWs = true
    /// 443 是否已经试过并失败——试过就别再在两个通道之间来回跳
    private var wsTried = false
    /// 官方地址直连 wss（安卓版同款：不问 OTA、不带 token），失败再退回 OTA 流程
    private var triedDirectWs = false
    private var directTimer: Timer?
    static let officialWs = "wss://api.tenclass.net/xiaozhi/v1/"
    private var activationChallenge = ""
    private var downlinkSR = AudioConst.sr
    private var watchdog: Timer?
    private var keepalive: Timer?
    private var activateTimer: Timer?
    private var reconnectTimer: Timer?
    private var reconnectAttempts = 0
    private var startGen = 0
    /// 用户主动断开后不再自动重连；start() 会清掉这个标记。
    private var stopped = true
    private let pathMonitor = NWPathMonitor()

    private init() {
        socket.delegate = self
        mqtt.delegate = self
        mqtt.onStage = { [weak self] line in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.linkStages.append(line)
                if self.linkStages.count > 12 { self.linkStages.removeFirst(self.linkStages.count - 12) }
            }
        }
        engine.attach(codec: codec)
        engine.onBargeIn = { [weak self] in
            DispatchQueue.main.async { self?.handleBargeIn() }
        }
        engine.bargeEnabled = PreferencesStore.shared.autoBarge
        mode = PreferencesStore.shared.autoTalk ? .auto : .manual
        // 网络从断网/WiFi 切换中恢复时，立刻补一次连接，不用用户手点。
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            DispatchQueue.main.async {
                guard let self = self, !self.stopped, self.pendingCode.isEmpty,
                      self.status == .reconnecting else { return }
                NSLog("XZ-NET path satisfied, immediate reconnect")
                self.reconnectTimer?.invalidate()
                self.start(server: self.otaServer)
            }
        }
        pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    // MARK: - 会话入口
    /// 探测 OTA，取回地址后建连；server 为空走默认地址 / 本机缓存。
    func start(server: String) {
        stopped = false
        reconnectTimer?.invalidate()
        stopActivatePoll()
        let stored = PreferencesStore.shared.serverURL
        otaServer = server.isEmpty ? (stored.isEmpty ? Self.defaultOtaURL : stored) : server
        status = .connecting
        lamp = .orange
        linkStages.removeAll()
        startGen += 1
        let gen = startGen
        // 只留一条路，和安卓版/参考包一模一样：先问 OTA 拿 wss 地址与 token，再连那一条。
        // 每次连接前先把旧 socket 断干净——两条 socket 同时挂在同一设备上会被服务端互踢，
        // 表现就是"一直正在重连"，这是之前反复失败的真正原因。
        socket.disconnect()
        mqtt.disconnect()
        startOta(gen: gen)
    }

    private func startOta(gen: Int) {
        OtaService.shared.probe(server: otaServer) { [weak self] res in
            guard let self = self, gen == self.startGen else { return }
            NSLog("XZ-OTA ws=%@ mqtt=%@ act=%@ err=%@", res.wsUrl ?? "-", res.mqtt != nil ? "yes" : "-", res.activationCode ?? "-", res.error ?? "-")
            if let code = res.activationCode, !code.isEmpty {
                // 未绑定设备：服务端只回验证码，直接连会被立刻关闭。
                self.reconnectTimer?.invalidate()
                self.activationChallenge = res.challenge ?? ""
                self.pendingActivation(code: code, challenge: res.challenge ?? "")
            } else if let mq = res.mqtt, !self.preferWs {
                // 服务器实际开放的语音通道是 MQTT 8883；443 的 wss 会被服务端主动关闭。
                self.fallbackWsUrl = res.wsUrl ?? ""
                self.fallbackWsToken = res.token
                self.usingMqtt = true
                NSLog("XZ-LINK mqtt-first %@", mq.endpoint)
                self.mqtt.connect(cfg: mq)
            } else if let ws = res.wsUrl, !ws.isEmpty, self.preferWs {
                // 参考包同款：直接连 wss，建立前不碰 8883，免得同一设备会话被占。
                self.mqtt.disconnect()
                self.fallbackWsUrl = ws
                self.fallbackWsToken = res.token
                self.sessionToken = res.token
                self.usingMqtt = false
                self.wsTried = true
                NSLog("XZ-LINK ws-only %@", ws)
                self.socket.connect(wsUrl: ws, token: res.token)
            } else if let mq = res.mqtt {
                // 服务器同时下发 mqtt 与 websocket 时优先 MQTT（官方固件同样如此）
                self.fallbackWsUrl = res.wsUrl ?? ""
                self.fallbackWsToken = res.token
                self.usingMqtt = true
                self.mqtt.connect(cfg: mq)
            } else if let ws = res.wsUrl, !ws.isEmpty {
                self.usingMqtt = false
                self.sessionToken = res.token
                self.socket.connect(wsUrl: ws, token: res.token)
            } else {
                self.scheduleReconnect(detail: res.error ?? "连接失败")
            }
        }
    }

    /// 指数退避自动重连：每次都重新 OTA（MQTT 密码会轮换），3s 起步封顶 20s。
    private func scheduleReconnect(detail: String) {
        guard !stopped, pendingCode.isEmpty else { return }
        status = .reconnecting
        lamp = .orange
        reconnectAttempts += 1
        let delay = min(2.0 * pow(1.5, Double(reconnectAttempts - 1)), 8)
        let short = detail.count > 46 ? String(detail.prefix(46)) + "…" : detail
        error = "\(short)\n\(Int(delay)) 秒后自动重试"
        NSLog("XZ-RECONNECT #%d in %.1fs detail=%@", reconnectAttempts, delay, detail)
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self, !self.stopped else { return }
            self.start(server: self.otaServer)
        }
    }

    /// 未绑定：显示验证码，同时自己轮询 /activate（对齐官方固件流程）——
    /// 官方固件在用户去控制台输验证码期间，每 3 秒 POST 一次 `<OTA>/activate`（带 Challenge 头），
    /// 200 = 已激活，202 = 还没绑定。拿到 200 后再重新走一次 OTA，这次才会拿到可用的 websocket。
    /// 不能跳 /activate 直接重问 OTA，服务端认账前 websocket 会被秒关。
    private func pendingActivation(code: String, challenge: String) {
        status = .reconnecting
        lamp = .orange
        pendingCode = code
        error = ""
        startActivatePoll()
    }

    private func startActivatePoll() {
        activateTimer?.invalidate()
        pollActivate(manual: false)
        activateTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.pollActivate(manual: false)
        }
    }

    private func stopActivatePoll() {
        activateTimer?.invalidate()
        activateTimer = nil
    }

    private func pollActivate(manual: Bool) {
        guard !pendingCode.isEmpty else { stopActivatePoll(); return }
        OtaService.shared.activate(base: otaServer, challenge: activationChallenge) { [weak self] ok, http in
            guard let self = self else { return }
            NSLog("XZ-ACT ok=%d http=%d", ok ? 1 : 0, http)
            if ok {
                self.stopActivatePoll()
                self.pendingCode = ""
                self.activationChallenge = ""
                self.error = ""
                self.start(server: self.otaServer)
            } else if manual {
                // 没成也继续轮询，不打断
                NSLog("XZ-ACT 还没绑定成功 http=%d", http)
            }
        }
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

    /// 面板上的「我已输入验证码」：立刻问一次 /activate，成了就走 OTA 建连；
    /// 还没成也不着急，后台每 3 秒自动再问。
    func retryActivate() {
        error = ""
        pollActivate(manual: true)
    }

    func disconnect() {
        stopped = true
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        stopTimers()
        stopActivatePoll()
        engine.stopMic()
        socket.disconnect()
        mqtt.disconnect()
        selftestTimer?.invalidate(); selftestTimer = nil
        ttsGuard?.invalidate(); ttsGuard = nil
        speaking = false
        listening = false
        status = .idle
        lamp = .gray
    }

    // MARK: - 麦克风手势（规格 10）
    /// 轻点：打断 / 开始听；未连上顺手拉起连接。
    func tapMic() {
        if status == .online {
            // 点麦克风 = "我现在要说话"：打断正在说的话，确保处于聆听并真的在采集。
            // 以前这里会 toggle 成 stop，用户点一下就再也识别不到，表现正是"说话没反应"。
            sendAbort()
            engine.stopPlayback()      // 还挂着的排队块先掐掉，不然上行门控会把人声挡几秒
            speaking = false
            listening = true
            sendListen("start")
            lamp = .pink
            if !engine.running { startMicCapture() }
        } else {
            start(server: otaServer)
        }
    }

    /// 设置里「自动打断」开关变化时立刻生效（引擎每秒也会同步一次，这里是即时反馈）
    func applyBargeSetting(_ on: Bool) {
        engine.bargeEnabled = on
        if !on { engine.bargeLevelReset() }
    }

    /// 权限在弹窗里没给过时，主动要一次；用户允许了就把采集接上。
    func ensureMicPermission() {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .undetermined:
            session.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        if self.status == .online, !self.engine.running { self.startMicCapture() }
                    } else {
                        self.error = "麦克风没授权：到 设置 → 隐私与安全性 → 麦克风 打开「小智叨叨」"
                    }
                }
            }
        case .denied:
            error = "麦克风权限被关闭了：到 设置 → 隐私与安全性 → 麦克风 打开「小智叨叨」"
        default:
            break
        }
    }

    /// 主页给用户看的一句话（技术计数只放在自检面板里，别糊在脸上）
    var homeHint: String {
        switch status {
        case .online:
            if speaking { return "小智在说话…" }
            return listening ? "我在听，您说" : "点一下麦克风开始"
        case .connecting:  return "正在连接…"
        case .reconnecting: return "正在重连…"
        case .paused:      return "已暂停"
        case .idle:        return ""
        }
    }

    /// 诊断明细（只给自检面板看）：采集、上行、识别、下行、播放各多少
    var liveLine: String {
        guard status == .online else { return "" }
        let mic = engine.running ? "麦克风开" : "麦克风关"
        let vol = String(format: "%.2f", micPeak)
        var line = "\(mic) · 已传 \(micFrames) 段 · 音量 \(vol) · 识别 \(sttCount) 次"
        line += " · 收 \(rxPackets) 包 · 播 \(playFrames) 帧"
        if usingMqtt { line += " · UDP \(udpRaw)原始/\(udpBad)坏" }
        if playFrames == 0, !lastDrop.isEmpty { line += " · \(lastDrop)" }
        return line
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
        preferWs = true
        wsTried = false
        triedDirectWs = false
        socket.disconnect()
        mqtt.disconnect()
        start(server: otaServer)
    }

    private func toggleListen() {
        listening.toggle()
        sendListen(listening ? "start" : "stop")
    }

    // MARK: - 通道分发（MQTT 优先，WebSocket 回落）
    private func sendListen(_ state: String) {
        if usingMqtt { mqtt.sendListen(state: state, mode: mode.rawValue) }
        else { socket.sendListen(state: state, mode: mode.rawValue) }
    }

    private func sendAbort() {
        if usingMqtt { mqtt.sendAbort() } else { socket.sendAbort() }
    }

    private func sendAudio(_ opus: Data) {
        // 半双工：小智正在说的时候不把自己的声音送上去。
        // 以前一直上行，喇叭的声音被麦克风收回去，服务器听着像"用户在说话"，
        // 就把自己的回复掐了（关掉 App 里的自动打断也没用，那边是服务端在判）。
        guard status == .online else { return }
        // 说话就只是说话：它在出声的时候一个字节都不往上送；说完立刻切回聆听。
        // 聆听就只是聆听：只在聆听时上行。没有第二种情况。
        if speaking || engine.isSpeakingNow { return }
        if usingMqtt { mqtt.sendAudio(opus) } else { socket.sendAudio(opus) }
    }

    // MARK: - 帧处理
    private func handleFrame(_ f: [String: Any]) {
        let type = f["type"] as? String ?? ""
        lastServerAt = Date()
        var tag = type
        if let st = f["state"] as? String, !st.isEmpty { tag += "·" + st }
        frameLog.append(tag)
        if frameLog.count > 40 { frameLog.removeFirst(frameLog.count - 40) }
        switch type {
        case "hello":
            sessionEpoch += 1
            directTimer?.invalidate(); directTimer = nil
            if !usingMqtt { socket.setReady(true) }
            if let ap = f["audio_params"] as? [String: Any],
               let sr = ap["sample_rate"] as? Int { downlinkSR = sr }
            status = .online
            pendingCode = ""
            error = ""
            reconnectAttempts = 0
            reconnectTimer?.invalidate()
            lamp = .pink
            // 连上即进入聆听（auto 由服务端 VAD 断句），对齐安卓 onStatus → startListeningAuto
            listening = true
            sendListen("start")
            sttCount = 0
            rxPackets = 0
            playFrames = 0
            lastDrop = ""
            if ProcessInfo.processInfo.environment["XZ_SELFTEST"] == "1" {
                startSelftestFeedIfNeeded()
            } else {
                ensureMicPermission()
                startMicCapture()
            }
            startTimers()
        case "goodbye":
            // 服务端结束这一轮会话，但设备仍在线：不要关麦克风、不要掉到 idle，
            // 否则用户下一句话既没有上行也没有人应答，表现就是"回一句之后就死了"。
            speaking = false
            if mode == .manual {
                listening = false
                engine.stopMic()
                lamp = .gray
            } else {
                // 服务端把这一轮会话作废了。与其猜它认哪条恢复指令，不如整条重来一遍——
                // 这就是用户点“重新连接”那个动作，百分百能恢复。重连后 hello 会自动再聆听。
                linkStages.append("上一轮结束，自动续上")
                listening = true
                if !engine.running { startMicCapture() }
                lamp = .pink
                if usingMqtt { reopenSession() } else { sendListen("start") }
            }
        case "stt":
            if let t = f["text"] as? String, !t.isEmpty { caption = t }
            sttCount += 1
            autoTurns = 0
            kickWatchdog()
        case "llm":
            if let m = f["emotion"] as? String { mood = Self.mapMood(m) }
        case "tts":
            handleTts(f)
        case "listen":
            if let t = f["text"] as? String, !t.isEmpty { caption = t; autoTurns = 0 }
        case "alert":
            error = f["message"] as? String ?? ""
        default: break
        }
    }

    private func handleTts(_ f: [String: Any]) {
        guard let state = f["state"] as? String else { return }
        switch state {
        case "start":
            deferredListen?.cancel()
            speaking = true
            engine.speakingHint = true
            speakStartedAt = Date()
            lamp = .green
            armTtsSilenceGuard()
        case "sentence_start":
            if let t = f["text"] as? String, !t.isEmpty { caption = t }
            armTtsSilenceGuard()
        case "stop":
            autoTurns += 1
            speaking = false
            engine.speakingHint = false
            lamp = status == .paused ? .gray : .pink
            // 这一轮答完必定接着听下一句：不看旧的 listening 标志，
            // 服务器那边已经换了一轮，必须重新发一次 listen start 才会理人。
            if status == .online && mode != .manual {
                scheduleListenWhenPlaybackIdle()
                armTtsSilenceGuard()
            }
        default: break
        }
    }

    /// 照官方固件：等播放缓冲真的排空，再开麦聆听。
    /// 固定延时猜不准——早了会把余音当人声（一轮轮自说自话），晚了用户要先干等。
    private func scheduleListenWhenPlaybackIdle() {
        deferredListen?.cancel()
        var tries = 0
        func tick() {
            guard status == .online, mode != .manual else { return }
            guard !speaking else { return }
            if engine.isPlaybackIdle || tries >= 30 {
                if autoTurns >= 3 {
                    NSLog("XZ-LOOP 连续自答 %d 轮，停止自动聆听", autoTurns)
                    listening = false
                    autoTurns = 0
                    sendListen("stop")
                    return
                }
                listening = true
                sendListen("start")
                if !engine.running { startMicCapture() }
                return
            }
            tries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { tick() }
    }

    /// 说完后延迟开聆听：给喇叭余音留出时间，不然麦克风会把余音当成你在说话
    private func scheduleListen(after delay: Double) {
        deferredListen?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.status == .online, self.mode != .manual, !self.speaking else { return }
            // 自己连着说了三轮、中间用户一个字都没被识别到 —— 判定为自说自话，停下来等用户
            if self.autoTurns >= 3 {
                NSLog("XZ-LOOP 连续自答 %d 轮，停止自动聆听", self.autoTurns)
                self.listening = false
                self.autoTurns = 0
                self.sendListen("stop")
                return
            }
            self.listening = true
            self.sendListen("start")
            if !self.engine.running { self.startMicCapture() }
        }
        deferredListen = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 会话作废后重新开一轮：先请服务端开新会话（无缝）；1.2 秒内没等到新 hello，
    /// 就整条重连（等同用户点「重新连接」，一定能恢复）。
    private func reopenSession() {
        let epoch = sessionEpoch
        mqtt.requestSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.status != .idle else { return }
            guard self.sessionEpoch == epoch else { return }   // 新会话已经来了
            NSLog("XZ-REOPEN 没等到新会话，整条重连")
            self.forceReconnect()
        }
    }

    /// 打断小智回复：上行 abort，停播放，切到聆听。
    private func handleBargeIn() {
        guard status == .online, speaking else { return }
        // 刚开始播的前 0.8 秒最容易吃到回声，先放过
        guard Date().timeIntervalSince(speakStartedAt) > 0.8 else { return }
        sendAbort()
        engine.stopPlayback()
        autoTurns = 0
        speaking = false
        engine.speakingHint = false
        listening = true
        sendListen("start")
        lamp = .pink
    }

    /// tts 帧断了 9 秒还没等到 stop，就自己收尾（不然会一直显示“小智在说话”，也不再聆听）
    private var ttsGuard: Timer?
    private func armTtsSilenceGuard() {
        ttsGuard?.invalidate()
        ttsGuard = Timer.scheduledTimer(withTimeInterval: 9, repeats: false) { [weak self] _ in
            guard let self = self, self.speaking else { return }
            NSLog("XZ-TTS GUARD 收尾")
            self.speaking = false
            if self.status == .online, self.mode != .manual, !self.engine.isPlaying {
                self.listening = true
                self.sendListen("start")
            }
        }
    }

    private var uplinkBlockedSince: Date?
    private var deferredListen: DispatchWorkItem?
    /// 连续自动应答次数：用户真的被识别到（stt）就清零
    private var autoTurns = 0
    private var speakStartedAt = Date.distantPast
    private var frameTickAt = Date.distantPast
    fileprivate func engineFrameTick() {
        let now = Date()
        guard now.timeIntervalSince(frameTickAt) > 0.9 else { return }
        frameTickAt = now
        let frames = engine.framesSent
        let peak = engine.lastPeak
        let play = engine.playFrames
        let drop = engine.lastDrop
        engine.bargeEnabled = PreferencesStore.shared.autoBarge
        // 自愈：麦克风明显在进人声，服务器 20 秒一点回应都没有 —— 这条链路已经死了
        // （会话作废 / 上行被堵 / 端口失效都表现成这样），自己重来一遍，别让用户点。
        if status == .online, engine.running, speaking == false {
            if peak > 0.05 { lastVoiceAt = now }
            let silent = now.timeIntervalSince(lastServerAt)
            if Date().timeIntervalSince(lastVoiceAt) < 3, silent > 15 {
                NSLog("XZ-HEAL 15s 有声无回应，整条重连")
                linkStages.append("自己发现没回应，正在重连…")
                lastVoiceAt = Date.distantPast
                lastServerAt = Date()
                forceReconnect()
                return
            }
        }
        let raw = mqtt.rawRx
        let bad = mqtt.badHeader
        DispatchQueue.main.async {
            self.micFrames = frames
            self.micPeak = peak
            self.playFrames = play
            self.lastDrop = drop
            self.udpRaw = raw
            self.udpBad = bad
        }
    }

    /// 开启麦克风采集：PCM 编码后上行。
    private func startMicCapture() {
        do {
            try engine.startMic { [weak self] pcm in
                guard let self = self, let opus = self.codec.encode(pcm: pcm) else { return }
                self.sendAudio(opus)
                self.engineFrameTick()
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
            guard let self = self, !self.speaking, !self.engine.isPlaying else { return }
            self.sendListen("start")
        }
    }

    private func kickKeepalive() {
        // 正在说话/播放时不能发 listen：服务端会把它当成新一轮，回复被掐断
        if status == .online, !speaking, !engine.isPlaying {
            sendListen("start")
        }
    }

    /// CI 自检：把打包的测试语音（Resources/selftest_opus.bin，每帧 2 字节大端长度 + Opus）
    /// 按 60ms 一帧走真实 UDP 通道上行，验证「加密上行 → 服务端识别 → 下行解密」全链路。
    private func startSelftestFeedIfNeeded() {
        guard usingMqtt else { return }
        guard let url = Bundle.main.url(forResource: "selftest_opus", withExtension: "bin"),
              let raw = try? Data(contentsOf: url) else {
            NSLog("XZ-SELFTEST MISSING selftest_opus.bin")
            return
        }
        var frames: [Data] = []
        let b = [UInt8](raw)
        var i = 0
        while i + 2 <= b.count {
            let n = (Int(b[i]) << 8) | Int(b[i + 1])
            i += 2
            if i + n > b.count { break }
            frames.append(Data(b[i..<(i + n)]))
            i += n
        }
        NSLog("XZ-SELFTEST FEED frames=%d", frames.count)
        var idx = 0
        selftestTimer?.invalidate()
        selftestTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if idx >= frames.count {
                t.invalidate()
                NSLog("XZ-SELFTEST FEED DONE")
                return
            }
            self.sendAudio(frames[idx])
            idx += 1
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
            if !self.usingMqtt { self.socket.sendHello() }   // MQTT 通道自己发 hello
        }
    }

    func socketDidClose(_ code: Int, reason: String) {
        DispatchQueue.main.async {
            self.stopTimers()
            self.speaking = false
            self.listening = false
            guard !self.stopped, self.pendingCode.isEmpty else { return }
            if !self.usingMqtt, self.wsTried, self.preferWs {
                self.preferWs = false
                self.linkStages.append("443 长连接被关闭（\(code)），改用 MQTT 通道")
                self.start(server: self.otaServer)
                return
            }
            if !self.usingMqtt {
                self.linkStages.append("连接被关闭(code=\(code) \(reason))")
            }
            self.scheduleReconnect(detail: "断开 \(code)")
        }
    }

    func socketDidFail(_ message: String) {
        DispatchQueue.main.async {
            NSLog("XZ-LINKFAIL %@", message)
            guard !self.stopped, self.pendingCode.isEmpty else { return }
            if !self.usingMqtt, self.wsTried, self.preferWs {
                self.preferWs = false
                self.linkStages.append("443 长连接走不通，改用 MQTT 通道")
                self.start(server: self.otaServer)
                return
            }
            // 443 的 wss 会被服务端主动关闭，8883 才是这台服务器真正开放的语音通道。
            // 所以不再来回换通道：同一条重新来，真实原因原样带给界面。
            self.scheduleReconnect(detail: message)
        }
    }

    func socketText(_ frame: [String: Any]) {
        DispatchQueue.main.async { self.handleFrame(frame) }
    }

    func socketAudio(_ data: Data) {
        // 下行 Opus：解码后送音频引擎播放，采样率按 hello 帧 audio_params。
        DispatchQueue.main.async {
            self.rxPackets += 1
            self.engine.play(opus: data, sampleRate: self.downlinkSR)
        }
    }
}
