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
    /// 播放单独一套引擎：采集那套开了 voice-processing（会接管输出，声音出不来），
    /// 播放必须走干净的一路，才能真的从喇叭出声。
    private let outEngine = AVAudioEngine()
    private let outNode = AVAudioPlayerNode()
    private var outReady = false
    private let playerNode = AVAudioPlayerNode()
    private var codec: AudioCodec?
    private var playerAttached = false

    private(set) var running = false
    /// 诊断用：已上行帧数 / 最近一秒麦克风峰值（0–1）
    private(set) var framesSent = 0
    private(set) var lastPeak: Double = 0
    private var peakWindow: Double = 0
    private var logCountdown = 0

    /// 打断连续达标帧数（1–12，每帧约 60ms），越多越不容易误触（对齐安卓 bargeHoldFrames）。
    var bargeHoldFrames: Int = 3
    /// RMS 能量阈值（0–1），真机上按 8 Plus / 13 Pro Max 调参。
    var rmsThreshold: Double = 0.08
    /// 用户设置里的「打断」开关；关掉就永不打断
    var bargeEnabled = true
    /// 小智是否正在说话（由上层 tts start/stop 同步），用来彻底禁掉播放中的自动打断
    var speakingHint = false

    private var bargeFrameCount = 0
    /// tap 是否真的装上了：没装就 removeTap 会抛 ObjC 异常直接闪退（绑定成功那一下最常触发）
    private var tapInstalled = false
    var onBargeIn: (() -> Void)?

    /// 扬声器侧统一用 48k 单声道 Float 播放，解码出来的 PCM 先转成这个格式再入队，
    /// 避免"节点格式与缓冲格式不一致"的运行时崩。
    private let outRate: Double = 48000
    private var micConverter: AVAudioConverter?
    private var micOutFormat: AVAudioFormat?
    private var pending: [Int16] = []
    private var converterSrcDesc = ""

    func attach(codec: AudioCodec) { self.codec = codec }

    /// 播放节点固定按 48k 单声道接进混音器（只挂一次）。
    private var usePlayerNode = false
    /// 已排进 playerNode 但还没播完的帧数（播放完成回调里减）
    private var pnPending = 0
    /// 连续缓冲在真机上万一不推进，自动退回逐块播放（声音优先，绝不静音）
    private var pnFallback = false
    private var playProbeArmed = false


    /// 播放节点的连接格式 = 服务器实际采样率（一般 16k），由引擎内部一次性做连续重采样。
    /// 以前是每帧新建一个 AVAudioConverter 把 16k 转 48k：重采样器有滤波器内部状态，
    /// 每帧重建就等于每帧从零起振，帧边界必然跳变——那串"哒哒哒/滴滴滴"就是这么来的。
    private var playNodeFormat: AVAudioFormat?
    private func ensurePlayerAttached(format: AVAudioFormat) {
        if let f = playNodeFormat, f.sampleRate == format.sampleRate,
           f.channelCount == format.channelCount { return }
        if playerAttached {
            playerNode.stop()
            engine.disconnectNodeOutput(playerNode)
        } else {
            engine.attach(playerNode)
            playerAttached = true
        }
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        playNodeFormat = format
        if engine.isRunning { playerNode.play() }
        NSLog("XZ-AUDIO PLAY-FMT %.0f", format.sampleRate)
    }

    private var inputMixer: AVAudioMixerNode?
    private var outputRouted = false
    /// 诊断：收到并成功入队的播放帧数 / 最后一次丢弃原因
    private(set) var playFrames = 0
    private(set) var lastDrop = ""

    /// 显式把主混音器接到输出节点：开启 voice-processing 后，系统会把输出换成
    /// VP 的 IO，自动连接有时不生效——表现就是"字幕有、就是没声"。
    private func ensureOutputRouted() {
        if outputRouted { return }
        guard engine.outputNode.inputFormat(forBus: 0).channelCount > 0 else { return }
        let fmt = engine.outputNode.inputFormat(forBus: 0)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: fmt)
        outputRouted = true
        NSLog("XZ-AUDIO OUTPUT-ROUTED %dch@%.0f", fmt.channelCount, fmt.sampleRate)
    }

    /// 把麦克风输入接进音频图（音量 0，不进扬声器），让引擎真的去拉输入流。
    private func ensureInputRouted(_ fmt: AVAudioFormat) {
        if inputMixer != nil { return }
        let m = AVAudioMixerNode()
        engine.attach(m)
        engine.connect(engine.inputNode, to: m, format: fmt)
        engine.connect(m, to: engine.mainMixerNode, format: fmt)
        m.outputVolume = 0
        inputMixer = m
        NSLog("XZ-MIC INPUT-ROUTED %dch@%.0f", fmt.channelCount, fmt.sampleRate)
    }

    // MARK: - 采集
    func startMic(onFrame: @escaping (Data) -> Void) throws {
        if running { return }
        let session = AVAudioSession.sharedInstance()
        // 权限没给就别硬开：直接给一句用户看得懂的话，不然后面全是"没反应"。
        if session.recordPermission == .denied {
            throw NSError(domain: "AudioEngine", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "麦克风权限被关闭了。到 设置 → 隐私与安全性 → 麦克风 里把「小智叨叨」打开，再点麦克风"])
        }
        // 对齐参考：PlayAndRecord + GameChat，允许蓝牙，默认扬声器出音。
        // 照参考包：PlayAndRecord + GameChat + 系统 voice-processing（回声消除/降噪）。
        // 不消回声就只能半双工——一插话就被自己的声音顶掉，打断也就永远做不出来。
        try session.setCategory(.playAndRecord,
                                mode: .default,
                                options: [.allowBluetooth, .defaultToSpeaker])
        try session.overrideOutputAudioPort(.speaker)
        try session.setActive(true)

        let input = engine.inputNode
        // 开启系统回声消除：喇叭放出来的声音不再被当成"用户在说话"。
        // 不开 voice-processing：它会把输出整条接管，实测结果就是"有字幕、没声音"。
        if input.isVoiceProcessingEnabled {
            do { try input.setVoiceProcessingEnabled(false) }
            catch { NSLog("XZ-MIC VP 关闭失败 %@", error.localizedDescription) }
        }

        // 播放器接进引擎（与采集同一套，AEC 才拿得到回声参考信号）；只挂一次。
        ensurePlayerAttached(format: AVAudioFormat(standardFormatWithSampleRate: Double(AudioConst.sr),
                                                   channels: 1)!)
        ensureOutputRouted()
        // 采集不需要把输入接进音频图（那是 voice-processing 的做法），tap 会自己拉流。
        // 绝不把麦克风接到扬声器混音器上（那是一旦 volume 失效就啸叫的隐患）
        if inputMixer != nil, let m = inputMixer {
            engine.disconnectNodeOutput(engine.inputNode)
            engine.disconnectNodeOutput(m)
            engine.detach(m)
            inputMixer = nil
        }
        let inFmt = input.outputFormat(forBus: 0)
        NSLog("XZ-MIC 输入格式 %dch@%.0f", inFmt.channelCount, inFmt.sampleRate)

        // 硬件采样率（一般 48k）→ 16k 单声道 Int16，再按 960 样本切帧。
        var hw = input.outputFormat(forBus: 0)
        if hw.channelCount == 0 || hw.sampleRate < 8000 { hw = input.inputFormat(forBus: 0) }
        guard hw.channelCount > 0, hw.sampleRate >= 8000 else {
            throw NSError(domain: "AudioEngine", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "这台手机的麦克风打不开（输入格式为空），换蓝牙耳机或重启手机再试"])
        }
        NSLog("XZ-MIC START hw=%dch@%.0f vp=%d", hw.channelCount, hw.sampleRate,
              input.isVoiceProcessingEnabled ? 1 : 0)
        framesSent = 0; lastPeak = 0; peakWindow = 0; logCountdown = 0
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(AudioConst.sr),
                                         channels: 1, interleaved: false) else {
            throw NSError(domain: "AudioEngine", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "采集格式创建失败"])
        }
        // 转换器只是兜底（tap 已经要的是 16k），建不出来也不算致命。
        micConverter = AVAudioConverter(from: hw, to: target)
        micOutFormat = target
        pending.removeAll(keepingCapacity: true)

        frameSink = onFrame
        // tap 直接要 16k 单声道 Int16：系统自己插转换，省掉 AVAudioConverter 这一段
        // （真机上转换器一报错就被静默丢掉，也是 0 帧的来源之一）。
        // tap 格式必须是硬件输入格式，给别的采样率在某些机型上会抛异常；
        // bufferSize 必须是 2 的幂，4800/任意值也可能抛。
        input.installTap(onBus: 0, bufferSize: 2048, format: hw) { [weak self] buffer, _ in
            self?.consumeMic(buffer, onFrame: onFrame)
        }
        tapInstalled = true
        // inputNode 不接入音频图时，引擎需要显式拉输入流；prepared 后再起，
        // 起不来就抛错给界面，别装作在跑。
        engine.prepare()
        try engine.start()
        playerNode.play()
        // 连续缓冲播放（块与块首尾相接，没有拼接杂音）。不碰 voice-processing，
        // 万一这套在真机上不推进，播放探针会自动切回逐块播，不会出现没声音。
        usePlayerNode = engine.isRunning
        pnFallback = false
        NSLog("XZ-MIC PLAY-PATH %@", usePlayerNode ? "playerNode" : "fallback")
        running = true
        scheduleNoDataProbe()
    }

    /// 起来 1.5 秒还一帧没进来，就当 tap 没接上，重装一次（真机偶发）。
    private var frameSink: ((Data) -> Void)?
    private var probeGen = 0
    private func scheduleNoDataProbe() {
        probeGen += 1
        let g = probeGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.running, g == self.probeGen else { return }
            if self.framesSent == 0 { self.reinstallTap() }
        }
    }

    private func reinstallTap() {
        guard let sink = frameSink else { return }
        NSLog("XZ-MIC NODATA 重装 tap")
        let input = engine.inputNode
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        var hw = input.inputFormat(forBus: 0)
        if hw.channelCount == 0 || hw.sampleRate < 8000 { hw = input.outputFormat(forBus: 0) }
        if hw.channelCount > 0, hw.sampleRate > 0 { ensureInputRouted(hw) }
        guard hw.channelCount > 0, hw.sampleRate >= 8000,
              let target = micOutFormat else {
            NSLog("XZ-MIC NODATA 重装失败：格式不可用")
            running = false
            return
        }
        micConverter = AVAudioConverter(from: hw, to: target)
        pending.removeAll()
        framesSent = 0
        input.installTap(onBus: 0, bufferSize: 2048, format: hw) { [weak self] buffer, _ in
            self?.consumeMic(buffer, onFrame: sink)
        }
        tapInstalled = true
        do { try engine.start() } catch {
            NSLog("XZ-MIC NODATA 重启引擎失败 %@", error.localizedDescription)
            running = false
            return
        }
        if !playerNode.isPlaying { playerNode.play() }
        NSLog("XZ-MIC NODATA 重装完成 hw=%dch@%.0f", hw.channelCount, hw.sampleRate)
    }

    /// 采集链路自检：48k 正弦 → AVAudioConverter → 16k 单声道 → 切 60ms 帧 → Opus 编码。
    /// 走的就是 consumeMic 同一段代码，只是把麦克风换成正弦，用来证明上行链路真的通。
    func selfTestUplink() -> String {
        let hw = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                        channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: hw, to: target) else { return "FAIL:converter" }
        micConverter = conv
        micOutFormat = target
        pending.removeAll()
        var frames: [Data] = []
        let codecRef = codec ?? OpusCodec()
        for blk in 0..<10 {                       // 10 × 4800 = 1 秒 48k
            guard let buf = AVAudioPCMBuffer(pcmFormat: hw, frameCapacity: 4800) else { return "FAIL:buffer" }
            buf.frameLength = 4800
            let p = buf.floatChannelData![0]
            for n in 0..<4800 {
                let t = Double(blk * 4800 + n) / 48000.0
                p[n] = Float(sin(2 * Double.pi * 440 * t)) * 0.5
            }
            consumeMic(buf) { data in frames.append(data) }
        }
        guard !frames.isEmpty else { return "FAIL:no-frame" }
        var opusSizes: [Int] = []
        if let c = codecRef {
            for f in frames.prefix(3) { if let o = c.encode(pcm: f) { opusSizes.append(o.count) } }
        }
        return "OK frames=\(frames.count) pcm=\(frames[0].count)B opus=\(opusSizes)"
    }

    /// 把硬件缓冲转成 16k 单声道，攒够 960 样本就是一帧（60ms）。
    private func consumeMic(_ buffer: AVAudioPCMBuffer, onFrame: @escaping (Data) -> Void) {
        guard let fmt = micOutFormat else { return }
        // 大多数情况系统已经把缓冲转成 16k 单声道 Int16，直接用。
        if buffer.format.sampleRate == fmt.sampleRate,
           abs(buffer.format.sampleRate - fmt.sampleRate) < 1, buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatInt16,
           let ch = buffer.int16ChannelData?[0] {
            pending.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
            drainPending(onFrame)
            return
        }
        // 缓冲格式和建 converter 时的源格式不一致会被转换器判死，这里按实际格式对齐。
        let srcDesc = buffer.format.description
        if micConverter == nil || converterSrcDesc != srcDesc {
            micConverter = AVAudioConverter(from: buffer.format, to: fmt)
            converterSrcDesc = srcDesc
        }
        guard let conv = micConverter else { return }
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * fmt.sampleRate / buffer.format.sampleRate) + 256
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData?[0] else {
            if let err { NSLog("XZ-MIC CONV-FAIL %@", err.localizedDescription) }
            return
        }
        pending.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
        drainPending(onFrame)
    }

    private func drainPending(_ onFrame: (Data) -> Void) {
        let n = AudioConst.frame
        while pending.count >= n {
            let one = Array(pending[0..<n])
            pending.removeFirst(n)
            let data = one.withUnsafeBytes { Data($0) }
            framesSent += 1
            peakWindow = max(peakWindow, Self.peak(pcm: data))
            logCountdown += 1
            if logCountdown >= 15 {           // 约 1 秒一次
                lastPeak = peakWindow
                peakWindow = 0
                logCountdown = 0
                NSLog("XZ-MIC frames=%d peak=%.3f", framesSent, lastPeak)
            }
            detectBarge(pcm: data)
            onFrame(data)
        }
    }

    /// 下行是否正在出声（说话或还有块在播）——播放期间不上行，避免自己的声音被服务器当成用户说话。
    /// 系统回声消除是否真的开着：开着才能全双工（边播边听、随时插话）
    var voiceProcessingOn: Bool { engine.inputNode.isVoiceProcessingEnabled }

    /// 上层视角的"正在说话"（tts 开始了就是说话，说完了才结束）
    var isSpeakingNow: Bool { speakingHint }

    /// 播放缓冲是否已经空干净（官方固件就是等这个 idle 才开麦，避免把余音当人声）
    var isPlaybackIdle: Bool { !isPlaying }

    var isPlaying: Bool { (usePlayerNode && playerNode.isPlaying && pnPending > 0) || pcmOut.isActive }

    /// 关掉打断时清零计数，避免残留计数一开就误触
    func bargeLevelReset() { bargeFrameCount = 0 }

    /// 立刻掐掉正在播和排队的声音（打断 / 收尾用）。
    /// 1.2 秒内播放位置一点没走，就认定这条通道不出声，切回逐块播（兜底，不是猜）
    private func armPlayProbeIfNeeded() {
        guard !playProbeArmed else { return }
        playProbeArmed = true
        let before = playerNode.lastRenderTime.flatMap { playerNode.playerTime(forNodeTime: $0)?.sampleTime } ?? -1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.usePlayerNode, !self.pnFallback else { return }
            let now = self.playerNode.lastRenderTime.flatMap { self.playerNode.playerTime(forNodeTime: $0)?.sampleTime } ?? -1
            if before < 0 || now < 0 || Double(now - before) < self.outRate * 0.2 {
                NSLog("XZ-PN 没推进(%.0f→%.0f)，切回逐块播放", Double(before), Double(now))
                self.pnFallback = true
            } else {
                NSLog("XZ-PN 正常推进 %@", "ok")
            }
        }
    }

    func stopPlayback() {
        pnPending = 0
        if playerNode.isPlaying { playerNode.stop() }
        pcmOut.stop()
    }

    func stopMic() {
        probeGen += 1
        if playerAttached { playerNode.stop() }
        pcmOut.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        micConverter = nil
        micOutFormat = nil
        pending.removeAll()
        bargeFrameCount = 0
        running = false
    }

    // MARK: - 下行播放
    /// 播放链路独立起一套引擎（与采集的 voice-processing 引擎分开）。
    private func ensureOutEngine() {
        if !outReady {
            outEngine.attach(outNode)
            outEngine.connect(outNode, to: outEngine.mainMixerNode,
                              format: AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 1))
            outReady = true
        }
        if !outEngine.isRunning {
            do { try outEngine.start() } catch { NSLog("XZ-OUT STARTFAIL %@", error.localizedDescription) }
        }
    }

    func play(opus: Data, sampleRate: Int) {
        guard let codec = codec else { lastDrop = "没有解码器"; return }
        guard let pcm = codec.decode(opus: opus, sampleRate: sampleRate) else {
            lastDrop = "解码失败 \(opus.count)B@\(sampleRate)"; return
        }
        // 主通道：直接排进 playerNode，块与块首尾相接，不会有拼接的咔哒声。
        if usePlayerNode, !pnFallback, engine.isRunning,
           let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(max(8000, sampleRate)), channels: 1) {
            ensurePlayerAttached(format: fmt)
        }
        if usePlayerNode, !pnFallback, engine.isRunning,
           let buf = Self.makeFloatBuffer(pcm: pcm, sampleRate: sampleRate) {
            if !playerNode.isPlaying { playerNode.play() }
            if pcmOut.isActive { pcmOut.stop() }
            pnPending += 1
            playerNode.scheduleBuffer(buf) { [weak self] in
                DispatchQueue.main.async { self?.pnPending = max(0, (self?.pnPending ?? 1) - 1) }
            }
            armPlayProbeIfNeeded()
            playFrames &+= 1
            playCount &+= 1
            if playCount == 1 || playCount % 50 == 0 { NSLog("XZ-PN ENQ n=%d", playCount) }
            return
        }
        // 兜底：逐块播（引擎起不来时才走这里）
        if !pcmOut.start(sampleRate: sampleRate) {
            lastDrop = pcmOut.lastError.isEmpty ? "声音出不来" : pcmOut.lastError
            return
        }
        pcmOut.enqueue(pcm)
        playFrames = pcmOut.enqueued
        playCount = pcmOut.enqueued
        if playCount == 1 || playCount % 20 == 0 {
            NSLog("XZ-AQ ENQ n=%d bytes=%d", playCount, pcm.count)
        }
    }

    private var playCount = 0
    private let pcmOut = PcmPlayer()

    private static func convert(_ buf: AVAudioPCMBuffer, with conv: AVAudioConverter,
                                to fmt: AVAudioFormat) -> AVAudioPCMBuffer? {
        let cap = AVAudioFrameCount(Double(buf.frameLength) * fmt.sampleRate / buf.format.sampleRate) + 512
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, out.frameLength > 0 else { return nil }
        return out
    }

    // MARK: - 打断 VAD
    private func detectBarge(pcm: Data) {
        guard bargeEnabled else { bargeFrameCount = 0; return }
        // 没有系统回声消除时，只要喇叭在响，麦克风里就必然混着它自己的声音，
        // 任何阈值都分不清"你说话"和"它自己的回声"。所以播放期间一律不自动打断——
        // 这就是"它自己打断自己"的根源。要打断就点一下麦克风。
        // 没有系统回声消除（官方也是 AEC 关闭时只给 AutoStop，不给实时打断），
        // 播放期间任何自动判定都会变成"被自己的声音打断"。这里直接不判。
        if speakingHint || isPlaying {
            bargeFrameCount = 0
            return
        }
        let rms = Self.rms(pcm)
        // 喇叭在响的时候，麦克风会把自己的声音收回来（回声），
        // 这时门槛抬高、要求连续更久，避免小智被自己的声音打断。
        // 回声已经被系统消掉，播放时只需略高一点，不能抬到几乎打不断
        let playing = isPlaying
        let threshold = playing ? max(rmsThreshold * 1.6, 0.12) : rmsThreshold
        let needFrames = playing ? max(2, bargeHoldFrames) : bargeHoldFrames
        if rms >= threshold {
            bargeFrameCount += 1
            if bargeFrameCount >= needFrames {
                onBargeIn?()
                bargeFrameCount = 0
            }
        } else {
            bargeFrameCount = 0
        }
    }

    private static func peak(pcm: Data) -> Double {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { return 0 }
        return pcm.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            var m: Int16 = 0
            for i in 0..<count {
                let v = ptr[i] == Int16.min ? Int16.max : abs(ptr[i])
                if v > m { m = v }
            }
            return Double(m) / 32768.0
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

    /// 解码得到的 Int16 -> 同采样率单声道 Float32，直接入播放节点（不做任何重采样）。
    private static func makeFloatBuffer(pcm: Data, sampleRate: Int) -> AVAudioPCMBuffer? {
        let n = pcm.count / MemoryLayout<Int16>.size
        guard n > 0,
              let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(max(8000, sampleRate)),
                                      channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)),
              let dst = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        pcm.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<n { dst[i] = Float(src[i]) / 32768.0 }
        }
        return buf
    }

    /// 旧实现（保留未用）：逐帧重采样到 48k，会有帧边界跳变。
    private static func makePlayBuffer(pcm: Data, sampleRate: Int, outRate: Double) -> AVAudioPCMBuffer? {
        let n = pcm.count / MemoryLayout<Int16>.size
        guard n > 0,
              let inFmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                        sampleRate: Double(max(8000, sampleRate)),
                                        channels: 1, interleaved: false),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(n)),
              let dst = inBuf.int16ChannelData?[0] else { return nil }
        inBuf.frameLength = AVAudioFrameCount(n)
        pcm.withUnsafeBytes { raw in
            if let src = raw.baseAddress { memcpy(dst, src, n * MemoryLayout<Int16>.size) }
        }
        guard let outFmt = AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 1),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else { return nil }
        let cap = AVAudioFrameCount(Double(n) * outRate / inFmt.sampleRate) + 256
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        guard err == nil, outBuf.frameLength > 0 else { return nil }
        return outBuf
    }
}
