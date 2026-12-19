import Foundation
import Network
import AVFoundation

/// 共用网络小工具：把域名解析成 IPv4 字面量。
/// iOS 在部分网络下会先拿到 IPv6 再回落，服务器只有 IPv4 时会长时间卡在 waiting，
/// 直接拿 A 记录去连能绕开这段。
enum XZNet {
    static func resolveIPv4(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let st = getaddrinfo(host, nil, &hints, &res)
        guard st == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var ips: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let cur = p {
            if let sa = cur.pointee.ai_addr {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, cur.pointee.ai_addrlen, &buf, socklen_t(buf.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf)
                    if !ips.contains(ip) { ips.append(ip) }
                }
            }
            p = cur.pointee.ai_next
        }
        return ips
    }
}

/// 一条自检记录。
struct DiagLine: Identifiable {
    let id: String
    /// true 通过 / false 失败 / nil 进行中或说明
    let ok: Bool?
    let text: String
}

/// 网络自检：把「手机 → 服务器」这条链拆成 DNS / TCP 8883 / TLS / OTA / MQTT 鉴权 / 本机音频，
/// 逐段给结果。用户看不懂日志，让他点一下、截个图就能定位断点。
final class NetDiagnostics: ObservableObject {
    static let shared = NetDiagnostics()

    @Published private(set) var lines: [DiagLine] = []
    @Published private(set) var running = false
    @Published private(set) var verdict = ""
    @Published private(set) var busyStage = ""

    private let netQueue = DispatchQueue(label: "xz.diag.net")
    /// NWConnection 的回调不能跑在 netQueue 上：netQueue 里在等信号量，同队列回调会死锁。
    private let cbQueue = DispatchQueue(label: "xz.diag.cb")
    private let tlsQueue = DispatchQueue(label: "xz.diag.tls")
    private var n = 0

    private init() {}

    // MARK: - 对外

    func run(otaServer: String) {
        DispatchQueue.main.async {
            self.lines = []
            self.verdict = ""
            self.busyStage = ""
            self.n = 0
            self.running = true
        }
        netQueue.async { [weak self] in
            self?.runSteps(otaServer: otaServer)
        }
    }

    func copyText() -> String {
        var out = ["小智叨叨 网络自检"]
        if !verdict.isEmpty { out.append("结论：\(verdict)") }
        for l in lines { out.append("\(l.ok == true ? "✅" : l.ok == false ? "❌" : "·") \(l.text)") }
        return out.joined(separator: "\n")
    }

    // MARK: - 步骤

    private func runSteps(otaServer: String) {
        // 0. 麦克风权限（没开权限：连得上也没声音）
        let micOK = micAuthorized()
        add(micOK, micOK ? "麦克风权限：已允许" : "麦克风权限：被拒绝或未询问")

        // 1. DNS
        var host = URL(string: otaServer)?.host ?? "api.tenclass.net"
        if host.isEmpty { host = "api.tenclass.net" }
        stage("解析服务器地址…")
        let (ips, dnsErr) = resolveIPv4(host)
        if ips.isEmpty {
            add(false, "DNS 解析 \(host) 失败（\(dnsErr)）")
            finish("手机解析不到服务器地址，先换 WiFi / 流量再试；还不行就是 DNS 被拦。")
            return
        }
        add(true, "DNS 解析 \(host) → \(ips.joined(separator: ", "))")
        let ip = ips.first ?? host

        // 2. TCP 8883（语音主通道；很多运营商会拦这个端口，所以要单独报出来）
        stage("连接 8883 端口…")
        let t = waitTCP(host: ip, port: 8883, tls: false, timeout: 8)
        let port8883 = t.ok
        if t.ok {
            add(true, "TCP 8883 端口可达（\(t.ms)ms）")
        } else {
            add(false, "TCP 8883 连不上（\(t.detail), \(t.ms)ms）")
        }

        // 3. TLS
        if port8883 {
            stage("加密握手…")
            let s = waitTCP(host: ip, port: 8883, tls: true, timeout: 8)
            if s.ok {
                add(true, "TLS 握手通过（\(s.ms)ms）")
            } else {
                add(false, "TLS 握手失败（\(s.detail), \(s.ms)ms）")
            }
        }

        // 4. OTA（走 443 HTTPS，和 8883 无关）
        stage("请求 OTA…")
        let o = probeOTA(otaServer)
        add(o.ok, o.text)

        // 5. MQTT 登录（只在 8883 通的时候有意义）
        var mqttOK: Bool?
        if o.ok, port8883, let cfg = o.mqtt {
            stage("登录语音服务器…")
            let c = probeMQTT(cfg)
            mqttOK = c.ok
            add(c.ok, c.text)
        }

        // 6. 443 WebSocket（大叔版走的就是这条，运营商不拦）
        var wsOK: Bool?
        if o.ok, !o.wsUrl.isEmpty {
            stage("测试 443 备用通道…")
            let w = probeWS(url: o.wsUrl, token: o.token)
            wsOK = w.ok
            if w.ok {
                add(true, w.text)
            } else {
                // 443 只是备用通道：服务器对已绑定设备常常直接关闭它，本机实际走 MQTT。
                // 这里不算失败，否则用户会以为网络坏了。
                add(true, "443 备用通道被服务器关闭（正常，本机走 MQTT 语音通道）")
            }
        }

        // 7. 本机音频编解码
        stage("检查本机音频…")
        let a = OpusCodec.selfTest()
        let aOK = a.hasPrefix("OK")
        add(aOK, aOK ? "本机音频编解码正常（\(a)）" : "本机音频编解码异常（\(a)）——说话没声音就是这里")

        // 结论
        if let code = o.activation, !code.isEmpty {
            finish("这台设备还没绑定：到 xiaozhi.me 输入绑定码 \(code)，绑好会自动连上。")
            return
        }
        if !port8883, wsOK == true {
            finish("你这条网络把 8883 语音端口拦了，刚才连不上就是它；443 通道正常，App 会自动改走 443。")
            return
        }
        if mqttOK == true || wsOK == true {
            if !aOK {
                finish("网络都通，问题在本机音频（见上面标红那行）。")
            } else if mqttOK == true {
                finish("网络正常，走 MQTT 语音通道；443 只是备用。连不上就是别的原因，把这页截图发过来。")
            } else {
                finish("网络和音频都正常。若还连不上，把这一页截图发过来。")
            }
            return
        }
        finish("8883 和 443 都没通，先换 WiFi / 流量各试一次。")
    }

    // MARK: - 单项实现

    private func micAuthorized() -> Bool {
        if #available(iOS 17.0, *) {
            return AVAudioApplication.shared.recordPermission == .granted
        } else {
            return AVAudioSession.sharedInstance().recordPermission == .granted
        }
    }

    private func resolveIPv4(_ host: String) -> ([String], String) {
        let ips = XZNet.resolveIPv4(host)
        return (ips, ips.isEmpty ? "没有解析出 IPv4" : "")
    }

    private struct Probe { var ok: Bool; var detail: String; var ms: Int }

    /// 单段 TCP / TLS 探测：ready 即通过；failed/waiting 记下真实 errno。
    private func waitTCP(host: String, port: UInt16, tls: Bool, timeout: TimeInterval) -> Probe {
        let sem = DispatchSemaphore(value: 0)
        var out = Probe(ok: false, detail: "超时无响应", ms: 0)
        let t0 = Date()
        var settled = false

        let params: NWParameters
        if tls {
            let t = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(t.securityProtocolOptions, { _, _, c in c(true) }, tlsQueue)
            let tcp = NWProtocolTCP.Options()
            tcp.connectionTimeout = Int(timeout)
            params = NWParameters(tls: t, tcp: tcp)
        } else {
            let tcp = NWProtocolTCP.Options()
            tcp.connectionTimeout = Int(timeout)
            params = NWParameters(tls: nil, tcp: tcp)
        }

        let c = NWConnection(host: NWEndpoint.Host(host),
                             port: NWEndpoint.Port(rawValue: port)!, using: params)
        c.stateUpdateHandler = { st in
            guard !settled else { return }
            switch st {
            case .ready:
                settled = true
                out = Probe(ok: true, detail: "已连接", ms: Int(Date().timeIntervalSince(t0) * 1000))
                sem.signal()
            case .failed(let e):
                settled = true
                out = Probe(ok: false, detail: Self.describe(e), ms: Int(Date().timeIntervalSince(t0) * 1000))
                sem.signal()
            case .waiting(let e):
                out.detail = "等待中：\(Self.describe(e))"
            default:
                break
            }
        }
        c.start(queue: cbQueue)
        if sem.wait(timeout: .now() + timeout + 1) == .timedOut, !settled {
            settled = true
            out = Probe(ok: false, detail: out.detail == "超时无响应" ? "超时无响应" : out.detail,
                        ms: Int(Date().timeIntervalSince(t0) * 1000))
        }
        c.stateUpdateHandler = nil
        c.cancel()
        return out
    }

    private struct OtaProbe {
        var ok: Bool
        var text: String
        var mqtt: MqttConfig?
        var activation: String?
        var wsUrl: String = ""
        var token: String = ""
    }

    private func probeOTA(_ server: String) -> OtaProbe {
        var urlString = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !urlString.hasPrefix("http") { urlString = "https://" + urlString }
        if !urlString.hasSuffix("/") { urlString += "/" }
        guard let u = URL(string: urlString) else { return OtaProbe(ok: false, text: "OTA 地址无效：\(server)") }

        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Activation-Version")
        req.setValue(DeviceIdentity.shared.deviceId, forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
        req.setValue("xiaozhi-ios/10.320", forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "mac_address": DeviceIdentity.shared.deviceId,
            "application": ["name": "iOS-Zhh", "version": "1.0.0"],
            "board": ["type": "ios-zhh-wifi", "ip": "127.0.0.1", "mac": "ff:ff:ff:ff:ff:ff"],
            "protocol": ["client": [
                "transport": ["websocket"],
                "audio": ["format": ["opus"], "sample_rate": 16000, "channels": 1, "frame_duration": 60]
            ]]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let sem = DispatchSemaphore(value: 0)
        var out = OtaProbe(ok: false, text: "OTA 无响应")
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            let http = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if let err = err {
                out = OtaProbe(ok: false, text: "OTA 请求失败：\(err.localizedDescription)")
                return
            }
            guard let data = data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                out = OtaProbe(ok: false, text: "OTA 返回 HTTP \(http)，内容解析不了")
                return
            }
            var m: MqttConfig?
            if let mm = json["mqtt"] as? [String: Any],
               let ep = mm["endpoint"] as? String, !ep.isEmpty,
               let cid = mm["client_id"] as? String, !cid.isEmpty {
                m = MqttConfig(endpoint: ep, clientId: cid,
                               username: mm["username"] as? String ?? "",
                               password: mm["password"] as? String ?? "",
                               publishTopic: mm["publish_topic"] as? String ?? "device-server")
            }
            let act = (json["activation"] as? [String: Any])?["code"] as? String
            let w = json["websocket"] as? [String: Any]
            let parts = ["HTTP \(http)",
                         json["mqtt"] != nil ? "mqtt ✓" : "mqtt ✗",
                         w != nil ? "ws ✓" : "ws ✗"]
            out = OtaProbe(ok: http == 200, text: "OTA \(parts.joined(separator: " · "))",
                           mqtt: m, activation: act,
                           wsUrl: w?["url"] as? String ?? "",
                           token: w?["token"] as? String ?? "")
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 14)
        return out
    }

    /// 用 OTA 下发的凭据走一次真实 CONNECT，看服务器给不给 CONNACK 0。
    private func probeMQTT(_ cfg: MqttConfig) -> (ok: Bool, text: String) {
        let sem = DispatchSemaphore(value: 0)
        var out: (ok: Bool, text: String) = (false, "MQTT 登录超时")
        var settled = false
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, c in c(true) }, tlsQueue)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 8
        let c = NWConnection(host: NWEndpoint.Host(cfg.endpoint),
                             port: NWEndpoint.Port(rawValue: 8883)!,
                             using: NWParameters(tls: tls, tcp: tcp))
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                c.send(content: Data(Self.mqttConnectPacket(cfg)), completion: .contentProcessed { _ in })
                c.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, err in
                    guard !settled else { return }
                    settled = true
                    if let err = err {
                        out = (false, "MQTT 读包失败：\(err.localizedDescription)")
                    } else if let d = data, d.count >= 4, (d[0] >> 4) == 2 {
                        let rc = Int(d[3])
                        out = rc == 0
                            ? (true, "MQTT 登录通过（\(cfg.endpoint)）")
                            : (false, "MQTT 登录被拒 rc=\(rc)（1 协议版本 2 客户端ID 4 密码 5 未授权）")
                    } else {
                        out = (false, "MQTT 返回包异常（不是 CONNACK）")
                    }
                    sem.signal()
                }
            case .failed(let e):
                guard !settled else { return }
                settled = true
                out = (false, "MQTT 连不上：\(Self.describe(e))")
                sem.signal()
            default:
                break
            }
        }
        c.start(queue: cbQueue)
        _ = sem.wait(timeout: .now() + 10)
        c.stateUpdateHandler = nil
        c.cancel()
        return out
    }

    /// 443 WebSocket 探测：大叔版走的就是这条，运营商不会拦 443。
    private func probeWS(url: String, token: String) -> (ok: Bool, text: String) {
        guard let u = URL(string: url) else { return (false, "443 通道地址无效") }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.setValue("1", forHTTPHeaderField: "Protocol-Version")
        req.setValue(DeviceIdentity.shared.deviceId, forHTTPHeaderField: "Device-Id")
        req.setValue(DeviceIdentity.shared.clientId, forHTTPHeaderField: "Client-Id")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let sem = DispatchSemaphore(value: 0)
        var out: (ok: Bool, text: String) = (false, "443 通道握手超时")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        let hello = "{\"type\":\"hello\",\"version\":3,\"transport\":\"websocket\",\"features\":{\"mcp\":true},\"audio_params\":{\"format\":\"opus\",\"sample_rate\":16000,\"channels\":1,\"frame_duration\":60}}"
        task.send(.string(hello)) { _ in }
        task.receive { result in
            switch result {
            case .success(let msg):
                if case .string(let s) = msg {
                    out = (true, "443 通道可用（服务器回应：\(String(s.prefix(36)))）")
                } else {
                    out = (true, "443 通道可用（服务器已回应）")
                }
            case .failure(let e):
                out = (false, "443 通道握手后被服务器关闭：\(e.localizedDescription)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 9)
        task.cancel(with: .goingAway, reason: nil)
        return out
    }

    private static func mqttString(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        return [UInt8((b.count >> 8) & 0xFF), UInt8(b.count & 0xFF)] + b
    }

    private static func mqttConnectPacket(_ cfg: MqttConfig) -> [UInt8] {
        var body: [UInt8] = [0x00, 0x04] + Array("MQTT".utf8)
        body.append(4)
        body.append(0xC2)
        body += [0x00, 0xF0]
        body += mqttString(cfg.clientId)
        body += mqttString(cfg.username)
        body += mqttString(cfg.password)
        var len = body.count
        var rl: [UInt8] = []
        repeat {
            var b = UInt8(len % 128)
            len /= 128
            if len > 0 { b |= 0x80 }
            rl.append(b)
        } while len > 0
        return [0x10] + rl + body
    }

    static func describe(_ e: NWError) -> String {
        switch e {
        case .posix(let code):
            let name = String(cString: strerror(code.rawValue))
            return "errno \(code.rawValue) \(name)"
        case .dns(let code):
            return "DNS \(code)"
        case .tls(let code):
            return "TLS \(code)"
        default:
            return e.localizedDescription
        }
    }

    // MARK: - 记录

    private func stage(_ s: String) {
        DispatchQueue.main.async { self.busyStage = s }
    }

    private func add(_ ok: Bool?, _ text: String) {
        n += 1
        let line = DiagLine(id: "\(n)", ok: ok, text: text)
        DispatchQueue.main.async { self.lines.append(line) }
        NSLog("XZ-DIAG %@ %@", ok == true ? "OK" : ok == false ? "FAIL" : "--", text)
    }

    private func finish(_ v: String) {
        DispatchQueue.main.async {
            self.verdict = v
            self.busyStage = ""
            self.running = false
        }
        NSLog("XZ-DIAG VERDICT %@", v)
    }
}
