import Foundation

/// 扩展侧写一份“启动流水”到 App Group 共享 UserDefaults，
/// 主 App 在连接失败时直接把这份文字显示在「连接诊断」卡片里。
/// 失败时时间很短，来不及 sendProviderMessage 问诊断，所以只能靠落盘。
enum TunnelLog {

    static let suite = "group.com.hetaoA.vpn"
    static let key = "tunnel_dbg"

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func clear() {
        UserDefaults(suiteName: suite)?.removeObject(forKey: key)
        UserDefaults(suiteName: suite)?.synchronize()
    }

    static func add(_ s: String) {
        let d = UserDefaults(suiteName: suite)
        var cur = d?.string(forKey: key) ?? ""
        cur = "\(fmt.string(from: Date())) \(s)\n" + cur
        if cur.count > 4000 { cur = String(cur.prefix(4000)) }
        d?.set(cur, forKey: key)
        d?.synchronize()
        NSLog("TDBG \(s)")
    }
}
