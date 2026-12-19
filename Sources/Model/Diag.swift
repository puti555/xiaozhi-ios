import Foundation

/// 轻量诊断日志：同时写 NSLog（CI/Xcode 可见）、内存环形缓冲（设置里可看）、Documents/xiaozhi.log（文件 App 可导出）
enum Diag {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static let df: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    static var logURL: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("xiaozhi.log")
    }

    static func write(_ msg: String) {
        let line = df.string(from: Date()) + "  " + msg
        XZLog("%@", line)
        lock.lock()
        lines.append(line)
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
        let snapshot = lines
        lock.unlock()
        // 落盘（最多 400 行，覆盖写，代价可忽略）
        try? snapshot.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
    }

    static func dump() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

func XZLog(_ msg: String) { Diag.write(msg) }
