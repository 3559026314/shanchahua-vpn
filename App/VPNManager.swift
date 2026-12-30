import Foundation
import NetworkExtension
import UIKit
import Darwin

/// 全局 TUN 模式：用 NETunnelProviderManager 拉起 PacketTunnel 扩展，
/// 账号密码通过 providerConfiguration 传给扩展。
final class VPNManager: ObservableObject {
    static let shared = VPNManager()

    static let providerBundleId = "com.hetaoA.vpn.tunnel"
    static let defaultHost = "47.96.182.95"
    static let defaultPort = 1080

    /// 分流名单：只有这些域名的流量走服务器，其余全部直连
    static let defaultDomains = [
        "www.ifeng.com",
        "nj.cschannel.anticheatexpert.com",
        "down.anticheatexpert.com"
    ]

    @Published var status: NEVPNStatus = .disconnected
    @Published var lastError: String?
    @Published var busy = false
    /// 账号密码自检结果（nil = 还没测过）
    @Published var probeOK: Bool? = nil
    @Published var probeMsg: String? = nil
    /// 账号验证进行中（按钮显示「验证中…」）
    @Published var probingNow = false
    @Published var diagText: String? = nil
    /// 是否拦截 IPv6（流量下防绕过）；UI 已隐藏，逻辑保留
    @Published var blockV6: Bool = (UserDefaults.standard.object(forKey: "block_v6") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(blockV6, forKey: "block_v6") }
    }
    private var probing = false
    private var watchdog: DispatchWorkItem?

    private var manager: NETunnelProviderManager?

    private init() {
        NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            let st = self.manager?.connection.status ?? .disconnected
            self.status = st
            if st == .connected {
                self.watchdog?.cancel()
                self.watchdog = nil
                self.lastError = nil
            }
            if st == .disconnected {
                let dbg = VPNManager.readTunnelDebug()
                if !dbg.isEmpty { self.diagText = "隧道日志：\n" + dbg }
            }
        }
        load()
    }

    var isBusyState: Bool {
        return status == .connected || status == .connecting || status == .reasserting || status == .disconnecting
    }

    var host: String { return VPNManager.defaultHost }
    var port: Int { return VPNManager.defaultPort }

    /// App 侧先把名单域名解析成「IP|域名」清单，再交给扩展。
    /// 扩展进程里的 getaddrinfo 在隧道接管之后很可能解析不出来，那样路由表就是空的，
    /// 规则域名全部落到直连分支，表现就是“明明配了名单却一点不走服务器”。
    static func resolveSpec(_ domains: [String], budget: Double = 2.0) -> String {
        let lock = NSLock()
        var pairs: [String] = []
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for d in domains {
                var hints = addrinfo()
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_STREAM
                var res: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(d, nil, &hints, &res) == 0, let first = res else { continue }
                defer { freeaddrinfo(first) }
                var cur: UnsafeMutablePointer<addrinfo>? = first
                var got = 0
                while let p = cur, got < 4 {
                    got += 1
                    cur = p.pointee.ai_next
                    guard p.pointee.ai_family == AF_INET, let sa = p.pointee.ai_addr else { continue }
                    var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let s = String(cString: buf)
                        lock.lock()
                        if !pairs.contains(s + "|" + d) { pairs.append(s + "|" + d) }
                        lock.unlock()
                    }
                }
            }
            group.leave()
        }
        _ = group.wait(timeout: .now() + budget)
        lock.lock()
        let out = pairs.joined(separator: ",")
        lock.unlock()
        return out
    }

    // MARK: - 读取/创建配置

    func load(then done: (() -> Void)? = nil) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let err = error { self.lastError = err.localizedDescription }
                var found: NETunnelProviderManager?
                if let list = managers {
                    for m in list {
                        if let p = m.protocolConfiguration as? NETunnelProviderProtocol,
                           p.providerBundleIdentifier == VPNManager.providerBundleId {
                            found = m
                            break
                        }
                    }
                    if found == nil, let first = list.first { found = first }
                }
                if found == nil { found = NETunnelProviderManager() }
                self.manager = found
                self.status = found?.connection.status ?? .disconnected
                done?()
            }
        }
    }

    private func buildProtocol() -> NETunnelProviderProtocol {
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = VPNManager.providerBundleId
        proto.serverAddress = VPNManager.defaultHost
        let user = UserDefaults.standard.string(forKey: "socks_user") ?? ""
        let pass = UserDefaults.standard.string(forKey: "socks_pass") ?? ""
        var cfg: [String: Any] = [
            "host": VPNManager.defaultHost,
            "port": VPNManager.defaultPort,
            "user": user,
            "pass": pass,
            "domains": VPNManager.defaultDomains.joined(separator: ","),
            "blockv6": blockV6 ? "1" : "0"
        ]
        if !user.isEmpty { cfg["username"] = user }
        // 名单域名在 App 里先解析好再交给扩展（扩展自己的 DNS 在隧道起来后可能解析不出来）
        let spec = VPNManager.resolveSpec(VPNManager.defaultDomains)
        if !spec.isEmpty { cfg["ips"] = spec }
        proto.providerConfiguration = cfg
        proto.username = user
        return proto
    }

    // MARK: - 连接

    func start() {
        guard !busy else { return }
        if status == .connecting || status == .reasserting { return }

        // ① 本地先卡一道：没填账号密码直接说清楚，别让隧道白起一次
        let user = UserDefaults.standard.string(forKey: "socks_user") ?? ""
        let pass = UserDefaults.standard.string(forKey: "socks_pass") ?? ""
        if user.isEmpty || pass.isEmpty {
            lastError = "先把账号和密码填上再连接"
            return
        }

        busy = true
        lastError = nil
        load { [weak self] in
            guard let self = self, let m = self.manager else { self?.busy = false; return }
            m.protocolConfiguration = self.buildProtocol()
            m.localizedDescription = "黑桃A♠"
            m.isEnabled = true
            m.saveToPreferences { error in
                DispatchQueue.main.async {
                    if let error = error {
                        self.lastError = error.localizedDescription
                        self.busy = false
                        return
                    }
                    m.loadFromPreferences { _ in
                        DispatchQueue.main.async {
                            do {
                                try m.connection.startVPNTunnel()
                                self.armWatchdog()
                            } catch {
                                // 上一次的会话还挂着时系统会报 “already exists / 已在运行”，先停再重连一次
                                self.lastError = error.localizedDescription
                                m.connection.stopVPNTunnel()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                    do {
                                        try m.connection.startVPNTunnel()
                                        self.armWatchdog()
                                    } catch {
                                        self.lastError = "连接没起来：\(error.localizedDescription)"
                                    }
                                }
                            }
                            self.busy = false
                        }
                    }
                }
            }
        }
    }

    /// 14 秒还停在“正在连接”，说明服务器没接上，主动收掉并给提示
    private func armWatchdog() {
        watchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.status == .connecting || self.status == .reasserting || self.status == .disconnected {
                self.lastError = "服务器没有响应，已自动断开，点一下重连试试"
                self.manager?.connection.stopVPNTunnel()
                self.probeOK = nil
            }
        }
        watchdog = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 14, execute: w)
        // 连接发起后 3.5 秒自动抓一次诊断：连着就问扩展，没连上就读扩展留下的启动日志
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            self?.fetchDiag(retry: false)
        }
    }

    /// 在 App 里直接跟服务器握手，验证「账号密码 + 线路是否真的通」
    /// 最多试两遍，避免手机网络抖动误报；结果用弹窗给，并区分当前是否已连接
    func testCredentials() {
        guard !probing else { return }
        let user = (UserDefaults.standard.string(forKey: "socks_user") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = UserDefaults.standard.string(forKey: "socks_pass") ?? ""
        if user.isEmpty || pass.isEmpty {
            probeOK = false
            probeMsg = "账号和密码都要填"
            showProbeResult(ok: false, detail: "账号或密码没填：先把账号、密码都填上")
            return
        }
        probing = true
        probingNow = true
        probeOK = nil
        probeMsg = "正在验证…"
        DispatchQueue.global(qos: .userInitiated).async {
            var last = SocksProbe.Result(ok: false, detail: "验证没跑起来")
            for attempt in 1...2 {
                last = SocksProbe.run(host: VPNManager.defaultHost,
                                      port: UInt16(VPNManager.defaultPort),
                                      user: user, pass: pass)
                if last.ok { break }
                if attempt == 1 { Thread.sleep(forTimeInterval: 0.8) }
            }
            DispatchQueue.main.async {
                self.probing = false
                self.probingNow = false
                self.probeOK = last.ok
                self.probeMsg = last.detail
                self.showProbeResult(ok: last.ok, detail: last.detail)
            }
        }
    }

    /// 验证结果弹窗：已连接 / 未连接给不同提示
    private func showProbeResult(ok: Bool, detail: String) {
        let connected = (status == .connected)
        var lines: [String] = [detail]
        if ok {
            lines.append(connected
                ? "当前已连接，线路已通，现在可以开游戏。"
                : "账号已验证通过；点「一键连接」，显示已连接后再开游戏。")
        } else {
            lines.append(connected
                ? "当前显示已连接，但这条线路验证没过：先断开，检查账号密码和网络后重新验证。"
                : "检查网络是否正常、账号密码有没有填错，然后重新点「验证账号」。")
        }
        let title = ok ? "✅ 验证成功" : "❌ 验证失败"
        DispatchQueue.main.async {
            guard let top = VPNManager.topViewController() else { return }
            let alert = UIAlertController(title: title,
                                          message: lines.joined(separator: "\n\n"),
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "知道了", style: .default))
            top.present(alert, animated: true)
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }


    /// 向隧道要一份诊断。先无条件把扩展写的日志文件读出来显示（不依赖隧道回应），
    /// 再尝试问一次扩展追加运行态信息。
    func fetchDiag(retry: Bool = true) {
        let fileLog = VPNManager.readTunnelDebug()
        if !fileLog.isEmpty {
            diagText = fileLog
            UIPasteboard.general.string = fileLog
        } else {
            diagText = diagText ?? "读取中…"
        }

        guard let session = manager?.connection as? NETunnelProviderSession, status == .connected else {
            if fileLog.isEmpty {
                diagText = status == .connected ? "日志文件是空的：扩展可能没跑起来" : "VPN 没连上，先连接再看"
                UIPasteboard.general.string = diagText
            }
            return
        }
        guard retry || diagText == nil else { return }
        var replied = false
        do {
            try session.sendProviderMessage(Data("diag".utf8)) { [weak self] data in
                replied = true
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if let d = data, let s = String(data: d, encoding: .utf8) {
                        let merged = (fileLog.isEmpty ? "" : fileLog + "\n") + s
                        self.diagText = merged
                        UIPasteboard.general.string = merged
                    } else if fileLog.isEmpty {
                        self.diagText = "扩展没回数据（扩展可能已经退出，或系统没把消息送进去）"
                        UIPasteboard.general.string = self.diagText
                    }
                }
            }
        } catch {
            if fileLog.isEmpty { diagText = "读取失败：\(error.localizedDescription)" }
            return
        }
        if retry {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self else { return }
                if !replied { self.fetchDiag(retry: false) }
            }
        }
    }

    /// 读扩展留下的启动日志：先读绝对路径文件，再看 App Group，最后扫扩展容器 tmp
    static func readTunnelDebug() -> String {
        let fm = FileManager.default
        var parts: [String] = []
        for p in ["/var/mobile/Library/Caches/scvpn_dbg.txt",
                  "/private/var/mobile/Library/Caches/scvpn_dbg.txt"] {
            if let s = try? String(contentsOfFile: p, encoding: .utf8), !s.isEmpty {
                parts.append(s)
                break
            }
        }
        for p in ["/var/mobile/Library/Caches/scvpn_hev.log",
                  "/private/var/mobile/Library/Caches/scvpn_hev.log"] {
            if let s = try? String(contentsOfFile: p, encoding: .utf8), !s.isEmpty {
                let tail = s.count > 1200 ? String(s.suffix(1200)) : s
                parts.append("— hev 引擎日志（末尾）—\n" + tail)
                break
            }
        }
        if parts.isEmpty {
            if let s = UserDefaults(suiteName: "group.com.hetaoA.vpn")?.string(forKey: "tunnel_dbg"), !s.isEmpty {
                parts.append(s)
            }
        }
        if parts.isEmpty {
            for base in ["/private/var/mobile/Containers/Data/PluginKitPlugin",
                         "/private/var/containers/Data/PluginKitPlugin"] {
                guard let dirs = try? fm.contentsOfDirectory(atPath: base) else { continue }
                for d in dirs {
                    let p = base + "/" + d + "/tmp/sc_dbg.txt"
                    if let s = try? String(contentsOfFile: p, encoding: .utf8), !s.isEmpty {
                        parts.append("[\(d.prefix(8))]\n" + s)
                    }
                }
            }
        }
        return parts.joined(separator: "\n")
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let win = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var vc = win?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}
