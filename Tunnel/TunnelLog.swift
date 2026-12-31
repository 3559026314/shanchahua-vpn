import Foundation

/// 扩展侧写一份“启动流水”到 App Group 共享 UserDefaults + 扩展容器 tmp 文件，
/// 主 App 在连接失败时直接把这份文字显示在「连接诊断」卡片里。
/// 失败时时间很短，来不及 sendProviderMessage 问诊断，所以只能靠落盘。
enum TunnelLog {

    static let suite = "group.com.hetaoA.vpn"
    static let key = "tunnel_dbg"
    static let fileName = "sc_dbg.txt"

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func clear() {
        UserDefaults(suiteName: suite)?.removeObject(forKey: key)
        UserDefaults(suiteName: suite)?.synchronize()
        let path = NSTemporaryDirectory() + fileName
        try? FileManager.default.removeItem(atPath: path)
    }

    static func add(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"

        // 通道 1：App Group 共享偏好
        let d = UserDefaults(suiteName: suite)
        var cur = d?.string(forKey: key) ?? ""
        cur = line + cur
        if cur.count > 4000 { cur = String(cur.prefix(4000)) }
        d?.set(cur, forKey: key)
        d?.synchronize()

        // 通道 2：写进扩展自己容器的 tmp，主 App 用绝对路径权限去扫
        let path = NSTemporaryDirectory() + fileName
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            if let b = line.data(using: .utf8) { h.write(b) }
            h.closeFile()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }

        NSLog("TDBG \(s)")
    }
}
