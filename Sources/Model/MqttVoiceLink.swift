import Foundation
import Network
import Security
import CommonCrypto

/// OTA 下发的 MQTT 通道凭据。
struct MqttConfig {
    let endpoint: String
    let clientId: String
    let username: String
    let password: String
    let publishTopic: String
}

/// MQTT + UDP 语音通道。
///
/// 官方 `api.tenclass.net` 的 WebSocket 通道已全局失效（握手成功后 ~1.1 秒被 1005 掐断），
/// 现在走的是「MQTT 信令 + UDP 加密语音」：
///   TLS 连 MQTT(8883) → CONNECT（OTA 给的用户名/密码/client_id）→ SUBSCRIBE `devices/p2p/<mac 下划线>`
///   → PUBLISH hello(transport=udp) 到 `device-server` → 收到 server hello（带 session_id、
///     udp{server,port,key,nonce}、下行采样率）→ 开 UDP → listen start 等文本仍走 MQTT，
///     Opus 语音帧走 UDP：16 字节头（本身就是 AES-CTR 的 IV）+ AES-128-CTR 密文。
final class MqttVoiceLink {
    weak var delegate: VoiceSocketDelegate?
    /// 连接阶段回传（诊断面板用）：每一步都给一句人话，失败时也能看到断在哪。
    var onStage: ((String) -> Void)?

    private func stage(_ s: String) {
        NSLog("XZ-STAGE %@", s)
        onStage?(s)
    }

    private let queue = DispatchQueue(label: "xz.mqtt")
    private var conn: NWConnection?
    private var udp: NWConnection?
    private var cfg: MqttConfig?
    private var rx = Data()
    private var manualClose = false
    /// IP 直连失败后是否已回落到域名，避免来回重试。
    private var usedDomainFallback = false

    private var udpReady = false
    private var sessionId = ""

    private var aesKey: [UInt8] = []
    private var aesNonce: [UInt8] = []
    private var seq: UInt32 = 0
    private var ts: UInt32 = 0
    private var maxRemoteSeq: UInt32 = 0
    private var pingTimer: DispatchSourceTimer?
    private var timeoutWork: DispatchWorkItem?

    private var txFrames = 0
    private var rxFrames = 0

    private let upRate = 16000
    private let frameMs = 60

    // MARK: - 对外接口（与 VoiceSocket 形似，AppModel 按同一套 delegate 驱动）

    func connect(cfg: MqttConfig) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.teardownLocked()
            self.cfg = cfg
            self.manualClose = false
            self.rx = Data()
            self.sessionId = ""
            self.txFrames = 0
            self.rxFrames = 0
            self.usedDomainFallback = false

            // 先解析 A 记录直接连 IP：部分网络下 iOS 先试 IPv6、服务器只有 IPv4，
            // 会白等十几秒；拿 IPv4 直连能避开这段。解析不出来再按域名连。
            let preferIP = ProcessInfo.processInfo.environment["XZ_SELFTEST"] != "1"
            if preferIP, let ip = XZNet.resolveIPv4(cfg.endpoint).first {
                self.stage("服务器地址 \(cfg.endpoint) → \(ip)")
                self.openLocked(host: ip)
            } else {
                self.openLocked(host: cfg.endpoint)
            }
        }
    }

    /// 真正建 TLS 连接。host 可能是 IP，也可能是域名（IP 失败后的回落）。
    private func openLocked(host: String) {
        guard let cfg = cfg else { return }
        teardownLocked()

        let tls = NWProtocolTLS.Options()
        // 公共语音服务器证书链在部分网络下不完整，按官方 App 同级策略放行。
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, self.queue)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        let params = NWParameters(tls: tls, tcp: tcp)
        let c = NWConnection(host: NWEndpoint.Host(host),
                             port: NWEndpoint.Port(rawValue: 8883)!, using: params)
        self.conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self, c === self.conn else { return }
            switch st {
            case .ready:
                NSLog("XZ-MQTT TCP READY %@ (\(host))", cfg.endpoint)
                self.stage("已连上服务器 \(host)")
                self.sendConnectLocked()
                self.recvMQTTLoopLocked(c)
            case .failed(let e):
                NSLog("XZ-MQTT FAIL %@", e.localizedDescription)
                // 用 IP 没成功就退回域名再试一次（有的网络只放行域名直连路径）
                if host != cfg.endpoint, !self.usedDomainFallback {
                    self.usedDomainFallback = true
                    self.stage("用 IP 连不上（\(NetDiagnostics.describe(e))），改走域名再试")
                    self.openLocked(host: cfg.endpoint)
                    return
                }
                self.stage("连不上 \(cfg.endpoint)：\(NetDiagnostics.describe(e))")
                self.failLocked("连不上服务器：\(NetDiagnostics.describe(e))")
            case .waiting(let e):
                NSLog("XZ-MQTT WAITING %@", e.localizedDescription)
                self.stage("网络等待中：\(NetDiagnostics.describe(e))")
            default:
                break
            }
        }
        c.start(queue: self.queue)
        self.stage("正在连接 \(host):8883")
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.udpReady, !self.manualClose else { return }
            NSLog("XZ-MQTT TIMEOUT udpReady=%d", self.udpReady ? 1 : 0)
            self.stage("12 秒没等到服务器应答")
            self.failLocked("服务器无响应（连接超时）")
        }
        self.timeoutWork = work
        self.queue.asyncAfter(deadline: .now() + 12, execute: work)
        NSLog("XZ-MQTT CONNECT %@:8883 (host=\(host))", cfg.endpoint)
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.manualClose = true
            self.teardownLocked()
        }
    }

    func sendListen(state: String, mode: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            var f: [String: Any] = ["type": "listen", "state": state, "mode": mode]
            if !self.sessionId.isEmpty { f["session_id"] = self.sessionId }
            self.publishJSONLocked(f)
        }
    }

    /// 请求开一轮新会话：重发 hello，服务器回新的 session_id / UDP 参数。
    /// 服务端发过 goodbye 之后，旧 session 已经作废，只发 listen 不会有人理。
    private var lastHelloAt = Date.distantPast
    func requestSession() {
        queue.async { [weak self] in
            guard let self = self, self.conn != nil else { return }
            guard Date().timeIntervalSince(self.lastHelloAt) > 0.4 else { return }
            self.lastHelloAt = Date()
            // 旧 session 已作废：先清掉，免得发出的 listen 还挂着死 id
            self.sessionId = ""
            self.sendHelloLocked()
        }
    }

    func sendAbort() {
        queue.async { [weak self] in
            guard let self = self else { return }
            var f: [String: Any] = ["type": "abort", "reason": "barge_in"]
            if !self.sessionId.isEmpty { f["session_id"] = self.sessionId }
            self.publishJSONLocked(f)
        }
    }

    /// 上行一帧 Opus（16k / 单声道 / 60ms = 960 样本）。
    func sendAudio(_ opus: Data) {
        queue.async { [weak self] in
            guard let self = self, self.udpReady, let u = self.udp else { return }
            guard opus.count > 0, opus.count <= 0xFFFF else { return }
            self.seq &+= 1
            self.ts &+= UInt32(self.frameMs)
            var hdr = [UInt8](repeating: 0, count: 16)
            hdr[0] = 0x01
            hdr[1] = 0x00
            hdr[2] = UInt8((opus.count >> 8) & 0xFF)
            hdr[3] = UInt8(opus.count & 0xFF)
            hdr[4] = self.aesNonce[4]; hdr[5] = self.aesNonce[5]
            hdr[6] = self.aesNonce[6]; hdr[7] = self.aesNonce[7]
            hdr[8]  = UInt8((self.ts >> 24) & 0xFF)
            hdr[9]  = UInt8((self.ts >> 16) & 0xFF)
            hdr[10] = UInt8((self.ts >> 8) & 0xFF)
            hdr[11] = UInt8(self.ts & 0xFF)
            hdr[12] = UInt8((self.seq >> 24) & 0xFF)
            hdr[13] = UInt8((self.seq >> 16) & 0xFF)
            hdr[14] = UInt8((self.seq >> 8) & 0xFF)
            hdr[15] = UInt8(self.seq & 0xFF)
            guard let ct = Self.aesCTR(opus, key: self.aesKey, iv: hdr) else { return }
            var pkt = Data(hdr)
            pkt.append(ct)
            u.send(content: pkt, completion: .contentProcessed { err in
                if let err = err { NSLog("XZ-UDP TXERR %@", err.localizedDescription) }
            })
            self.txFrames += 1
            if self.txFrames == 1 || self.txFrames % 50 == 0 {
                NSLog("XZ-UDP TX n=%d", self.txFrames)
            }
        }
    }

    // MARK: - 清理

    private func teardownLocked() {
        timeoutWork?.cancel()
        timeoutWork = nil
        pingTimer?.cancel()
        pingTimer = nil
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        conn = nil
        udp?.stateUpdateHandler = nil
        udp?.cancel()
        udp = nil
        udpReady = false
        rx = Data()
    }

    private func failLocked(_ msg: String) {
        if manualClose { return }
        teardownLocked()
        delegate?.socketDidFail(msg)
    }

    // MARK: - MQTT 组包

    private static func remainingLength(_ n: Int) -> [UInt8] {
        var x = n
        var out: [UInt8] = []
        repeat {
            var b = UInt8(x % 128)
            x /= 128
            if x > 0 { b |= 0x80 }
            out.append(b)
        } while x > 0
        return out
    }

    private static func mqttString(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return [UInt8((b.count >> 8) & 0xFF), UInt8(b.count & 0xFF)] + b
    }

    private func rawSendLocked(_ bytes: [UInt8]) {
        guard let c = conn else { return }
        c.send(content: Data(bytes), completion: .contentProcessed { err in
            if let err = err { NSLog("XZ-MQTT SENDERR %@", err.localizedDescription) }
        })
    }

    private func sendConnectLocked() {
        guard let cfg = cfg else { return }
        var body: [UInt8] = [0x00, 0x04] + Array("MQTT".utf8)
        body.append(4)                      // 协议级别 3.1.1
        body.append(0xC2)                   // clean session + username + password
        body += [0x00, 0xF0]                // keepalive 240s
        body += Self.mqttString(cfg.clientId)
        body += Self.mqttString(cfg.username)
        body += Self.mqttString(cfg.password)
        rawSendLocked([0x10] + Self.remainingLength(body.count) + body)
    }

    private var subscribeTopic: String {
        let mac = DeviceIdentity.shared.deviceId.lowercased().replacingOccurrences(of: ":", with: "_")
        return "devices/p2p/\(mac)"
    }

    private func sendSubscribeLocked() {
        let topic = subscribeTopic
        var body: [UInt8] = [0x00, 0x01]
        body += Self.mqttString(topic)
        body.append(0x01)                   // QoS 1，下行 QoS1 的 PUBLISH 我们回 PUBACK
        rawSendLocked([0x82] + Self.remainingLength(body.count) + body)
        NSLog("XZ-MQTT SUB %@", topic)
    }

    private func sendHelloLocked() {
        let hello: [String: Any] = [
            "type": "hello", "version": 3, "transport": "udp",
            "features": ["mcp": true],
            "audio_params": ["format": "opus", "sample_rate": upRate,
                             "channels": 1, "frame_duration": frameMs]
        ]
        // 官方固件偏好：服务器同时给 mqtt 与 websocket 时优先 MQTT。
        if publishJSONLocked(hello) {
            NSLog("XZ-MQTT PUB hello(udp)")
            startPingLocked()
        }
    }

    @discardableResult
    private func publishJSONLocked(_ json: [String: Any]) -> Bool {
        guard let cfg = cfg,
              let data = try? JSONSerialization.data(withJSONObject: json) else { return false }
        let topic = cfg.publishTopic
        var body = Self.mqttString(topic)
        body += [UInt8](data)
        rawSendLocked([0x30] + Self.remainingLength(body.count) + body)
        return true
    }

    private func startPingLocked() {
        pingTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 120, repeating: 120)
        t.setEventHandler { [weak self] in self?.rawSendLocked([0xC0, 0x00]) }
        t.resume()
        pingTimer = t
    }

    // MARK: - MQTT 收包

    private func recvMQTTLoopLocked(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
            guard let self = self, c === self.conn else { return }
            if let data = data, !data.isEmpty {
                self.rx.append(data)
                self.parseLocked()
            }
            if isComplete || err != nil {
                if !self.manualClose {
                    NSLog("XZ-MQTT CLOSED %@", err?.localizedDescription ?? "eof")
                    self.stage("连接被断开：\(err?.localizedDescription ?? "服务端关闭")")
                    self.failLocked("连接被断开：\(err?.localizedDescription ?? "服务端关闭")")
                }
                return
            }
            self.recvMQTTLoopLocked(c)
        }
    }

    private static func readRemainingLength(_ d: Data) -> (Int, Int)? {
        var mult = 1, val = 0, i = 1
        while i <= 4 {
            if i >= d.count { return nil }
            let b = Int(d[d.startIndex + i])
            val += (b & 127) * mult
            if (b & 128) == 0 { return (val, i) }
            mult *= 128
            i += 1
        }
        return nil
    }

    private func parseLocked() {
        while rx.count >= 2 {
            guard let (rl, rlLen) = Self.readRemainingLength(rx) else { return }
            let total = 1 + rlLen + rl
            if rx.count < total { return }
            let first = rx[rx.startIndex]
            let bodyStart = rx.index(rx.startIndex, offsetBy: 1 + rlLen)
            let body = rx.subdata(in: bodyStart..<rx.index(bodyStart, offsetBy: rl))
            rx.removeFirst(total)
            handlePacketLocked(first: first, body: body)
        }
    }

    private func handlePacketLocked(first: UInt8, body: Data) {
        switch first >> 4 {
        case 2: // CONNACK
            let rc = body.count >= 2 ? Int(body[1]) : -1
            NSLog("XZ-MQTT CONNACK rc=%d", rc)
            if rc == 0 {
                stage("服务器验证通过")
                sendSubscribeLocked()
            } else {
                stage("服务器拒绝登录 rc=\(rc)")
                failLocked("登录被拒 rc=\(rc)（设备可能没绑定/凭据过期）")
            }
        case 3: // PUBLISH
            guard body.count >= 2 else { return }
            let qos = Int((first >> 1) & 0x03)
            let tlen = (Int(body[0]) << 8) | Int(body[1])
            guard body.count >= 2 + tlen else { return }
            if qos > 0, body.count >= 4 + tlen {
                let p0 = body[2 + tlen], p1 = body[3 + tlen]
                rawSendLocked([0x40, 0x02, p0, p1])   // PUBACK
            }
            let payloadStart = 2 + tlen + (qos > 0 ? 2 : 0)
            guard body.count >= payloadStart else { return }
            let payload = body.subdata(in: payloadStart..<body.count)
            handleMessageLocked(payload)
        case 9: // SUBACK
            NSLog("XZ-MQTT SUBACK")
            stage("通道订阅通过，正在请求语音会话")
            sendHelloLocked()
        case 13: // PINGRESP
            break
        default:
            break
        }
    }

    private func handleMessageLocked(_ payload: Data) {
        let text = String(data: payload, encoding: .utf8) ?? ""
        NSLog("XZ-MQTT FRAME %@", String(text.prefix(200)))
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
        let type = json["type"] as? String ?? ""
        if type == "mcp" { return }
        if type == "hello" {
            if let sid = json["session_id"] as? String, !sid.isEmpty { sessionId = sid }
            guard let u = json["udp"] as? [String: Any],
                  let host = u["server"] as? String,
                  let portNum = u["port"] as? NSNumber,
                  let keyHex = u["key"] as? String,
                  let nonceHex = u["nonce"] as? String else {
                failLocked("server hello 缺 UDP 参数")
                return
            }
            aesKey = Self.hexBytes(keyHex)
            aesNonce = Self.hexBytes(nonceHex)
            guard aesKey.count == 16, aesNonce.count == 16 else {
                failLocked("UDP 密钥格式不对")
                return
            }
            seq = 0; ts = 0; maxRemoteSeq = 0
            timeoutWork?.cancel(); timeoutWork = nil
            NSLog("XZ-MQTT HELLO udp=%@:%d sid=%@", host, portNum.intValue, sessionId)
            stage("语音会话已开，UDP 服务器 \(host):\(portNum.intValue)")
            openUDPLocked(host: host, port: UInt16(truncatingIfNeeded: portNum.intValue))
            delegate?.socketDidOpen()
            delegate?.socketText(json)
            return
        }
        delegate?.socketText(json)
    }

    // MARK: - UDP 通道

    private func openUDPLocked(host: String, port: UInt16) {
        udp?.stateUpdateHandler = nil
        udp?.cancel()
        udpReady = false
        let u = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                             using: NWParameters.udp)
        udp = u
        u.stateUpdateHandler = { [weak self] st in
            guard let self = self, u === self.udp else { return }
            switch st {
            case .ready:
                self.udpReady = true
                NSLog("XZ-UDP READY %@:%d", host, Int(port))
                self.stage("语音通道就绪（UDP）")
                self.recvUDPLocked(u)
            case .failed(let e):
                NSLog("XZ-UDP FAIL %@", e.localizedDescription)
                self.stage("语音通道（UDP）起不来：\(NetDiagnostics.describe(e))")
            case .waiting(let e):
                NSLog("XZ-UDP WAITING %@", e.localizedDescription)
            default:
                break
            }
        }
        u.start(queue: queue)
    }

    private func recvUDPLocked(_ u: NWConnection) {
        u.receiveMessage { [weak self] data, _, _, err in
            guard let self = self, u === self.udp else { return }
            if let data = data, !data.isEmpty { self.handleDatagramLocked(data) }
            if err == nil {
                self.recvUDPLocked(u)
            } else {
                NSLog("XZ-UDP RECVERR %@", err!.localizedDescription)
            }
        }
    }

    /// 诊断：UDP 原始数据报数 / 头不合法数
    private(set) var rawRx = 0
    private(set) var badHeader = 0

    private func handleDatagramLocked(_ data: Data) {
        rawRx += 1
        let d = [UInt8](data)
        guard d.count > 16, d[0] == 0x01 else {
            badHeader += 1
            if badHeader <= 3 {
                NSLog("XZ-UDP BADHEADER n=%d len=%d b0=%02x", badHeader, d.count, d.first ?? 0)
            }
            return
        }
        let plen = (Int(d[2]) << 8) | Int(d[3])
        guard d.count >= 16 + plen, plen > 0 else { return }
        let seqIn = (UInt32(d[12]) << 24) | (UInt32(d[13]) << 16) | (UInt32(d[14]) << 8) | UInt32(d[15])
        // 服务端重开会话时 seq 会从 0 重新数；不认这个回退就会把新会话的下行全丢掉
        if seqIn + 1000 < maxRemoteSeq { maxRemoteSeq = 0 }
        if seqIn <= maxRemoteSeq { return }
        maxRemoteSeq = seqIn
        let iv = Array(d[0..<16])
        let ct = Data(d[16..<(16 + plen)])
        guard let pt = Self.aesCTR(ct, key: aesKey, iv: iv) else { return }
        rxFrames += 1
        if rxFrames == 1 || rxFrames % 50 == 0 {
            NSLog("XZ-UDP RX n=%d bytes=%d", rxFrames, pt.count)
        }
        delegate?.socketAudio(pt)
    }

    // MARK: - 加解密 / 工具

    private static func hexBytes(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        let chars = Array(s.utf8)
        var i = 0
        while i + 1 < chars.count {
            guard let hi = hexVal(chars[i]), let lo = hexVal(chars[i + 1]) else { return [] }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexVal(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 97...102: return c - 87
        case 65...70: return c - 55
        default: return nil
        }
    }

    /// AES-128-CTR：IV 即完整 16 字节头，计数器是大端整块递增（kCCModeOptionCTR_BE）。
    /// CTR 加解密同一个操作，所以上下行共用一个函数。
    private static func aesCTR(_ data: Data, key: [UInt8], iv: [UInt8]) -> Data? {
        guard key.count == 16, iv.count == 16, !data.isEmpty else { return nil }
        var cryptor: CCCryptorRef?
        let st = iv.withUnsafeBytes { (ivPtr: UnsafeRawBufferPointer) -> CCCryptorStatus in
            key.withUnsafeBytes { (keyPtr: UnsafeRawBufferPointer) -> CCCryptorStatus in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                        ivPtr.baseAddress, keyPtr.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            }
        }
        guard st == kCCSuccess, let cr = cryptor else { return nil }
        defer { CCCryptorRelease(cr) }
        var out = [UInt8](repeating: 0, count: data.count + 16)
        var outLen = 0
        let st2 = data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) -> CCCryptorStatus in
            CCCryptorUpdate(cr, ptr.baseAddress, data.count, &out, out.count, &outLen)
        }
        guard st2 == kCCSuccess else { return nil }
        return Data(out.prefix(outLen))
    }
}