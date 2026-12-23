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
    private var startingCapture = false
    var onMicIssue: ((String) -> Void)?

    // 下行的播放格式：必须 float32 非交错。
    // 用 Int16、或让引擎去取 mixer 当时的输出格式（未激活会话时是 0 Hz），
    // AVAudioEngine.connect 会抛 ObjC 异常（com.apple.coreaudio.avfaudio）直接把 App 打死。
    private var playFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!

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
            XZLog("XZ-AUDIO 会话配置失败: \(error.localizedDescription)")
        }
    }

    func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startEngineIfNeeded() {
        guard !started else { return }
        activateSession()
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
            XZLog("XZ-AUDIO 引擎已启动 播放=\(Int(playFormat.sampleRate))Hz/float32")
        } catch {
            XZLog("XZ-AUDIO 引擎启动失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 采集

    func startCapture() {
        guard !capturing, !startingCapture else { return }
        startingCapture = true
        activateSession()
        ensureMic { [weak self] ok in
            guard let self = self else { return }
            guard ok else {
                self.startingCapture = false
                XZLog("XZ-AUDIO 麦克风权限被拒绝")
                self.onMicIssue?("麦克风没被允许：设置 → 小智 → 麦克风，打开后再点按钮")
                return
            }
            self.startEngineIfNeeded()
            self.waitForInputFormat(attempt: 0)
        }
    }

    /// iOS 刚拿到麦克风权限 / 会话刚激活时，输入格式有一小段时间是 0Hz 0 声道，必须等它起来
    private func waitForInputFormat(attempt: Int) {
        guard startingCapture else { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        if fmt.sampleRate > 0, fmt.channelCount > 0 {
            beginTap(fmt: fmt)
            return
        }
        if attempt >= 10 {
            startingCapture = false
            XZLog("XZ-AUDIO 输入格式始终不可用 sr=\(fmt.sampleRate) ch=\(fmt.channelCount)")
            onMicIssue?("麦克风没起来：看看是不是被别的 App 占着，或杀掉 App 重开")
            return
        }
        // 第 4 次还没好，把引擎整个重建一次（引擎在无输入设备时启动会把 0 声道格式缓存下来）
        if attempt == 4 {
            XZLog("XZ-AUDIO 重建音频引擎")
            engine.stop()
            engine.reset()
            started = false
            activateSession()
            startEngineIfNeeded()
        }
        XZLog("XZ-AUDIO 等输入格式 \(attempt) sr=\(fmt.sampleRate) ch=\(fmt.channelCount)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.waitForInputFormat(attempt: attempt + 1)
        }
    }

    private func beginTap(fmt: AVAudioFormat) {
        guard startingCapture else { return }
        let input = engine.inputNode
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
        startingCapture = false
        XZLog("XZ-AUDIO 开始采集 in=\(fmt.sampleRate)Hz ch=\(fmt.channelCount) conv=\(converter != nil)")
    }

    var micPermissionText: String {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return "权限已允许"
            case .denied: return "权限被拒绝"
            default: return "权限未决定"
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted: return "权限已允许"
            case .denied: return "权限被拒绝"
            default: return "权限未决定"
            }
        }
    }

    func ensureMic(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: completion(true)
            case .denied: completion(false)
            default:
                AVAudioApplication.requestRecordPermission { ok in
                    DispatchQueue.main.async { completion(ok) }
                }
            }
        } else {
            let s = AVAudioSession.sharedInstance()
            switch s.recordPermission {
            case .granted: completion(true)
            case .denied: completion(false)
            default:
                s.requestRecordPermission { ok in DispatchQueue.main.async { completion(ok) } }
            }
        }
    }

    func stopCapture() {
        guard capturing || startingCapture else { return }
        if capturing { engine.inputNode.removeTap(onBus: 0) }
        capturing = false
        startingCapture = false
        pending.removeAll(keepingCapacity: true)
        XZLog("XZ-AUDIO 停止采集")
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
              let dst = buf.floatChannelData?[0] else { return }
        buf.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<Int(frames) { dst[i] = Float(base[i]) / 32768.0 }
        }
        player.scheduleBuffer(buf, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func ensurePlayFormat(_ rate: Double) {
        let target = max(8000.0, min(48000.0, rate))
        if abs(playFormat.sampleRate - target) < 1 { return }
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: target, channels: 1) else { return }
        playFormat = fmt
        guard started else { return }
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        XZLog("XZ-AUDIO 播放采样率切到 \(Int(target))Hz")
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
