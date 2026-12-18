import Foundation
import AVFoundation

/// 音频常量（对齐安卓 XzCore 与参考官方 iOS 客户端协议帧）。
enum AudioConst {
    static let sr = 16000
    static let channels = 1
    static let frameMs = 60
    static let frame = sr * frameMs / 1000   // 960 样本/帧
}

/// 编解码抽象：Mac 上接入 SPM Opus 库后填充实现（libopus 或 Concentus）。
protocol AudioCodec {
    /// 采集 PCM（16kHz 单声道 Int16）-> Opus 帧（上行）
    func encode(pcm: Data) -> Data?
    /// Opus 帧 -> 下行 PCM（16kHz 单声道 Int16），采样率按服务端 audio_params 重建
    func decode(opus: Data, sampleRate: Int) -> Data?
}

/// 占位实现：首版出包前必须替换为真实 Opus 编解码（见 Mac 编译手册）。
final class PlaceholderCodec: AudioCodec {
    func encode(pcm: Data) -> Data? { pcm }
    func decode(opus: Data, sampleRate: Int) -> Data? { opus }
}

/// 麦克风采集 / 扬声器播放调度。
///
/// 回声消除与打断口径参考官方 iOS 客户端（拆解 IPA 实证）：
/// - 会话：PlayAndRecord + GameChat，允许蓝牙，默认扬声器；
/// - `inputNode.setVoiceProcessingEnabled(true)` 开启系统 voice-processing，
///   由系统做 AEC 回声消除 / AGC 自动增益 / 降噪，播放器输出作为回声参考信号；
/// - 低延迟采集播放链路：inputNode tap + mainMixerNode + playerNode；
/// - 打断：采集回调内做 RMS 能量 VAD，连续 N 帧超阈值即判定有人声，触发打断（barge-in）。
final class AudioEngine {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var codec: AudioCodec?
    private var playerAttached = false

    private(set) var running = false

    /// 打断连续达标帧数（1–12，每帧约 60ms），越多越不容易误触（对齐安卓 bargeHoldFrames）。
    var bargeHoldFrames: Int = 3
    /// RMS 能量阈值（0–1），真机上按 8 Plus / 13 Pro Max 调参。
    var rmsThreshold: Double = 0.08

    private var bargeFrameCount = 0
    var onBargeIn: (() -> Void)?

    func attach(codec: AudioCodec) { self.codec = codec }

    // MARK: - 采集
    func startMic(onFrame: @escaping (Data) -> Void) throws {
        if running { return }
        let session = AVAudioSession.sharedInstance()
        // 对齐参考：PlayAndRecord + GameChat，允许蓝牙，默认扬声器出音。
        try session.setCategory(.playAndRecord,
                                mode: .gameChat,
                                options: [.allowBluetooth, .defaultToSpeaker])
        try session.overrideOutputAudioPort(.speaker)
        try session.setActive(true)

        let input = engine.inputNode
        // 开启 voice-processing：系统级 AEC / AGC / 降噪。
        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            // 部分老机型不支持，退回普通采集；AEC 效果下降但不阻塞出包。
        }

        // 播放器接进引擎，作为回声参考信号；只挂载一次，重连不重复 attach。
        if !playerAttached {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: nil)
            playerAttached = true
        }

        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(AudioConst.frame), format: format) { [weak self] buffer, _ in
            guard let self = self, let pcm = Self.pcmData(buffer) else { return }
            self.detectBarge(pcm: pcm)
            onFrame(pcm)
        }
        try engine.start()
        playerNode.play()
        running = true
    }

    func stopMic() {
        playerNode.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        bargeFrameCount = 0
        running = false
    }

    // MARK: - 下行播放
    /// 解码 Opus 帧并入队播放；sampleRate 按服务端 hello 帧 audio_params 传入。
    func play(opus: Data, sampleRate: Int) {
        guard let codec = codec,
              let pcm = codec.decode(opus: opus, sampleRate: sampleRate),
              let buffer = Self.makePcmBuffer(pcm: pcm, sampleRate: sampleRate) else { return }
        playerNode.scheduleBuffer(buffer, completionHandler: nil)
    }

    // MARK: - 打断 VAD
    private func detectBarge(pcm: Data) {
        let rms = Self.rms(pcm)
        if rms >= rmsThreshold {
            bargeFrameCount += 1
            if bargeFrameCount >= bargeHoldFrames {
                onBargeIn?()
                bargeFrameCount = 0
            }
        } else {
            bargeFrameCount = 0
        }
    }

    private static func rms(_ pcm: Data) -> Double {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { return 0 }
        return pcm.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            var sum: Double = 0
            for i in 0..<count {
                let v = Double(ptr[i]) / 32768.0
                sum += v * v
            }
            return sqrt(sum / Double(count))
        }
    }

    // MARK: - PCM 工具
    private static func pcmData(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let channel = buffer.int16ChannelData?[0] else { return nil }
        let count = Int(buffer.frameLength)
        return Data(bytes: channel, count: count * MemoryLayout<Int16>.size)
    }

    private static func makePcmBuffer(pcm: Data, sampleRate: Int) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                        sampleRate: Double(sampleRate),
                                        channels: 1, interleaved: false) else { return nil }
        let frameCount = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        buffer.frameLength = frameCount
        pcm.withUnsafeBytes { raw in
            guard let dst = buffer.int16ChannelData?[0],
                  let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            memcpy(dst, src, Int(frameCount) * MemoryLayout<Int16>.size)
        }
        return buffer
    }
}
