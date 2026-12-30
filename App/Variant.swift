import Foundation

/// 同一个工程出两种包：
///   · 混合版（VPN + 资源注入）—— 正常包，带网络扩展
///   · 纯注入版 —— 构建时在包内存放一个空文件 `nopvn`，界面自动隐藏 VPN 相关卡片，
///     方便用免费 Apple ID 签名（免费账号不给 Network Extension 权限）
enum Variant {
    static let injectOnly: Bool = {
        FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/nopvn")
    }()
}
