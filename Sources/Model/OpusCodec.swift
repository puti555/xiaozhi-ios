import Foundation
// opus 的 C 接口由桥接头 Sources/opus-bridge.h 引入（见 project.yml 的 SWIFT_OBJC_BRIDGING_HEADER）

/// 真正的 Opus 编解码（对齐参考 iOS 客户端的 16kHz / 单声道 / 60ms 一帧）。
///
/// 参数口径来自参考包：
/// - 上行 `{"format":"opus","sample_rate":16000,"channels":1,"frame_duration":60}`
/// - 每帧 960 样本（16000 × 0.06）
/// - 应用类型用 VOIP（语音通话，带降噪与丢包隐藏，比 AUDIO 更适合对话）
final class OpusCodec: AudioCodec {
    static let frameSamples = 960          // 60ms @ 16kHz
    static let sampleRate = 16000

    private var encoder: OpaquePointer?
    private var decoder: OpaquePointer?
    private var decoderRate: Int32 = 0
    private let outCapacity = 4096         // 一帧 Opus 最大远小于此

    /// 建不出来就返回 nil，调用方退回占位实现，不会崩。
    init?() {
        var err: Int32 = -1
        // 2048 = OPUS_APPLICATION_VOIP
        let enc = opus_encoder_create(Int32(Self.sampleRate), 1, 2048, &err)
        guard err == 0, let enc = enc else { return nil }   // OPUS_OK = 0
        encoder = enc
        decoderRate = Int32(Self.sampleRate)
        var err2: Int32 = -1
        let dec = opus_decoder_create(decoderRate, 1, &err2)
        if err2 != 0 || dec == nil {
            opus_encoder_destroy(enc)
            encoder = nil
            return nil
        }
        decoder = dec
    }

    deinit {
        if let e = encoder { opus_encoder_destroy(e) }
        if let d = decoder { opus_decoder_destroy(d) }
    }

    // MARK: - 上行：PCM(Int16LE) -> Opus
    func encode(pcm: Data) -> Data? {
        guard let enc = encoder else { return nil }
        // 对齐到整帧，短了就补静音，长了只取第一帧（采集回调本来就是按帧来的）
        var samples = [Int16](repeating: 0, count: Self.frameSamples)
        let n = min(pcm.count / 2, Self.frameSamples)
        pcm.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                samples.withUnsafeMutableBytes { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: base, count: n * 2))
                }
            }
        }
        var out = [UInt8](repeating: 0, count: outCapacity)
        let written: Int32 = samples.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sp = src.baseAddress, let dp = dst.baseAddress else { return -1 }
                return opus_encode(enc, sp, Int32(Self.frameSamples), dp, Int32(outCapacity))
            }
        }
        guard written > 0 else { return nil }
        return Data(out.prefix(Int(written)))
    }

    // MARK: - 下行：Opus -> PCM(Int16LE)
    func decode(opus packet: Data, sampleRate: Int) -> Data? {
        let rate = Int32(max(8000, min(sampleRate, 48000)))
        if decoder == nil || rate != decoderRate {
            if let d = decoder { opus_decoder_destroy(d) }
            var err: Int32 = 0
            decoder = opus_decoder_create(rate, 1, &err)
            decoderRate = rate
            if decoder == nil { return nil }
        }
        guard let dec = decoder else { return nil }
        // 最长 120ms 帧
        let maxSamples = Int(rate) * 120 / 1000
        var pcmOut = [Int16](repeating: 0, count: maxSamples)
        let got: Int32 = packet.withUnsafeBytes { raw in
            pcmOut.withUnsafeMutableBufferPointer { dst in
                guard let ip = raw.bindMemory(to: UInt8.self).baseAddress,
                      let op = dst.baseAddress else { return -1 }
                return opus_decode(dec, ip, Int32(packet.count), op, Int32(maxSamples), 0)
            }
        }
        guard got > 0 else { return nil }
        return pcmOut.withUnsafeBytes { Data($0.prefix(Int(got) * 2)) }
    }
}

extension OpusCodec {
    /// 生成一段正弦波，编码再解码，检查能量还在——用于 CI 里"真跑一次编解码"。
    static func selfTest() -> String {
        guard let codec = OpusCodec() else { return "FAIL:编码器建不起来" }
        var pcm = [Int16](repeating: 0, count: 960)
        for i in 0..<960 {
            pcm[i] = Int16(sin(Double(i) * 2 * .pi * 440 / 16000) * 12000)
        }
        let pcmData = pcm.withUnsafeBytes { Data($0) }
        guard let packet = codec.encode(pcm: pcmData), packet.count > 10 else {
            return "FAIL:编码没出帧"
        }
        guard let back = codec.decode(opus: packet, sampleRate: 16000), back.count > 100 else {
            return "FAIL:解码没出 PCM"
        }
        // 回放能量应当接近原始（Opus 有损但不会是静音）
        var sum = 0.0
        back.withUnsafeBytes { raw in
            let arr = raw.bindMemory(to: Int16.self)
            for v in arr { sum += Double(v) * Double(v) }
        }
        let rms = (sum / Double(back.count / 2)).squareRoot()
        let ok = rms > 500
        return "\(ok ? "OK" : "FAIL") opus=\(packet.count)B pcm=\(back.count)B rms=\(Int(rms))"
    }
}