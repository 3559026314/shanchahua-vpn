import Foundation

/// 扩展侧写“启动流水”，落到一个不依赖容器的绝对路径文件里：
///   /var/mobile/Library/Caches/scvpn_dbg.txt
/// 主 App 用同一个绝对路径读（App 和扩展都带 files.absolute-path.read-write ["/"]）。
/// 这样不管 App Group / 容器 uuid 是否能拿到，日志一定读得到。
enum TunnelLog {

    static let suite = "group.com.hetaoA.vpn"
    static let key = "tunnel_dbg"
    static let fileName = "sc_dbg.txt"

    /// 绝对路径（App 与扩展共用）
    static let dir = "/var/mobile/Library/Caches"
    static let absPath = "/var/mobile/Library/Caches/scvpn_dbg.txt"
    /// hev 引擎自己的日志
    static let hevPath = "/var/mobile/Library/Caches/scvpn_hev.log"

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static func ensureDir() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir) {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: nil)
        }
    }

    /// 预先建好文件：hev 引擎打不开日志文件会直接退出，所以先把文件建出来
    static func prepareLogFiles() {
        ensureDir()
        let fm = FileManager.default
        if !fm.fileExists(atPath: hevPath) {
            fm.createFile(atPath: hevPath, contents: nil, attributes: nil)
        }
    }

    /// 选一个“真能写”的 hev 日志路径；都写不了就返回 stderr，绝不让引擎因日志失败退出
    static func bestHevLog() -> String {
        let fm = FileManager.default
        var cands: [String] = []
        ensureDir()
        cands.append(hevPath)
        cands.append(NSTemporaryDirectory() + "scvpn_hev.log")
        cands.append("/tmp/scvpn_hev.log")
        for p in cands {
            if !fm.fileExists(atPath: p) { fm.createFile(atPath: p, contents: nil, attributes: nil) }
            if fm.fileExists(atPath: p), let h = FileHandle(forWritingAtPath: p) {
                h.write(Data("".utf8))
                h.closeFile()
                return p
            }
        }
        return "stderr"
    }

    static func clear() {
        UserDefaults(suiteName: suite)?.removeObject(forKey: key)
        UserDefaults(suiteName: suite)?.synchronize()
        for p in [absPath, hevPath, NSTemporaryDirectory() + fileName] {
            try? FileManager.default.removeItem(atPath: p)
        }
        ensureDir()
    }

    static func add(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"
        ensureDir()

        // 通道 1：绝对路径文件（主通道，App 直接读）
        if let h = FileHandle(forWritingAtPath: absPath) {
            h.seekToEndOfFile()
            if let b = line.data(using: .utf8) { h.write(b) }
            h.closeFile()
        } else {
            try? line.write(toFile: absPath, atomically: true, encoding: .utf8)
        }

        // 通道 2：App Group 共享偏好（有就多一层保险）
        let d = UserDefaults(suiteName: suite)
        var cur = d?.string(forKey: key) ?? ""
        cur = line + cur
        if cur.count > 4000 { cur = String(cur.prefix(4000)) }
        d?.set(cur, forKey: key)
        d?.synchronize()

        // 通道 3：扩展容器 tmp
        let tmp = NSTemporaryDirectory() + fileName
        if let h = FileHandle(forWritingAtPath: tmp) {
            h.seekToEndOfFile()
            if let b = line.data(using: .utf8) { h.write(b) }
            h.closeFile()
        } else {
            try? line.write(toFile: tmp, atomically: true, encoding: .utf8)
        }

        NSLog("TDBG \(s)")
    }
}
