import Foundation
import AudioToolbox

/// 下行声音直接用 AudioQueue 推给系统扬声器。
/// 不经过 AVAudioEngine / AVAudioPlayerNode，也不受采集那套 voice-processing 影响，
/// 只要 AVAudioSession 是 PlayAndRecord + 扬声器，它就一定出声——参考包里能响，靠的也是这条路。
final class PcmPlayer {
    private var queue: AudioQueueRef?
    private var sampleRate: Int = 0
    private var bytesPerBuffer: Int = 0
    private let lock = NSLock()
    private var freeBuffers: [AudioQueueBufferRef] = []

    private(set) var enqueued = 0
    private(set) var lastError: String = ""
    private(set) var running = false

    @discardableResult
    func start(sampleRate: Int) -> Bool {
        if running, self.sampleRate == sampleRate { return true }
        stop()
        self.sampleRate = sampleRate
        let framesPerBuffer = max(240, sampleRate / 20)   // 一块 50ms
        bytesPerBuffer = framesPerBuffer * 2

        var fmt = AudioStreamBasicDescription()
        fmt.mSampleRate = Double(sampleRate)
        fmt.mFormatID = kAudioFormatLinearPCM
        fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        fmt.mFramesPerPacket = 1
        fmt.mChannelsPerFrame = 1
        fmt.mBitsPerChannel = 16
        fmt.mBytesPerFrame = 2
        fmt.mBytesPerPacket = 2

        var q: AudioQueueRef?
        let st = AudioQueueNewOutput(&fmt, { userData, _, buf in
            guard let userData = userData else { return }
            Unmanaged<PcmPlayer>.fromOpaque(UnsafeRawPointer(userData)).takeUnretainedValue().recycle(buf)
        }, Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &q)
        guard st == noErr, let qq = q else {
            lastError = "AudioQueue 建不出来 \(st)"
            NSLog("XZ-AQ NEWFAIL %d", st)
            return false
        }
        queue = qq

        var list: [AudioQueueBufferRef] = []
        for _ in 0..<4 {
            var b: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(qq, UInt32(bytesPerBuffer), &b) == noErr, let bb = b {
                list.append(bb)
            }
        }
        freeBuffers = list
        AudioQueueSetParameter(qq, kAudioQueueParam_Volume, 1.0)

        let s2 = AudioQueueStart(qq, nil)
        if s2 != noErr {
            lastError = "AudioQueue 起不来 \(s2)"
            NSLog("XZ-AQ STARTFAIL %d", s2)
            queue = nil
            AudioQueueDispose(qq, true)
            return false
        }
        running = true
        NSLog("XZ-AQ START ok %dHz buf=%dB", sampleRate, bytesPerBuffer)
        return true
    }

    func stop() {
        lock.lock()
        let q = queue
        queue = nil
        freeBuffers = []
        running = false
        lock.unlock()
        if let q = q {
            AudioQueueStop(q, true)
            AudioQueueDispose(q, true)
        }
    }

    private func recycle(_ buf: AudioQueueBufferRef) {
        lock.lock()
        freeBuffers.append(buf)
        lock.unlock()
    }

    /// 送一块 Int16 单声道 PCM
    func enqueue(_ data: Data) {
        guard running, let q = queue else { return }
        var target: AudioQueueBufferRef?
        lock.lock()
        if !freeBuffers.isEmpty { target = freeBuffers.removeFirst() }
        lock.unlock()
        guard let buf = target else { return }          // 4 块都在播，宁可丢也不卡
        guard data.count <= Int(buf.pointee.mAudioDataBytesCapacity) else { return }
        buf.pointee.mAudioDataByteSize = UInt32(data.count)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(buf.pointee.mAudioData, base, data.count)
            }
        }
        if AudioQueueEnqueueBuffer(q, buf, 0, nil) != noErr {
            lock.lock(); freeBuffers.append(buf); lock.unlock()
            return
        }
        enqueued += 1
    }
}
