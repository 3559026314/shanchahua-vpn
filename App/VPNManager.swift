import Foundation
import Combine
import NetworkExtension
import UIKit

/// 纯 VPN（同 6.0.3 的形态）：
///   · 名单里的域名解析出的 IP 才收进隧道，其它流量一点都不碰；
///   · 隧道内每条 TCP 原样交给服务器（SOCKS5），不改系统 DNS。
/// App 这一层只做三件事：把配置交给扩展、盯着连接状态、把状态同步给界面。
final class VPNManager: ObservableObject {
    static let shared = VPNManager()

    /// 扩展的 bundle id 直接由主 App 推出来，避免两边写死写岔（以前就岔过）
    /// 后缀用 .pt 而不是 .tunnel：老包（6.0.3 那套）扩展也占着 主id.tunnel，
    /// 两个包同时装着时系统会挑错扩展，导致「连上了但名单域名全打不开」。
    static var providerBundleId: String {
        return (Bundle.main.bundleIdentifier ?? "com.hetaoA.vpn") + ".pt"
    }

    /// 默认线路（可在设置里改）
    static let defaultHost = "47.96.182.95"
    static let defaultPort = 1080

    /// 规则：固定一套 —— ifeng + 反作弊心跳 + down 下载域（对应大厅配置里 PROXY 那几条）
    static let rules = ["www.ifeng.com",
                        "nj.cschannel.anticheatexpert.com",
                        "down.anticheatexpert.com"]

    @Published var status: NEVPNStatus = .invalid
    @Published var busy = false
    @Published var lastError: String?
    @Published var probeOK: Bool? = nil
    @Published var probeMsg: String? = nil
    @Published var probing = false

    private enum Keys {
        static let host = "socks_host"
        static let port = "socks_port"
        static let user = "socks_user"
        static let pass = "socks_pass"
        static let lastStatus = "last_status"
    }

    private let defaults = UserDefaults.standard
    private var manager: NETunnelProviderManager?
    private var watchdog: DispatchWorkItem?
    private var pollTimer: Timer?

    private init() {
        // 冷启动先把上次的状态摆出来，界面不会先闪一下“未连接”
        status = NEVPNStatus(rawValue: defaults.integer(forKey: Keys.lastStatus)) ?? .invalid
        NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.pullStatus()
        }
        load()
    }

    // MARK: - 线路/账号

    var host: String {
        let v = (defaults.string(forKey: Keys.host) ?? "").trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? VPNManager.defaultHost : v
    }
    var port: Int {
        let p = defaults.integer(forKey: Keys.port)
        return (p > 0 && p < 65536) ? p : VPNManager.defaultPort
    }
    var user: String { defaults.string(forKey: Keys.user) ?? "" }
    var pass: String { defaults.string(forKey: Keys.pass) ?? "" }

    func saveEndpoint(host: String, user: String, pass: String) {
        defaults.set(host.trimmingCharacters(in: .whitespaces), forKey: Keys.host)
        defaults.set(user.trimmingCharacters(in: .whitespaces), forKey: Keys.user)
        defaults.set(pass, forKey: Keys.pass)
    }

    /// 主页只改账号密码时用这个，不碰地址
    func saveCredentials(user: String, pass: String) {
        defaults.set(user.trimmingCharacters(in: .whitespaces), forKey: Keys.user)
        defaults.set(pass, forKey: Keys.pass)
    }

    var domains: [String] { VPNManager.rules }

    // MARK: - 状态

    var isOn: Bool { status == .connected || status == .reasserting }
    var isBusyState: Bool {
        status == .connecting || status == .disconnecting || status == .reasserting || busy
    }

    var statusTitle: String {
        switch status {
        case .connected: return "已连接 · 加速生效"
        case .connecting: return "正在连接…"
        case .reasserting: return "连接在恢复…"
        case .disconnecting: return "正在断开…"
        case .invalid: return "还没准备好"
        default: return "未连接"
        }
    }

    var statusHint: String {
        switch status {
        case .connected: return "名单流量已走服务器，其余流量照常直连"
        case .connecting: return "正在和服务器握手，稍等两秒"
        case .reasserting: return "网络切换后正在恢复隧道"
        case .disconnecting: return "正在收尾"
        default: return "点下面的按钮建立安全通道"
        }
    }

    private func pullStatus() {
        guard let m = manager else { return }
        let st = m.connection.status
        if st != status { status = st }
        defaults.set(st.rawValue, forKey: Keys.lastStatus)
        if st == .connected {
            watchdog?.cancel(); watchdog = nil; lastError = nil
        }
        if st == .disconnected { busy = false }
    }

    /// 前台时每 2 秒对一次状态（状态通知偶尔会漏），切后台就停，省电
    func beginPolling() {
        endPolling()
        pullStatus()
        let t = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.pullStatus()
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    func endPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 从后台回到前台：立刻对齐一次状态，不用等 2 秒轮询
    func syncNow() {
        load { [weak self] in self?.pullStatus() }
    }

    // MARK: - 读取/创建配置

    func load(then done: (() -> Void)? = nil) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                var found: NETunnelProviderManager?
                if let list = managers {
                    for m in list {
                        if let p = m.protocolConfiguration as? NETunnelProviderProtocol,
                           p.providerBundleIdentifier == VPNManager.providerBundleId {
                            found = m
                            break
                        }
                    }
                }
                // 找不到「自己这条」就新建，绝不复用别的包留下的 VPN 配置：
                // 旧配置指向老扩展，复用会让系统启动老扩展，域名全哑。
                if found == nil { found = NETunnelProviderManager() }
                self.manager = found
                self.pullStatus()
                done?()
            }
        }
    }

    private func buildProtocol() -> NETunnelProviderProtocol {
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = VPNManager.providerBundleId
        proto.serverAddress = host
        var cfg: [String: Any] = [
            "host": host,
            "port": port,
            "user": user,
            "pass": pass,
            "domains": domains.joined(separator: ",")
        ]
        if !user.isEmpty { cfg["username"] = user }
        proto.providerConfiguration = cfg
        proto.username = user
        return proto
    }

    // MARK: - 连接

    func toggle() {
        if isOn || status == .connecting || status == .reasserting {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !busy else { return }
        if user.isEmpty || pass.isEmpty {
            lastError = "先在设置里填账号和密码"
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
                            self.startConnection(m)
                        }
                    }
                }
            }
        }
    }

    private func startConnection(_ m: NETunnelProviderManager) {
        do {
            try m.connection.startVPNTunnel()
            armWatchdog()
            busy = false
        } catch {
            // 上一次会话还挂着时系统会报已经存在：先停再起一次
            m.connection.stopVPNTunnel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                do {
                    try m.connection.startVPNTunnel()
                    self?.armWatchdog()
                } catch {
                    self?.lastError = "连接没起来：\(error.localizedDescription)"
                }
                self?.busy = false
            }
        }
    }

    /// 16 秒还停在“正在连接”，说明服务器没接上，主动收掉并给提示
    private func armWatchdog() {
        watchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.status == .connecting || self.status == .reasserting || self.status == .invalid {
                self.lastError = "服务器没有响应，已自动断开，点一下重连试试"
                self.manager?.connection.stopVPNTunnel()
            }
        }
        watchdog = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 16, execute: w)
    }

    func stop() {
        busy = true
        manager?.connection.stopVPNTunnel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.busy = false
            self?.pullStatus()
        }
    }

    // MARK: - 验证账号（App 内直接和服务器握手）

    func testCredentials() {
        guard !probing else { return }
        if user.isEmpty || pass.isEmpty {
            probeOK = false
            probeMsg = "账号和密码都要填"
            return
        }
        probing = true
        probeOK = nil
        probeMsg = "正在验证…"
        let h = host, p = UInt16(port), u = user, pw = pass
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var last = SocksProbe.Result(ok: false, detail: "验证没跑起来")
            for attempt in 1...2 {
                last = SocksProbe.run(host: h, port: p, user: u, pass: pw)
                if last.ok { break }
                if attempt == 1 { Thread.sleep(forTimeInterval: 0.8) }
            }
            DispatchQueue.main.async {
                self?.probing = false
                self?.probeOK = last.ok
                self?.probeMsg = last.detail
            }
        }
    }

    // MARK: - 证书

    /// 起本地 HTTP 把包里的证书交给 Safari 安装
    func openCertInstall() {
        guard CertWebServer.shared.loadCert() != nil else {
            lastError = "包里没找到证书文件"
            return
        }
        do {
            let p = try CertWebServer.shared.start()
            guard p != 0, let url = URL(string: "http://127.0.0.1:\(p)/sxm666.cer") else {
                lastError = "证书服务没起来"
                return
            }
            UIApplication.shared.open(url)
        } catch {
            lastError = "证书服务没起来：\(error.localizedDescription)"
        }
    }
}
