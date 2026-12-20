import Foundation
import Network
import CommonCrypto
import CryptoKit

/// MQTT 通道协商出来的 UDP 音频通道：16 字节头 + AES-128-CTR 加密的 Opus 负载。
/// 包头布局（网络字节序）：type|flags|payload_len(2)|ssrc(4)|timestamp(4)|sequence(4)
final class UdpAudioLink {
    struct Params {
        var host: String
        var port: UInt16
        var key: Data        // 16 字节
        var nonce: Data      // 16 字节
    }

    private let p: Params
    private var conn: NWConnection?
    private var closed = false
    private var seq: UInt32 = 0
    private var remoteSeq: UInt32 = 0

    var onAudio: ((Data, Double) -> Void)?
    var onClosed: ((String) -> Void)?

    init(params: Params) { self.p = params }

    func start() {
        let udp = NWProtocolUDP.Options()
        let params = NWParameters(dtls: nil, udp: udp)
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: p.port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(p.host), port: port, using: params)
        conn = c
        XZLog("XZ-UDP 打开 \(p.host):\(p.port)")
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.ping()
                self.readLoop()
            case .failed(let e):
                guard !self.closed else { return }
                XZLog("XZ-UDP 失败 \(e.localizedDescription)")
                self.closed = true
                self.onClosed?("UDP 失败")
            default:
                break
            }
        }
        c.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        guard !closed else { return }
        closed = true
        conn?.cancel(); conn = nil
    }

    // MARK: - 发送

    func send(opus: Data, timestamp: UInt32) {
        guard let c = conn, !closed else { return }
        seq &+= 1
        var h = p.nonce
        h[0] = 0x01
        h[1] = 0x00
        let len = UInt16(min(opus.count, 65535))
        h[2] = UInt8(len >> 8); h[3] = UInt8(len & 0xFF)
        h[8] = UInt8((timestamp >> 24) & 0xFF); h[9] = UInt8((timestamp >> 16) & 0xFF)
        h[10] = UInt8((timestamp >> 8) & 0xFF); h[11] = UInt8(timestamp & 0xFF)
        h[12] = UInt8((seq >> 24) & 0xFF); h[13] = UInt8((seq >> 16) & 0xFF)
        h[14] = UInt8((seq >> 8) & 0xFF); h[15] = UInt8(seq & 0xFF)

        guard let ct = Self.aesCTR(opus, key: p.key, iv: h) else { return }
        var d = h
        d.append(ct)
        c.send(content: d, completion: .contentProcessed { _ in })
    }

    /// PING：同头部 + 16 字节截断 HMAC-SHA256，用来确认 UDP 双向可达
    private func ping() {
        guard let c = conn else { return }
        seq &+= 1
        var h = p.nonce
        h[0] = 0x02; h[1] = 0x00
        h[2] = 0; h[3] = 0
        let ts = UInt32(Date().timeIntervalSince1970)
        h[8] = UInt8((ts >> 24) & 0xFF); h[9] = UInt8((ts >> 16) & 0xFF)
        h[10] = UInt8((ts >> 8) & 0xFF); h[11] = UInt8(ts & 0xFF)
        h[12] = UInt8((seq >> 24) & 0xFF); h[13] = UInt8((seq >> 16) & 0xFF)
        h[14] = UInt8((seq >> 8) & 0xFF); h[15] = UInt8(seq & 0xFF)
        let mac = HMAC<SHA256>.authenticationCode(for: h, using: SymmetricKey(data: p.key))
        var d = h
        d.append(contentsOf: mac.prefix(16))
        c.send(content: d, completion: .contentProcessed { _ in })
        XZLog("XZ-UDP PING 发出")
    }

    // MARK: - 接收

    private func readLoop() {
        guard let c = conn else { return }
        c.receiveMessage { [weak self] data, _, _, err in
            guard let self = self, !self.closed else { return }
            if let err = err {
                XZLog("XZ-UDP 读失败 \(err.localizedDescription)")
                self.closed = true
                self.onClosed?("UDP 读失败")
                return
            }
            if let data = data, data.count >= 16 { self.handle(data) }
            self.readLoop()
        }
    }

    private func handle(_ d: Data) {
        let h = d.prefix(16)
        let type = d[d.startIndex]
        if type == 0x03 {
            XZLog("XZ-UDP PONG 收到，UDP 通道双向可达")
            return
        }
        guard type == 0x01 else { return }
        let len = Int(d[d.startIndex + 2]) << 8 | Int(d[d.startIndex + 3])
        guard d.count >= 16 + len else { return }
        let s = UInt32(d[d.startIndex + 12]) << 24 | UInt32(d[d.startIndex + 13]) << 16
              | UInt32(d[d.startIndex + 14]) << 8 | UInt32(d[d.startIndex + 15])
        if s <= remoteSeq { return }
        remoteSeq = s
        let ct = d.subdata(in: (d.startIndex + 16)..<(d.startIndex + 16 + len))
        guard let pt = Self.aesCTR(ct, key: p.key, iv: Data(h)) else { return }
        let ts = Double(UInt32(d[d.startIndex + 8]) << 24 | UInt32(d[d.startIndex + 9]) << 16
                        | UInt32(d[d.startIndex + 10]) << 8 | UInt32(d[d.startIndex + 11]))
        onAudio?(pt, ts)
    }

    // MARK: - AES-128-CTR

    static func aesCTR(_ input: Data, key: Data, iv: Data) -> Data? {
        guard key.count == 16, iv.count == 16, !input.isEmpty else { return nil }
        var cryptor: CCCryptorRef?
        var out = Data(count: input.count)
        let created = key.withUnsafeBytes { kb -> CCCryptorStatus in
            iv.withUnsafeBytes { ib -> CCCryptorStatus in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt),
                                        CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES),
                                        CCPadding(ccNoPadding),
                                        ib.baseAddress,
                                        kb.baseAddress,
                                        key.count,
                                        nil, 0, 0,
                                        CCModeOptions(kCCModeOptionCTR_BE),
                                        &cryptor)
            }
        }
        guard created == kCCSuccess, let c = cryptor else {
            XZLog("XZ-UDP AES 初始化失败 \(created)")
            return nil
        }
        defer { CCCryptorRelease(c) }
        var moved = 0
        let st = input.withUnsafeBytes { ib in
            out.withUnsafeMutableBytes { ob in
                CCCryptorUpdate(c, ib.baseAddress, input.count, ob.baseAddress, input.count, &moved)
            }
        }
        guard st == kCCSuccess else {
            XZLog("XZ-UDP AES 执行失败 \(st)")
            return nil
        }
        return out
    }
}
