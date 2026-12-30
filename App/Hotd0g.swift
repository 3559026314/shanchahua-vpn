#if !NOINJECT
import Foundation

/// hotd0g 路线（3106 / blobswap 同源）：siriactionsd 书签解析 + PhotosFileProvider 穿越。
/// 覆盖 iOS 15.0 – 27.3 RC，不依赖 App Group；只要求签名里有 com.apple.developer.siri。
enum HD {

    static func grant(_ path: String) -> Bool {
        path.withCString { bs_grant($0) }
    }

    static func saveCarrier(_ path: String) -> Bool {
        path.withCString { bs_save_carrier($0) }
    }

    static var hasCarrier: Bool { bs_has_carrier() }

    static var carrierReport: String {
        guard let p = bs_carrier_report() else { return "" }
        return String(cString: p)
    }

    static var log: String {
        guard let p = bs_get_log() else { return "" }
        return String(cString: p)
    }

    static func clear() { bs_clear_log() }

    /// XPC 已经被系统打断过一次（没 siri 权限），本进程不再重试
    static var xpcDead: Bool { bs_xpc_dead() }

    /// 日志尾部几行，给界面显示
    static func logTail(_ lines: Int = 6) -> String {
        let all = log.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return all.suffix(lines).joined(separator: " / ")
    }
}
#endif
