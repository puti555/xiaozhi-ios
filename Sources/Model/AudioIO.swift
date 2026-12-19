import Foundation
import AVFoundation

/// 采集 / 播放 / 本地断句。
///
/// 采集：输入节点 tap → 重采样成 16 kHz 单声道 Int16 → 按 960 样本（60 ms）切帧交给上层做 Opus 编码。
/// 播放：收到的下行 Opus 解成 Int16 PCM 后，按服务端给的采样率连续排进播放节点。
/// 断句：对每帧算 RMS，静音超过阈值时长即认为「说完了」。
final class AudioIO {

    // MARK: - 引擎

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var started = false

    // 上行的目标格式：16 kHz / 单声道 / Int16
    private let upFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: 16000,
                                         channels: 1,
                                         interleaved: true)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var pending: [Int16] = []
    private let frameSamples = 960
    private var capturing = false

    // 下行的播放格式（服务端可能给 16k 或 24k）
    private var playFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                           sampleRate: 16000,
                                           channels: 1,
                                           interleaved: true)!

    // 断句
    private var hasVoice = false
    private var lastVoiceAt: CFAbsoluteTime = 0
    private var vadArmed = false
    private let silenceToEnd: CFAbsoluteTime = 0.9

    // 回调（都在音频线程，上层自行切主线程）
    var onFrame: ((Data) -> Void)?
    var onSpeechEnd: (() -> Void)?
    var onLevel: ((Float) -> Void)?

    var volume: Float = 1.0 {
        didSet { player.volume = volume }
    }

    // MARK: - 会话

    func activateSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            // 实测能出声的组合：playAndRecord + default 模式 + 强制扬声器。
            // 不用 gameChat / voice-processing：那条路会把输出整条接管，表现为「有字幕没声音」。
            try s.setCategory(.playAndRecord,
                              mode: .default,
                              options: [.defaultToSpeaker, .allowBluetooth])
            try s.overrideOutputAudioPort(.speaker)
            try s.setActive(true)
            try s.setPreferredSampleRate(48000)
            try s.setPreferredIOBufferDuration(0.02)
        } catch {
            NSLog("XZ-AUDIO 会话配置失败: \(error.localizedDescription)")
        }
    }

    func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startEngineIfNeeded() {
        guard !started else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        player.volume = volume
        engine.prepare()
        if engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
        do {
            try engine.start()
            started = true
            NSLog("XZ-AUDIO 引擎已启动")
        } catch {
            NSLog("XZ-AUDIO 引擎启动失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 采集

    func startCapture() {
        guard !capturing else { return }
        activateSession()
        startEngineIfNeeded()

        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            NSLog("XZ-AUDIO 输入格式不可用（模拟器无麦克风）")
            return
        }
        inputFormat = fmt
        converter = AVAudioConverter(from: fmt, to: upFormat)
        pending.removeAll(keepingCapacity: true)
        hasVoice = false
        vadArmed = false
        lastVoiceAt = CFAbsoluteTimeGetCurrent()

        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
            self?.handleInput(buffer)
        }
        capturing = true
        NSLog("XZ-AUDIO 开始采集 in=\(fmt.sampleRate)Hz ch=\(fmt.channelCount)")
    }

    func stopCapture() {
        guard capturing else { return }
        engine.inputNode.removeTap(onBus: 0)
        capturing = false
        pending.removeAll(keepingCapacity: true)
        NSLog("XZ-AUDIO 停止采集")
    }

    var isCapturing: Bool { capturing }

    private func handleInput(_ buffer: AVAudioPCMBuffer) {
        guard let converter = converter, let inputFormat = inputFormat else { return }
        let ratio = 16000.0 / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: upFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if err != nil { return }
        guard out.frameLength > 0, let ptr = out.int16ChannelData?[0] else { return }

        let n = Int(out.frameLength)
        pending.reserveCapacity(pending.count + n)
        for i in 0..<n { pending.append(ptr[i]) }

        while pending.count >= frameSamples {
            let frame = Array(pending[0..<frameSamples])
            pending.removeFirst(frameSamples)

            // 音量 + 断句判定
            var sum = 0.0
            for v in frame { sum += Double(v) * Double(v) }
            let rms = (sum / Double(frameSamples)).squareRoot()
            let level = Float(min(1.0, rms / 6000.0))
            onLevel?(level)

            let now = CFAbsoluteTimeGetCurrent()
            if Double(rms) > 500 {
                hasVoice = true
                lastVoiceAt = now
                vadArmed = true
            } else if vadArmed, hasVoice, now - lastVoiceAt > silenceToEnd {
                vadArmed = false
                hasVoice = false
                onSpeechEnd?()
            }

            let data = frame.withUnsafeBytes { Data($0) }
            onFrame?(data)
        }
    }

    // MARK: - 播放

    /// 把一帧 Opus 解出来排队播放。
    func play(opus packet: Data, codec: OpusCodec?, sampleRate: Double) {
        guard let codec = codec, let pcm = codec.decode(opus: packet, sampleRate: Int(sampleRate)) else { return }
        play(pcm: pcm, sampleRate: sampleRate)
    }

    func play(pcm: Data, sampleRate: Double) {
        startEngineIfNeeded()
        ensurePlayFormat(sampleRate)
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: frames),
              let dst = buf.int16ChannelData?[0] else { return }
        buf.frameLength = frames
        pcm.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(dst, base, pcm.count)
            }
        }
        player.scheduleBuffer(buf, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func ensurePlayFormat(_ rate: Double) {
        let target = max(8000.0, min(48000.0, rate))
        if abs(playFormat.sampleRate - target) < 1 { return }
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: target, channels: 1, interleaved: true) else { return }
        playFormat = fmt
        guard started else { return }
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        NSLog("XZ-AUDIO 播放采样率切到 \(Int(target))Hz")
    }

    /// 打断：立刻清空已排队的声音。
    func stopPlayback() {
        player.stop()
        if started { player.play() }
    }

    func shutdown() {
        stopCapture()
        stopPlayback()
        if started {
            engine.stop()
            started = false
        }
        deactivateSession()
    }
}
