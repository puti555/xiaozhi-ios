import Foundation
import AVFoundation

/// 下行声音用 AVAudioPlayer 按小块播：这是 iOS 上最不容易出事的出声方式，
/// 不依赖 AVAudioEngine 的播放节点，也不要求和采集共用一张音频图。
/// 每 250ms 攒一块 Int16 单声道 PCM，包成内存 WAV 直接播，最多排 3 块。
final class PcmPlayer {
    private var pending = Data()
    private var sampleRate = 24000
    private var players: [AVAudioPlayer] = []
    private let lock = NSLock()

    private(set) var enqueued = 0
    /// 最后一次送进数据的时间：用来判断"尾巴残留"是否还算正在出声
    private var lastDataAt = Date.distantPast
    private(set) var lastError: String = ""
    private(set) var running = false

    /// 正在出声（块在播，或刚送来还没攒成块的数据）。
    ///
    /// 这里以前是 `pending.count > 0` 就算在出声——可一轮说完时最后不足 250ms 的尾巴
    /// 永远攒不成块、也永远不会被清掉，于是"正在出声"永久为真：
    /// 上行被这一条堵死，用户再说什么都送不上去，表现就是"回一句之后彻底不理人"。
    /// 现在尾巴超过 0.5 秒没有新数据就不再算在出声。
    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        if players.contains(where: { $0.isPlaying }) { return true }
        guard pending.count > 0 else { return false }
        return Date().timeIntervalSince(lastDataAt) < 0.5
    }

    @discardableResult
    func start(sampleRate: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if running, self.sampleRate == sampleRate { return true }
        players.forEach { $0.stop() }
        players.removeAll()
        pending.removeAll()
        enqueued = 0
        self.sampleRate = sampleRate
        running = true
        NSLog("XZ-PLAY start %dHz", sampleRate)
        return true
    }

    func stop() {
        lock.lock()
        players.forEach { $0.stop() }
        players.removeAll()
        pending.removeAll()
        running = false
        lock.unlock()
    }

    /// 送一块 Int16 单声道 PCM（下行一般 60ms 一帧）
    func enqueue(_ data: Data) {
        guard running, !data.isEmpty else { return }
        var chunk: Data?
        lock.lock()
        lastDataAt = Date()
        pending.append(data)
        let chunkBytes = max(2, Int(Double(sampleRate) * 0.48) * 2)   // 480ms 一块，接缝更少
        if pending.count >= chunkBytes {
            chunk = Data(pending.prefix(chunkBytes))
            pending.removeFirst(chunkBytes)
        }
        lock.unlock()
        if let c = chunk { play(c) }
    }

    private func play(_ chunk: Data) {
        lock.lock()
        players.removeAll { !$0.isPlaying }
        if players.count >= 6 {
            lock.unlock()
            lastError = "播放排队已满"
            return
        }
        lock.unlock()

        guard let wav = Self.wav(from: chunk, sampleRate: sampleRate),
              let player = try? AVAudioPlayer(data: wav) else {
            lastError = "播放器建不出来"
            NSLog("XZ-PLAY BUILDFAIL bytes=%d", chunk.count)
            return
        }
        player.prepareToPlay()
        player.volume = 1.0
        let ok = player.play()
        if !ok { lastError = "播放启动失败"; NSLog("XZ-PLAY PLAYFAIL") }
        lock.lock()
        players.append(player)
        enqueued += 1
        lock.unlock()
    }

    /// 44 字节 WAV 头 + PCM(S16LE mono)
    /// 每块首尾各做 6ms 淡入淡出：块与块拼接处不再有"咔"的一声（杂音就来自这里）。
    private static func wav(from pcm: Data, sampleRate: Int) -> Data? {
        guard pcm.count > 0 else { return nil }
        var pcm = pcm
        let n = pcm.count / 2
        let fade = min(n / 2, max(8, sampleRate * 6 / 1000))
        if fade > 1 {
            pcm.withUnsafeMutableBytes { raw in
                guard let p = raw.bindMemory(to: Int16.self).baseAddress else { return }
                for i in 0..<fade {
                    let g = Float(i) / Float(fade)
                    p[i] = Int16(Float(p[i]) * g)
                    let j = n - 1 - i
                    p[j] = Int16(Float(p[j]) * g)
                }
            }
        }
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8))
        u32(UInt32(36 + pcm.count))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        u32(16)
        u16(1)                       // PCM
        u16(1)                       // mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))  // byte rate
        u16(2)                       // block align
        u16(16)                      // bits
        d.append(contentsOf: Array("data".utf8))
        u32(UInt32(pcm.count))
        d.append(pcm)
        return d
    }
}
