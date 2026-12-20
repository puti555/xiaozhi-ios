import Security
import Foundation
import Network

/// 极简 MQTT 3.1.1 客户端（QoS0 + TLS 8883）。
/// 官方 xiaozhi 服务端把语音控制通道放在 MQTT 上（`publish_topic`），音频走 UDP，只有这条链路是开的。
final class MqttLink {
    struct Creds {
        var host: String
        var port: UInt16
        var clientId: String
        var username: String
        var password: String
        var publishTopic: String
        var useTLS: Bool
    }

    private let creds: Creds
    private var conn: NWConnection?
    private var buf = Data()
    private var pingTimer: DispatchSourceTimer?
    private var lastPacketId: UInt16 = 1
    private var opened = false
    private var closed = false

    var onReady: (() -> Void)?
    var onMessage: ((String, Data) -> Void)?
    var onClosed: ((String) -> Void)?

    init(creds: Creds) { self.creds = creds }

    // MARK: - 连接

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.noDelay = true
        var params: NWParameters
        if creds.useTLS {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, creds.host)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        params.allowLocalEndpointReuse = true

        guard let port = NWEndpoint.Port(rawValue: creds.port) else {
            onClosed?("端口不合法")
            return
        }
        let c = NWConnection(host: NWEndpoint.Host(creds.host), port: port, using: params)
        conn = c
        XZLog("XZ-MQTT 连接 \(creds.host):\(creds.port) tls=\(creds.useTLS) cid=\(creds.clientId.prefix(28))")
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                XZLog("XZ-MQTT TCP 就绪，发 CONNECT")
                self.sendConnect()
                self.readLoop()
            case .failed(let e):
                self.fail("连接失败 \(e.localizedDescription)")
            case .cancelled:
                break
            case .waiting(let e):
                XZLog("XZ-MQTT 等待网络 \(e.localizedDescription)")
            default:
                break
            }
        }
        c.start(queue: .global(qos: .userInitiated))
    }

    func stop(reason: String = "主动断开") {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel(); pingTimer = nil
        sendPacket(0xE0, Data())
        conn?.cancel()
        conn = nil
        if opened { onClosed?(reason) }
    }

    private func fail(_ why: String) {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel(); pingTimer = nil
        conn?.cancel(); conn = nil
        XZLog("XZ-MQTT \(why)")
        onClosed?(why)
    }

    // MARK: - 发包

    func publish(_ text: String) {
        let topic = creds.publishTopic.isEmpty ? "device-server" : creds.publishTopic
        guard let td = topic.data(using: .utf8), let pd = text.data(using: .utf8) else { return }
        var body = Data()
        body.append(be16(UInt16(td.count)))
        body.append(td)
        body.append(pd)
        sendPacket(0x30, body)
    }

    private func sendConnect() {
        var vh = Data()
        vh.append(str("MQTT"))
        vh.append(4)                    // 协议级别 3.1.1
        vh.append(0xC2)                 // clean session + username + password
        vh.append(be16(120))            // keepalive
        var pl = Data()
        pl.append(str(creds.clientId))
        pl.append(str(creds.username))
        pl.append(str(creds.password))
        sendPacket(0x10, vh + pl)
    }

    private func subscribe(_ topic: String) {
        lastPacketId &+= 1
        var body = Data()
        body.append(be16(lastPacketId))
        body.append(str(topic))
        body.append(0)                  // QoS0
        sendPacket(0x82, body)
    }

    private func sendPacket(_ header: UInt8, _ body: Data) {
        guard let c = conn else { return }
        var d = Data([header])
        d.append(varint(body.count))
        d.append(body)
        c.send(content: d, completion: .contentProcessed { err in
            if let err = err { XZLog("XZ-MQTT 发送失败 \(err.localizedDescription)") }
        })
    }

    // MARK: - 收包

    private func readLoop() {
        guard let c = conn else { return }
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buf.append(data)
                self.drain()
            }
            if let err = err {
                self.fail("读失败 \(err.localizedDescription)")
                return
            }
            if done {
                self.fail("服务端关闭连接")
                return
            }
            self.readLoop()
        }
    }

    private func drain() {
        while buf.count >= 2 {
            let header = buf[buf.startIndex]
            var mult = 1, len = 0, idx = buf.startIndex + 1
            var ok = false
            while idx < buf.endIndex {
                let b = Int(buf[idx])
                len += (b & 0x7F) * mult
                idx += 1
                if b & 0x80 == 0 { ok = true; break }
                mult *= 128
                if mult > 128 * 128 * 128 { break }
            }
            guard ok, buf.count >= (idx - buf.startIndex) + len else { return }
            let body = buf.subdata(in: idx..<(idx + len))
            buf.removeSubrange(buf.startIndex..<(idx + len))
            handle(header: header, body: body)
        }
    }

    private func handle(header: UInt8, body: Data) {
        switch header & 0xF0 {
        case 0x20:                       // CONNACK
            let rc = body.count >= 2 ? body[body.startIndex + 1] : 0xFF
            XZLog("XZ-MQTT CONNACK rc=\(rc)")
            guard rc == 0 else { fail("服务端拒绝 rc=\(rc)"); return }
            opened = true
            subscribe("device-server")
            startPing()
            onReady?()
        case 0x30:                       // PUBLISH
            var i = body.startIndex
            guard body.count >= 2 else { return }
            let tl = Int(body[i]) << 8 | Int(body[i + 1])
            i += 2
            guard body.endIndex >= i + tl else { return }
            let topic = String(data: body.subdata(in: i..<(i + tl)), encoding: .utf8) ?? ""
            i += tl
            let qos = (header >> 1) & 0x03
            if qos > 0, body.endIndex >= i + 2 { i += 2 }
            let payload = body.subdata(in: i..<body.endIndex)
            onMessage?(topic, payload)
        case 0xD0:
            break                        // PINGRESP
        default:
            break
        }
    }

    private func startPing() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in self?.sendPacket(0xC0, Data()) }
        t.resume()
        pingTimer = t
    }

    // MARK: - 编码工具

    private func be16(_ v: UInt16) -> Data {
        Data([UInt8(v >> 8), UInt8(v & 0xFF)])
    }

    private func str(_ s: String) -> Data {
        let d = Data(s.utf8)
        var out = be16(UInt16(min(d.count, 65535)))
        out.append(d.prefix(65535))
        return out
    }

    private func varint(_ n: Int) -> Data {
        var v = n, out = Data()
        repeat {
            var b = UInt8(v % 128)
            v /= 128
            if v > 0 { b |= 0x80 }
            out.append(b)
        } while v > 0
        return out
    }
}
