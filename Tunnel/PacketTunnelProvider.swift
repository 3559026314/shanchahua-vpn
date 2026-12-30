import Foundation
import NetworkExtension
import Darwin
import HevSocks5Tunnel

/// 分流隧道（纯 TCP 转发，不做任何 TLS/SSL 拦截）：
/// 1. 系统 DNS 本地解析名单域名 → 只把这些 IP 的路由收进隧道，其余流量完全不进隧道；
/// 2. 隧道内每条 TCP 连接原样交给 SOCKS5（域名方式，服务器自己连）；
/// 3. 客户端 → 服务器：严格保序去重，客户端 FIN 会真的把 socket 半关闭（让对端看到 EOF）；
/// 4. 服务器 → 客户端：按客户端 ACK + 通告窗口做流控，未确认数据超时会重传（不会一丢就卡死）；
/// 5. SYN-ACK 带 MSS，SYN 丢包会重发 SYN-ACK，SOCKS 连接开 TCP_NODELAY。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    /// 分流名单（来自大厅配置里的 DOMAIN,...,PROXY 部分）；支持 *.xxx.com 通配
    static let defaultDomains = [
                "www.ifeng.com",
        "nj.cschannel.anticheatexpert.com",
        "down.anticheatexpert.com"
    ]

    /// 通配规则要一起解析的子域（*.baidu.com 就是把 baidu 全家桶都收进来）
    static let wildcardMap: [String: [String]] = [
        "baidu.com": ["www", "m", "wap", "passport", "wappass", "pan", "yun", "tieba", "map",
                      "image", "img", "zhidao", "wenku", "baike", "hao123", "ecom", "cdn",
                      "static", "pos", "mob", "api", "news", "home", "ir", "dsp", "v", "live",
                      "t", "s", "x", "y", "z", "a", "b", "c", "d", "n", "r", "l", "k", "u",
                      "p", "q", "w", "e", "f", "g", "h", "i", "j", "o", "tongji", "sp", "nsclick"]
    ]

    /// 按端口分流：这些目的端口即使不在域名名单里也走代理（对应大厅配置的 DST-PORT,17500,PROXY）
    // 端口规则先整体关掉：它是这轮「游戏进不去」的唯一变量。
    // 游戏 17500 的流量恢复成和没开 VPN 一样的直连，只保留域名规则。
    static let proxyPorts: Set<UInt16> = []

    /// 隧道内使用的 DNS：全部从隧道排除（直连查询）。多备几个，避免某一家在海外不通时整机解析全废。
    static let dnsServers: [String] = ["223.5.5.5", "119.29.29.29", "8.8.8.8", "1.1.1.1"]

    /// 17500 用的目标段：iOS 的路由只能按 IP 段匹配，没法只写「端口 17500」，
    /// 所以把 Charles 里 17500 出现过的段合并成几个大块；目标 IP 再换，只要还在这几家
    /// 运营商的地址块里就能命中。块内非 17500 的端口照样本机直连，不影响别的流量。
    static let bulkRoutes: [String] = [
        "101.91.0.0/16", "101.226.0.0/16",
        "117.128.0.0/10",
        "117.224.0.0/11",
        "183.192.0.0/14",
        "223.167.0.0/16",
        "61.151.0.0/16"
    ]


    static func mask(for prefix: Int) -> String {
        var v: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
        var parts: [String] = []
        for _ in 0..<4 {
            parts.append(String(v >> 24))
            v = (v << 8) & 0xFFFF_FFFF
        }
        return parts.joined(separator: ".")
    }

    /// 把一条规则展开成要解析的主机名
    static func candidates(for rule: String) -> [String] {
        if rule.hasPrefix("*.") {
            let base = String(rule.dropFirst(2))
            var out = [base]
            let subs = wildcardMap[base] ?? ["www", "m", "wap", "api"]
            out += subs.map { "\($0).\(base)" }
            return out
        }
        return [rule]
    }

    private var socksHost = "47.96.182.95"
    private var socksPort: UInt16 = 1080
    private var socksUser = ""
    private var socksPass = ""
    private var domains: [String] = PacketTunnelProvider.defaultDomains

    private let relaysLock = NSLock()
    private var relays: [String: Relay] = [:]
    private var running = false

    // 已解析进隧道的 IP，以及 IP -> 域名 反查表（发给服务器的是域名，不是 IP）
    private let routeLock = NSLock()
    private var routed: [String] = []
    private var ipDomains: [String: String] = [:]
    private var refreshTimer: DispatchSourceTimer?

    // 诊断用：解析缓存 + 丢弃计数 + 最近代理过的域名
    fileprivate var cache: [String: [String]] = [:]
    private var lastResolvedHosts = 0
    private var udpDropped = 0
    private var udpForwarded = 0
    private let udpFlowLock = NSLock()
    private var udpFlows: [String: UDPFlowBox] = [:]
    private var directHits = 0
    private var v6Dropped = 0
    private var banned = 0
    private var recentHits: [String] = []
    /// 是否把 IPv6 关进隧道（流量下防 IPv6 绕过）；纯 IPv6 网络要关掉
    private var blockV6 = true
    /// 引擎运行结果摘要（诊断用）
    private var hevExitInfo = "未启动"
    /// 直连自测结果（诊断用）
    private var probeInfo = "直连自测: 未跑"

    private func runDirectProbe() {
        guard probeInfo == "直连自测: 未跑" else { return }
        probeInfo = "直连自测: 跑中"
        DispatchQueue.global().async { [weak self] in
            let ips = PacketTunnelProvider.resolveLocal("www.baidu.com")
            guard let ip = ips.first else {
                DispatchQueue.main.async { self?.probeInfo = "直连自测: 域名解析空" }
                return
            }
            let t0 = Date()
            let fd = Socks5Router.shared.probeDirect(host: ip, port: 443)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let txt = fd >= 0 ? "直连自测: \(ip):443 通 \(ms)ms"
                              : "直连自测: \(ip):443 不通 err=\(Socks5Router.shared.lastConnectErr) \(ms)ms"
            DispatchQueue.main.async { self?.probeInfo = txt }
        }
    }

    // MARK: - 生命周期

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        if let cfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration {
            if let h = cfg["host"] as? String, !h.isEmpty { socksHost = h }
            if let p = cfg["port"] as? Int, p > 0, p < 65536 { socksPort = UInt16(p) }
            if let u = cfg["user"] as? String { socksUser = u }
            if let pw = cfg["pass"] as? String { socksPass = pw }
            if let d = cfg["domains"] as? String, !d.isEmpty {
                let list = d.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !list.isEmpty { domains = list }
            }
            if let b = cfg["blockv6"] as? String { blockV6 = (b != "0") }
            // App 侧已经解析好的名单 IP 直接灌进来：「IP|域名,IP|域名」
            // 扩展自己的 DNS 在隧道起来后有可能解析失败，那就是路由表空 → 规则域名全走直连。
            if let spec = cfg["ips"] as? String, !spec.isEmpty { seedRoutes(from: spec) }
        }

        TunnelLog.clear()
        TunnelLog.prepareLogFiles()
        TunnelLog.add("startTunnel host=\(socksHost):\(socksPort) blockV6=\(blockV6)")
        refreshRoutes(force: true)

        setTunnelNetworkSettings(buildSettings()) { [weak self] err in
            guard let self = self else { completionHandler(err); return }
            TunnelLog.add("setTunnelNetworkSettings err=\(err.map { "\($0.localizedDescription) code=\((($0 as NSError).code))" } ?? "nil")")
            if let err = err {
                // 带 IPv6 拦截的设置被系统拒掉（少数运营商 IPv6-only 环境会这样），
                // 自动降级成“不管 IPv6”再试一次，别让整个 VPN 起不来
                if self.blockV6 {
                    self.blockV6 = false
                    self.setTunnelNetworkSettings(self.buildSettings()) { [weak self] err2 in
                        guard let self = self else { completionHandler(err2); return }
                        if let err2 = err2 { completionHandler(err2); return }
                        self.running = true
                        self.startHev()
                        self.startRefreshTimer()
                        completionHandler(nil)
                    }
                    return
                }
                completionHandler(err)
                return
            }
            self.running = true
            self.startHev()
            self.startRefreshTimer()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        TunnelLog.add("stopTunnel reason=\(reason.rawValue)")
        running = false
        refreshTimer?.cancel()
        refreshTimer = nil
        HevTunnel.quit()
        Socks5Router.shared.stop()
        relaysLock.lock()
        let all = Array(relays.values)
        relays.removeAll()
        relaysLock.unlock()
        for r in all { r.shutdown() }
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let cmd = String(data: messageData, encoding: .utf8) ?? "routes"
        routeLock.lock()
        let list = routed.joined(separator: ",")
        let count = routed.count
        let hosts = ipDomains.count
        let recent = recentHits
        routeLock.unlock()

        if cmd == "diag" {
            relaysLock.lock()
            let relayCount = relays.count
            relaysLock.unlock()
            let fdNow = HevTunnel.findFD()
            let dbg = UserDefaults(suiteName: TunnelLog.suite)?.string(forKey: TunnelLog.key) ?? ""
            let head = "探测: utunFd=\(fdNow) 本地端口=\(Socks5Router.shared.port) 路由线程=\(Socks5Router.shared.running) 引擎=\(hevExitInfo)\n"
                + "自检: \(Socks5Router.shared.selfTestLine)\n"
                + "\(Socks5Router.shared.egressInfo())\n\(Socks5Router.shared.statLine())\n"
            let mid = dbg.isEmpty ? "共享日志: 空\n" : "日志:\n\(dbg)\n"
            let text = head + mid + "收进隧道的 IP \(count) 个 · 域名反查 \(hosts) 条 · 本次活动连接 \(relayCount) 路 · 丢弃 UDP \(udpDropped)\n最近被代理：" + (recent.isEmpty ? "暂无" : recent.joined(separator: " | "))
            completionHandler?(text.data(using: .utf8))
            return
        }
        completionHandler?(list.data(using: .utf8))
    }

    // MARK: - 域名解析（本地 DNS，直连）

    private func startRefreshTimer() {
        // 刚起来那次 DNS 容易被打满，补两次重试，保证名单能进路由
        for delay in [3.0, 9.0, 20.0] {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshRoutes(force: false)
            }
        }

        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { [weak self] in
            self?.refreshRoutes(force: false)
        }
        t.resume()
        refreshTimer = t
    }

    /// 解析名单里所有域名；IP 有变化才热更新路由
    private func refreshRoutes(force: Bool) {
        var fresh: [String] = []
        var freshMap: [String: String] = [:]

        var hosts: [String] = []
        for rule in domains {
            for h in PacketTunnelProvider.candidates(for: rule) where !hosts.contains(h) { hosts.append(h) }
        }

        // 网络扩展里的 DNS 并发能力很有限：一次开几十个 getaddrinfo 会全被限流成失败，
        // 结果就是路由表为空 —— 连上了但什么都没走代理。这里限到 3 个 worker，失败用缓存兜底。
        let lock = NSLock()
        var next = 0
        let total = hosts.count
        let group = DispatchGroup()
        for _ in 0..<min(3, max(1, total)) {
            group.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                while true {
                    lock.lock()
                    let i = next
                    next += 1
                    lock.unlock()
                    if i >= total { break }
                    let host = hosts[i]
                    let ips = PacketTunnelProvider.resolveLocal(host)
                    lock.lock()
                    if !ips.isEmpty { self?.cache[host] = ips }
                    let use = ips.isEmpty ? (self?.cache[host] ?? []) : ips
                    for ip in use {
                        if freshMap[ip] == nil { freshMap[ip] = host }
                        if !fresh.contains(ip) { fresh.append(ip) }
                    }
                    lock.unlock()
                }
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 8)
        lastResolvedHosts = freshMap.count
        if fresh.isEmpty { return }

        // 域名解析偶尔抖动（一个域这次解析失败/换 IP）会造成路由表反复改，
        // 每次改都会瞬时打断已有连接 —— 所以新旧 IP 合并，只增不减，最多留 160 条。
        routeLock.lock()
        var merged = fresh
        var mergedMap = freshMap
        for ip in routed where mergedMap[ip] == nil && merged.count < 160 {
            merged.append(ip)
            if let d = ipDomains[ip] { mergedMap[ip] = d }
        }
        let changed = Set(merged) != Set(routed)
        if changed {
            routed = merged
            ipDomains = mergedMap
        }
        routeLock.unlock()

        // 名单域名的解析结果同步给路由器：这些 IP 照旧走服务器（域名在这层已经变成 IP）
        Socks5Router.shared.proxyIPs = Set(merged)
        // IP → 域名反查也同步过去：发 CONNECT 时用域名（和 App 侧验证同一发法）
        Socks5Router.shared.domainMap = mergedMap

        guard force || changed else { return }
        // 路由表只在 startTunnel 里下发一次：中途重新 setTunnelNetworkSettings 会把 utun 换掉，
        // hev 抓着的 fd 就废了（整机断网）。所以启动后再解析出的新 IP 只用于域名映射，
        // 不进系统路由 —— 宁可少代理几条，也不碰已连上的链路。
    }

    /// 这个目标 IP 属于名单里的哪个域名（发给服务器用域名，服务器自己解析）
    private func domainFor(_ ip: String) -> String? {
        routeLock.lock()
        let d = ipDomains[ip]
        routeLock.unlock()
        return d
    }

    /// 把 App 传来的「IP|域名」清单直接落成路由表（不依赖扩展自己解析 DNS）
    private func seedRoutes(from spec: String) {
        var seedMap: [String: String] = [:]
        var seedIPs: [String] = []
        for pair in spec.split(separator: ",") {
            let parts = pair.split(separator: "|", maxSplits: 1)
            let ip = parts[0].trimmingCharacters(in: .whitespaces)
            guard !ip.isEmpty, ip.contains(".") else { continue }
            let dom = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            if !seedIPs.contains(ip) { seedIPs.append(ip) }
            if !dom.isEmpty {
                seedMap[ip] = dom
                var arr = cache[dom] ?? []
                if !arr.contains(ip) { arr.append(ip) }
                cache[dom] = arr
            }
        }
        guard !seedIPs.isEmpty else { return }
        routeLock.lock()
        for ip in seedIPs where !routed.contains(ip) { routed.append(ip) }
        for (ip, d) in seedMap where ipDomains[ip] == nil { ipDomains[ip] = d }
        let all = routed
        let allMap = ipDomains
        routeLock.unlock()
        Socks5Router.shared.proxyIPs = Set(all)
        Socks5Router.shared.domainMap = allMap
        TunnelLog.add("配置文件带入名单 IP \(seedIPs.count) 条")
    }

    static func resolveLocal(_ name: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }

        var out: [String] = []
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let p = cur {
            if p.pointee.ai_family == AF_INET, let sa = p.pointee.ai_addr {
                var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let s = String(cString: buf)
                    if !out.contains(s) { out.append(s) }
                }
            }
            cur = p.pointee.ai_next
        }
        return out
    }

    // MARK: - 隧道设置

    private func buildSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: socksHost)

        let v4 = NEIPv4Settings(addresses: ["10.8.0.1"], subnetMasks: ["255.255.255.0"])
        routeLock.lock()
        let ips = routed
        routeLock.unlock()
        _ = ips

        // 回到历史唯一验证「名单域名真能走服务器」的那套路由形态：全量接管 IPv4。
        // 原因：只接管 /32 名单 IP 时，名单域名的连接在隧道里始终建不起来；
        // 而全量接管时同一套 hev + 本地垫片 + 上游逻辑是实测通的。
        // 分流判断还是在 Socks5Router 里做（按域名/IP 名单 → 走服务器，其余 → 直连），
        // 所以「别的流量」只是经过隧道后立刻按原路直连出去，不会被送去服务器。
        v4.includedRoutes = [NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "0.0.0.0")]

        // 上游服务器 + 公共 DNS 从隧道排除：它们必须直连，否则握手自己把自己套死。
        var excluded = [NEIPv4Route(destinationAddress: socksHost, subnetMask: "255.255.255.255")]
        for dns in PacketTunnelProvider.dnsServers {
            excluded.append(NEIPv4Route(destinationAddress: dns, subnetMask: "255.255.255.255"))
        }
        // 局域网与保留段不进隧道
        for cidr in ["10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
                     "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24",
                     "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
                     "224.0.0.0/4", "255.255.255.255/32"] {
            let seg = cidr.split(separator: "/")
            if seg.count == 2, let prefix = Int(seg[1]) {
                excluded.append(NEIPv4Route(destinationAddress: String(seg[0]),
                                            subnetMask: PacketTunnelProvider.mask(for: prefix)))
            }
        }
        v4.excludedRoutes = excluded
        settings.ipv4Settings = v4

        // IPv6 一律不接管：v6 走系统原生直连，不掐死有 v6 的网络。
        settings.ipv6Settings = nil
        _ = blockV6

        // DNS 固定成公共 IPv4 服务器，且已从隧道排除 → 解析走系统原生，不会整机断网。
        settings.dnsSettings = NEDNSSettings(servers: PacketTunnelProvider.dnsServers)
        settings.mtu = 1400
        TunnelLog.add("下发路由：全量接管 + 排除 \(excluded.count) 条（名单走服务器，其余直连）")
        return settings
    }

    // MARK: - 收包

    private func readLoop() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self = self, self.running else { return }
            for p in packets { self.handlePacket(p) }
            self.readLoop()
        }
    }

    // MARK: - hev(lwIP) 引擎

    /// 全量接管后由 hev 直接读写 NE 的 utun fd（不再用 packetFlow），
    /// 所有 TCP/UDP 都会被它交给本地 Socks5Router，端口判断在那里做。
    private func startHev() {
        let router = Socks5Router.shared
        router.upstreamHost = socksHost
        router.upstreamPort = socksPort
        router.upstreamUser = socksUser
        router.upstreamPass = socksPass
        router.proxyPorts = PacketTunnelProvider.proxyPorts
        var doms: [String] = []
        for rule in domains {
            var d = rule.trimmingCharacters(in: .whitespaces)
            if d.hasPrefix("*.") { d = String(d.dropFirst(2)) }
            if !d.isEmpty && !doms.contains(d) { doms.append(d) }
        }
        router.proxyDomains = doms
        routeLock.lock()
        let dmap = ipDomains
        routeLock.unlock()
        router.domainMap = dmap

        let lp = router.start()
        TunnelLog.add("router start port=\(lp)")
        if lp == 0 {
            hevExitInfo = "router 起不来(port=0)"
            return
        }
        NSLog("Socks5Router 监听 127.0.0.1:\(lp)")

        let hevLog = TunnelLog.bestHevLog()
        let cfg = """
        tunnel:
          mtu: 1400
          icmp: 'off'
        socks5:
          port: \(lp)
          address: 127.0.0.1
          udp: 'off'
        misc:
          task-stack-size: 24576
          tcp-buffer-size: 4096
          max-session-count: 768
          connect-timeout: 9000
          read-write-timeout: 60000
          log-file: stderr
          log-level: error
          limit-nofile: 65535
        """

        TunnelLog.add("hev 启动 配置下发 port=\(lp) log=\(hevLog)")

        hevExitInfo = "启动中…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var attempt = 0
            while true {
                attempt += 1
                let t0 = Date()
                let code = HevTunnel.run(config: cfg)
                let dt = Date().timeIntervalSince(t0)
                let info = "退出 code=\(code) 跑了\(String(format: "%.2f", dt))s fd=\(HevTunnel.lastFD) 第\(attempt)次"
                TunnelLog.add("hev " + info)
                NSLog("hev 退出 code=\(code) 运行 \(Int(dt))s")
                let bad = (code != 0) || (HevTunnel.lastFD < 0)
                // 引擎异常退出会让「只有名单 IP 黑洞」：其它流量不受影响，所以必须自动拉起来
                guard let self = self, self.running, bad, attempt < 3 else {
                    DispatchQueue.main.async { self?.hevExitInfo = info }
                    return
                }
                TunnelLog.add("hev 异常，1.5 秒后重启（第\(attempt + 1)次）")
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
    }

    private func handlePacket(_ data: Data) {
        let b = [UInt8](data)
        let ver = b.isEmpty ? 0 : (b[0] >> 4)
        if ver == 6 { v6Dropped += 1; return }
        guard b.count >= 20, ver == 4 else { return }
        let ihl = Int(b[0] & 0x0F) * 4
        guard ihl >= 20, b.count >= ihl + 8 else { return }
        let totalLen = Int(b[2]) << 8 | Int(b[3])
        let end = min(b.count, max(totalLen, ihl))
        let proto = b[9]
        let srcIP = Array(b[12..<16])
        let dstIP = Array(b[16..<20])
        if proto == 6 {
            handleTCP(b, ihl, end, srcIP, dstIP)
        } else if proto == 17 {
            // UDP 不进隧道；名单内 UDP 回 ICMP，让 QUIC 快速回落到 TCP
            udpDropped += 1
            if end >= ihl + 4 {
                let dport = UInt16(b[ihl + 2]) << 8 | UInt16(b[ihl + 3])
                if dport == 443 || dport == 80 || dport == 853 {
                    sendICMPUnreachable(b, ihl, end, srcIP, dstIP)
                }
            }
        }
    }

    /// UDP 直连转发：按会话复用 socket（游戏 UDP 每个包换源端口会被服务器当成新连接，必须复用）
    private func forwardUDP(_ b: [UInt8], _ ihl: Int, _ end: Int,
                            _ srcIP: [UInt8], _ dstIP: [UInt8]) {
        guard end >= ihl + 8 else { return }
        let srcPort = UInt16(b[ihl]) << 8 | UInt16(b[ihl + 1])
        let dstPort = UInt16(b[ihl + 2]) << 8 | UInt16(b[ihl + 3])
        let payload = Array(b[(ihl + 8)..<end])

        // DNS 是一问一答，直接用临时 socket，不占会话表
        if dstPort == 53 {
            forwardUDPSingle(payload, srcIP: srcIP, srcPort: srcPort, dstIP: dstIP, dstPort: dstPort)
            return
        }

        let key = "\(ipStr(srcIP)):\(srcPort)>\(ipStr(dstIP)):\(dstPort)"
        udpFlowLock.lock()
        if let box = udpFlows[key] {
            box.last = Date()
            let fd = box.fd
            udpFlowLock.unlock()
            if !payload.isEmpty {
                let sent = payload.withUnsafeBytes { send(fd, $0.baseAddress, payload.count, 0) }
                if sent < 0 {
                    // socket 已经关掉了：清掉这条，下一个包重新建
                    udpFlowLock.lock()
                    if udpFlows[key]?.fd == fd { udpFlows.removeValue(forKey: key) }
                    udpFlowLock.unlock()
                    close(fd)
                } else {
                    udpForwarded += 1
                }
            }
            return
        }
        if udpFlows.count >= 512 {
            udpFlowLock.unlock()
            udpDropped += 1
            return
        }
        udpFlowLock.unlock()

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = dstPort.bigEndian
        guard inet_pton(AF_INET, ipStr(dstIP), &addr.sin_addr) == 1 else { return }

        let s = socket(AF_INET, SOCK_DGRAM, 0)
        if s < 0 { return }
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 { close(s); udpDropped += 1; return }

        let box = UDPFlowBox(fd: s)
        udpFlowLock.lock()
        udpFlows[key] = box
        udpFlowLock.unlock()
        if !payload.isEmpty {
            _ = payload.withUnsafeBytes { send(s, $0.baseAddress, payload.count, 0) }
        }
        udpForwarded += 1

        let cIP = srcIP, cPort = srcPort, sIP = dstIP, sPort = dstPort
        DispatchQueue.global().async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 2048)
            while true {
                let n = recv(s, &buf, buf.count, 0)
                if n <= 0 { break }
                box.last = Date()
                if n > 1400 { continue }
                let reply = Array(buf[0..<n])
                if let p = PacketBuilder.udp(srcIP: sIP, srcPort: sPort,
                                            dstIP: cIP, dstPort: cPort, payload: reply) {
                    self?.writePacket(p)
                }
            }
            close(s)
            guard let self = self else { return }
            self.udpFlowLock.lock()
            if self.udpFlows[key]?.fd == s { self.udpFlows.removeValue(forKey: key) }
            self.udpFlowLock.unlock()
        }
    }

    /// DNS 这类一问一答：临时 socket 发一次、收一次就关
    private func forwardUDPSingle(_ payload: [UInt8], srcIP: [UInt8], srcPort: UInt16,
                                  dstIP: [UInt8], dstPort: UInt16) {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = dstPort.bigEndian
        guard inet_pton(AF_INET, ipStr(dstIP), &addr.sin_addr) == 1 else { return }
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        if s < 0 { return }
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 { close(s); udpDropped += 1; return }
        if !payload.isEmpty {
            _ = payload.withUnsafeBytes { send(s, $0.baseAddress, payload.count, 0) }
        }
        DispatchQueue.global().async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 2048)
            let n = recv(s, &buf, buf.count, 0)
            close(s)
            guard n > 0, n <= 1400 else { return }
            let reply = Array(buf[0..<n])
            if let p = PacketBuilder.udp(srcIP: dstIP, srcPort: dstPort,
                                        dstIP: srcIP, dstPort: srcPort, payload: reply) {
                self?.writePacket(p)
            }
        }
    }

    /// 给 UDP 回 ICMP 端口不可达（IPv4）
    private func sendICMPUnreachable(_ b: [UInt8], _ ihl: Int, _ end: Int, _ srcIP: [UInt8], _ dstIP: [UInt8]) {
        var icmp: [UInt8] = [3, 3, 0, 0, 0, 0, 0, 0]   // type 3 (unreachable), code 3 (port)
        icmp += Array(b[0..<min(end, ihl + 8)])         // 原 IP 头 + 8 字节负载
        let cs = PacketTunnelProvider.checksum(icmp)
        icmp[2] = UInt8(cs >> 8)
        icmp[3] = UInt8(cs & 0xFF)

        var pkt = [UInt8](repeating: 0, count: 20)
        pkt[0] = 0x45
        let total = 20 + icmp.count
        pkt[2] = UInt8(total >> 8)
        pkt[3] = UInt8(total & 0xFF)
        pkt[8] = 64
        pkt[9] = 1
        pkt[12] = dstIP[0]; pkt[13] = dstIP[1]; pkt[14] = dstIP[2]; pkt[15] = dstIP[3]
        pkt[16] = srcIP[0]; pkt[17] = srcIP[1]; pkt[18] = srcIP[2]; pkt[19] = srcIP[3]
        let hcs = PacketTunnelProvider.checksum(pkt)
        pkt[10] = UInt8(hcs >> 8)
        pkt[11] = UInt8(hcs & 0xFF)

        writePacket(Data(pkt + icmp))
    }

    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
        while (sum >> 16) != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        return UInt16(~sum & 0xFFFF)
    }

    /// 记录最近被代理的目标，诊断用
    fileprivate func noteHit(_ host: String, _ port: UInt16) {
        let s = "\(host):\(port)"
        routeLock.lock()
        recentHits.removeAll { $0 == s }
        recentHits.insert(s, at: 0)
        if recentHits.count > 6 { recentHits.removeLast(recentHits.count - 6) }
        routeLock.unlock()
    }

    // MARK: - TCP：纯转发

    private func handleTCP(_ b: [UInt8], _ ihl: Int, _ end: Int, _ srcIP: [UInt8], _ dstIP: [UInt8]) {
        guard end >= ihl + 20 else { return }
        let srcPort = UInt16(b[ihl]) << 8 | UInt16(b[ihl + 1])
        let dstPort = UInt16(b[ihl + 2]) << 8 | UInt16(b[ihl + 3])
        let seq = be32(b, ihl + 4)
        let ackNo = be32(b, ihl + 8)
        let win = UInt32(b[ihl + 14]) << 8 | UInt32(b[ihl + 15])
        let off = Int(b[ihl + 12] >> 4) * 4
        guard off >= 20, end >= ihl + off else { return }
        let flags = b[ihl + 13]
        let payloadLen = max(0, end - ihl - off)
        let payload = payloadLen > 0 ? Array(b[(ihl + off)..<(ihl + off + payloadLen)]) : []

        let key = "\(ipStr(srcIP)):\(srcPort)>\(ipStr(dstIP)):\(dstPort)"

        if flags & 0x02 != 0 { // SYN
            if flags & 0x10 != 0 { return } // SYN-ACK 是响应，不处理
            relaysLock.lock()
            if let r = relays[key] {
                relaysLock.unlock()
                // 客户端重传 SYN（我们的 SYN-ACK 丢了）：重发同一份 SYN-ACK，别让连接卡死
                r.resendSYNACK()
                return
            }
            if relays.count >= 1024 {
                relaysLock.unlock()
                if let p = PacketBuilder.tcp(srcIP: dstIP, dstIP: srcIP,
                                             srcPort: dstPort, dstPort: srcPort,
                                             seq: 0, ack: seq &+ 1, flags: 0x14, payload: []) {
                    writePacket(p)
                }
                return
            }
            let hit = domainFor(ipStr(dstIP))
            let byPort = PacketTunnelProvider.proxyPorts.contains(dstPort)
            let r = Relay(provider: self, key: key,
                          clientIP: srcIP, clientPort: srcPort,
                          serverIP: dstIP, serverPort: dstPort,
                          clientSeq: seq &+ 1,
                          targetDomain: hit)
            relays[key] = r
            relaysLock.unlock()
            let toProxy = (hit != nil) || byPort
            if toProxy { noteHit(hit ?? ipStr(dstIP), dstPort) } else { directHits += 1 }
            DispatchQueue.global().async { [weak self] in
                guard let self = self else { return }
                let ok = toProxy
                    ? r.connectSocks(host: self.socksHost, port: self.socksPort,
                                     user: self.socksUser, pass: self.socksPass)
                    : r.connectDirect()
                if ok {
                    r.sendSYNACK()
                    r.startReadLoop()
                } else {
                    r.sendRST()
                    self.remove(r)
                }
            }
            return
        }

        relaysLock.lock()
        let relay = relays[key]
        relaysLock.unlock()

        guard let r = relay else {
            // 连接已经不在了：给客户端回 RST，让它立刻重连，而不是干等超时
            if !payload.isEmpty, flags & 0x04 == 0 {
                if let p = PacketBuilder.tcp(srcIP: dstIP, dstIP: srcIP,
                                             srcPort: dstPort, dstPort: srcPort,
                                             seq: 0, ack: seq &+ UInt32(payload.count),
                                             flags: 0x14, payload: []) {
                    writePacket(p)
                }
            }
            return
        }

        if flags & 0x04 != 0 { // RST
            r.shutdown()
            remove(r)
            return
        }

        r.onClientAck(ackNo, window: win)

        if !payload.isEmpty { r.receive(payload, seq: seq) }
        if flags & 0x01 != 0 { r.onClientFIN() }
    }

    func remove(_ r: Relay) {
        relaysLock.lock()
        if relays[r.key] === r { relays.removeValue(forKey: r.key) }
        relaysLock.unlock()
        r.shutdown()
    }

    func writePacket(_ data: Data) {
        guard running else { return }
        packetFlow.writePackets([data], withProtocols: [NSNumber(value: AF_INET)])
    }

    // MARK: - SOCKS5 / socket 工具

    static func tcpConnect(fd: Int32, host: String, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) != 1 { return false }
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS {
                _ = fcntl(fd, F_SETFL, origFlags)
                return false
            }
            var wfds = fd_set()
            withUnsafeMutablePointer(to: &wfds) { memset($0, 0, MemoryLayout<fd_set>.size) }
            let idx = Int(fd) / 32
            let bit = Int32(1) << (Int(fd) % 32)
            withUnsafeMutablePointer(to: &wfds) { p in
                p.withMemoryRebound(to: Int32.self, capacity: 32) { $0[idx] |= bit }
            }
            var wt = timeval(tv_sec: 5, tv_usec: 0)
            let sel = select(fd + 1, nil, &wfds, nil, &wt)
            if sel <= 0 {
                _ = fcntl(fd, F_SETFL, origFlags)
                return false
            }
            var soErr: Int32 = 0
            var elen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &elen)
            if soErr != 0 {
                _ = fcntl(fd, F_SETFL, origFlags)
                return false
            }
        }
        _ = fcntl(fd, F_SETFL, origFlags)
        return true
    }

    static func socksConnect(fd: Int32, host: String, port: UInt16,
                             dstIP: [UInt8], dstPort: UInt16,
                             user: String, pass: String,
                             domain: String? = nil) -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) != 1 { return false }
        // 非阻塞 connect + 4 秒超时：阻塞 connect 在弱网下会卡到十几秒，表现就是“点了连不上”
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS {
                _ = fcntl(fd, F_SETFL, origFlags)
                return false
            }
            var wfds = fd_set()
            withUnsafeMutablePointer(to: &wfds) { memset($0, 0, MemoryLayout<fd_set>.size) }
            let idx = Int(fd) / 32
            let bit = Int32(1) << (Int(fd) % 32)
            withUnsafeMutablePointer(to: &wfds) { p in
                p.withMemoryRebound(to: Int32.self, capacity: 32) { $0[idx] |= bit }
            }
            var wt = timeval(tv_sec: 4, tv_usec: 0)
            let sel = select(fd + 1, nil, &wfds, nil, &wt)
            if sel <= 0 {
                _ = fcntl(fd, F_SETFL, origFlags)
                return false
            }
            var soErr: Int32 = 0
            var elen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &elen)
            if soErr != 0 {
                _ = fcntl(fd, F_SETFL, origFlags)
                return false
            }
        }
        _ = fcntl(fd, F_SETFL, origFlags)

        var ub = Array(user.utf8), pb = Array(pass.utf8)
        if ub.count > 255 { ub = Array(ub.prefix(255)) }
        if pb.count > 255 { pb = Array(pb.prefix(255)) }
        // 有账号就把「账号密码认证」放前面，让服务器优先选它，避免被推成匿名再被拒
        var methods: [UInt8] = ub.isEmpty ? [0x00] : [0x02, 0x00]
        let greeting: [UInt8] = [0x05, UInt8(methods.count)] + methods
        if !writeAll(fd, greeting) { return false }

        var reply = [UInt8](repeating: 0, count: 2)
        if !readExact(fd, &reply, 2) || reply[0] != 0x05 { return false }

        if reply[1] == 0x02 {
            if ub.isEmpty { return false }
            let auth: [UInt8] = [0x01, UInt8(ub.count)] + ub + [UInt8(pb.count)] + pb
            if !writeAll(fd, auth) { return false }
            var ar = [UInt8](repeating: 0, count: 2)
            if !readExact(fd, &ar, 2) || ar[1] != 0x00 { return false }
        } else if reply[1] != 0x00 {
            return false
        }

        // 目标地址：有域名就用域名（ATYP=0x03），服务器端看到的就是域名；否则退回 IP
        var dst: [UInt8]
        if let d = domain, !d.isEmpty, d.utf8.count <= 255 {
            let db = Array(d.utf8)
            dst = [0x03, UInt8(db.count)] + db
        } else {
            dst = [0x01] + dstIP
        }
        let req: [UInt8] = [0x05, 0x01, 0x00] + dst + [UInt8(dstPort >> 8), UInt8(dstPort & 0xFF)]
        if !writeAll(fd, req) { return false }

        var head = [UInt8](repeating: 0, count: 4)
        if !readExact(fd, &head, 4) || head[0] != 0x05 || head[1] != 0x00 { return false }
        var rest = 0
        switch head[3] {
        case 0x01: rest = 4 + 2
        case 0x04: rest = 16 + 2
        case 0x03:
            var l = [UInt8](repeating: 0, count: 1)
            if !readExact(fd, &l, 1) { return false }
            rest = Int(l[0]) + 2
        default: return false
        }
        if rest > 0 {
            var junk = [UInt8](repeating: 0, count: rest)
            if !readExact(fd, &junk, rest) { return false }
        }
        return true
    }

    static func writeAll(_ fd: Int32, _ buf: [UInt8]) -> Bool {
        var sent = 0
        while sent < buf.count {
            let n = buf.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: sent), buf.count - sent, 0)
            }
            if n <= 0 {
                if errno == EINTR { continue }
                return false
            }
            sent += n
        }
        return true
    }

    static func readExact(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: got), count - got, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            got += n
        }
        return true
    }

    fileprivate func ipStr(_ ip: [UInt8]) -> String {
        return "\(ip[0]).\(ip[1]).\(ip[2]).\(ip[3])"
    }

    fileprivate func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
}

// MARK: - 单条 TCP 连接（保序 + 去重 + 流控 + 超时重传）

final class Relay {
    let key: String
    let clientIP: [UInt8], clientPort: UInt16
    let serverIP: [UInt8], serverPort: UInt16
    let targetDomain: String?

    private let lock = NSCondition()
    private var nextServerSeq: UInt32     // 我要发给客户端的数据，下一个字节序号
    private var synSeq: UInt32            // SYN-ACK 用的初始序号
    private var ackedByClient: UInt32     // 客户端已经 ACK 到哪（流控用）
    private var clientWindow: UInt32 = 65535
    private var expectFromClient: UInt32  // 期望客户端下一个字节序号（累加 ACK 用）
    private var outOfOrder: [UInt32: [UInt8]] = [:]
    private var bufferedBytes = 0

    // 已发出但没被确认的段（用于超时重传）
    private var segs: [(seq: UInt32, data: [UInt8])] = []
    private var segBytes = 0
    private var lastAckAt = Date()

    private var synSent = false
    private var finSent = false
    private var fd: Int32 = -1
    private var closed = false
    private let writeQueue: DispatchQueue
    private weak var provider: PacketTunnelProvider?

    /// 未确认数据上限（远小于对端接收窗口，避免灌爆导致丢包重传）
    private static let window: UInt32 = 32 * 1024
    /// 乱序缓存上限
    private static let maxBuffered = 128 * 1024
    /// 待确认段缓存上限
    private static let maxSegBytes = 96 * 1024

    init(provider: PacketTunnelProvider?, key: String,
         clientIP: [UInt8], clientPort: UInt16,
         serverIP: [UInt8], serverPort: UInt16,
         clientSeq: UInt32,
         targetDomain: String? = nil) {
        self.provider = provider
        self.key = key
        self.clientIP = clientIP
        self.clientPort = clientPort
        self.serverIP = serverIP
        self.serverPort = serverPort
        self.targetDomain = targetDomain
        let s = UInt32.random(in: 1...0x7FFF_FFFF)
        self.synSeq = s
        self.nextServerSeq = s
        self.ackedByClient = s
        self.expectFromClient = clientSeq
        self.writeQueue = DispatchQueue(label: "sct.relay.\(clientPort)")
    }

    // MARK: 连接

    /// 名单外的连接：直接连目标 IP:端口，不做任何改写（相当于原来的系统直连）
    func connectDirect() -> Bool {
        let host = "\(serverIP[0]).\(serverIP[1]).\(serverIP[2]).\(serverIP[3])"
        for attempt in 0..<2 {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            if s < 0 { return false }
            var noSigPipe: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var nodelay: Int32 = 1
            setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 6, tv_usec: 0)
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            if PacketTunnelProvider.tcpConnect(fd: s, host: host, port: serverPort) {
                lock.lock()
                fd = s
                let dead = closed
                lock.unlock()
                if dead { close(s); return false }
                return true
            }
            close(s)
            if attempt == 0 { usleep(200_000) }
        }
        return false
    }

    func connectSocks(host: String, port: UInt16, user: String, pass: String) -> Bool {
        // 服务器偶尔抽风，失败一次立刻换新 socket 再试一次，减少“连不上就废”的概率
        for attempt in 0..<2 {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            if s < 0 { return false }
            var tv = timeval(tv_sec: 6, tv_usec: 0)
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            // 关掉 Nagle，小包立刻发，游戏 / 反作弊心跳不被攒包拖慢
            var nodelay: Int32 = 1
            setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))

            let ok = PacketTunnelProvider.socksConnect(fd: s, host: host, port: port,
                                                       dstIP: serverIP, dstPort: serverPort,
                                                       user: user, pass: pass,
                                                       domain: targetDomain)
            if ok {
                lock.lock()
                fd = s
                let dead = closed
                lock.unlock()
                if dead { close(s); return false }
                return true
            }
            close(s)
            if attempt == 0 { usleep(200_000) }
        }
        return false
    }

    // MARK: 服务端 → 客户端

    func sendSYNACK() {
        lock.lock()
        if synSent {
            lock.unlock()
            resendSYNACK()
            return
        }
        synSent = true
        let a = expectFromClient
        nextServerSeq = synSeq &+ 1
        lock.unlock()
        emit(seq: synSeq, ack: a, flags: 0x12, payload: [], mss: 1300)
    }

    /// 客户端重传 SYN：把同一份 SYN-ACK 再发一遍，别让连接卡死
    func resendSYNACK() {
        lock.lock()
        let s = synSeq
        let a = expectFromClient
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x12, payload: [], mss: 1300)
    }

    func sendACK() {
        lock.lock()
        let s = nextServerSeq
        let a = expectFromClient
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x10, payload: [])
    }

    func sendRST() {
        lock.lock()
        let s = nextServerSeq
        let a = expectFromClient
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x14, payload: [])
    }

    private func emit(seq: UInt32, ack: UInt32, flags: UInt8, payload: [UInt8], mss: UInt16? = nil) {
        guard let p = PacketBuilder.tcp(srcIP: serverIP, dstIP: clientIP,
                                        srcPort: serverPort, dstPort: clientPort,
                                        seq: seq, ack: ack, flags: flags, payload: payload,
                                        mss: mss) else { return }
        provider?.writePacket(p)
    }

    /// 客户端 ACK 推进 → 放开窗口，并丢掉已确认的缓存段
    func onClientAck(_ a: UInt32, window w: UInt32) {
        lock.lock()
        if Int32(bitPattern: a &- ackedByClient) > 0,
           Int32(bitPattern: nextServerSeq &- a) >= 0 {
            ackedByClient = a
            lastAckAt = Date()
            var i = 0
            while i < segs.count {
                let s = segs[i]
                if Int32(bitPattern: a &- (s.seq &+ UInt32(s.data.count))) >= 0 {
                    segBytes -= s.data.count
                    segs.remove(at: i)
                } else {
                    i += 1
                }
            }
            lock.broadcast()
        }
        clientWindow = w
        lock.unlock()
    }

    // MARK: 客户端 → 服务端（严格保序 + 去重；FIN 真的半关闭 socket）

    func receive(_ payload: [UInt8], seq: UInt32) {
        lock.lock()
        if closed { lock.unlock(); return }

        var chunks: [[UInt8]] = []
        var data = payload
        let d = Int(Int32(bitPattern: seq &- expectFromClient))

        if d < 0 {
            let skip = -d
            if skip >= data.count {
                // 纯重传，已经转发过了：只补一个 ACK
                let a = expectFromClient
                lock.unlock()
                sendACKValue(a)
                return
            }
            data = Array(data[skip...])
        } else if d > 0 {
            // 有缺口：先缓存，等前面的补齐再按序写出去
            if outOfOrder[seq] == nil {
                outOfOrder[seq] = data
                bufferedBytes += data.count
            }
            let overflow = bufferedBytes > Relay.maxBuffered
            let a = expectFromClient
            lock.unlock()
            if overflow { shutdown() } else { sendACKValue(a) }
            return
        }

        chunks.append(data)
        expectFromClient = expectFromClient &+ UInt32(data.count)

        while let next = outOfOrder[expectFromClient] {
            outOfOrder.removeValue(forKey: expectFromClient)
            bufferedBytes -= next.count
            expectFromClient = expectFromClient &+ UInt32(next.count)
            chunks.append(next)
        }
        let ackNow = expectFromClient
        lock.unlock()

        for c in chunks { enqueueWrite(c) }
        sendACKValue(ackNow)
    }

    private func sendACKValue(_ a: UInt32) {
        lock.lock()
        let s = nextServerSeq
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x10, payload: [])
    }

    private func enqueueWrite(_ data: [UInt8]) {
        lock.lock()
        let s = fd
        let dead = closed
        lock.unlock()
        guard s >= 0, !dead else { return }
        writeQueue.async {
            _ = PacketTunnelProvider.writeAll(s, data)
        }
    }

    /// 客户端 FIN：回 FIN+ACK，同时把 socket 写端半关闭，让服务器真的看到 EOF
    func onClientFIN() {
        lock.lock()
        let s = nextServerSeq
        expectFromClient = expectFromClient &+ 1   // FIN 占一个序号
        let a = expectFromClient
        let sock = fd
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x11, payload: [])
        if sock >= 0 { Darwin.shutdown(sock, SHUT_WR) }
    }

    // MARK: 服务端 → 客户端 数据（窗口流控 + 超时重传）

    private func sendData(_ piece: [UInt8]) -> Bool {
        lock.lock()
        var waited: TimeInterval = 0
        while !closed {
            let outstanding = nextServerSeq &- ackedByClient
            let peerWin = max(clientWindow, 4096)
            let limit = min(Relay.window, peerWin)
            if outstanding <= limit { break }
            if waited >= 5 { break }   // 对端长时间不收，交给上层重连
            lock.wait(until: Date().addingTimeInterval(0.2))
            waited += 0.2
        }
        if closed { lock.unlock(); return false }
        let s = nextServerSeq
        let a = expectFromClient
        nextServerSeq = nextServerSeq &+ UInt32(piece.count)
        segs.append((s, piece))
        segBytes += piece.count
        while segBytes > Relay.maxSegBytes && segs.count > 1 {
            let old = segs.removeFirst()
            segBytes -= old.data.count
        }
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x18, payload: piece)
        return true
    }

    /// 超过 400ms 没有 ACK 进展，就把最早那段重传一次
    private func retransmitIfNeeded() {
        lock.lock()
        let overdue = !segs.isEmpty && Date().timeIntervalSince(lastAckAt) > 0.4
        let seg = overdue ? segs.first : nil
        let a = expectFromClient
        if overdue { lastAckAt = Date() }
        lock.unlock()
        if let seg = seg {
            emit(seq: seg.seq, ack: a, flags: 0x18, payload: seg.data)
        }
    }

    func startReadLoop() {
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            // 读超时短一点，方便定时检查重传
            var tv = timeval(tv_sec: 0, tv_usec: 300_000)
            self.lock.lock()
            let s0 = self.fd
            self.lock.unlock()
            if s0 >= 0 { setsockopt(s0, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) }

            var buf = [UInt8](repeating: 0, count: 32 * 1024)
            let cap = buf.count
            while true {
                self.lock.lock()
                let s = self.fd
                let dead = self.closed
                self.lock.unlock()
                if dead || s < 0 { break }

                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.recv(s, base, cap, 0)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        self.retransmitIfNeeded()
                        continue
                    }
                    break
                }
                if n == 0 { break }

                var off = 0
                while off < n {
                    let piece = Array(buf[off..<min(off + 1200, n)])
                    if !self.sendData(piece) { return }
                    off += piece.count
                }
                self.retransmitIfNeeded()
            }

            // 服务器侧结束：发 FIN，稍等一下客户端的 ACK 再拆
            self.finishFromServer()
        }
    }

    private func finishFromServer() {
        lock.lock()
        if finSent { lock.unlock(); return }
        finSent = true
        let s = nextServerSeq
        let a = expectFromClient
        nextServerSeq = nextServerSeq &+ 1
        lock.unlock()
        emit(seq: s, ack: a, flags: 0x11, payload: [])
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            if let p = self.provider { p.remove(self) }
        }
    }

    func shutdown() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let s = fd
        fd = -1
        segs.removeAll()
        segBytes = 0
        lock.broadcast()
        lock.unlock()
        if s >= 0 { close(s) }
    }
}

// MARK: - 组包

enum PacketBuilder {

    static func tcp(srcIP: [UInt8], dstIP: [UInt8], srcPort: UInt16, dstPort: UInt16,
                    seq: UInt32, ack: UInt32, flags: UInt8, payload: [UInt8],
                    mss: UInt16? = nil) -> Data? {
        var opts: [UInt8] = []
        if let m = mss {
            opts = [0x02, 0x04, UInt8(m >> 8), UInt8(m & 0xFF)]
        }
        let headerLen = 20 + opts.count
        let dataOffset = UInt8(headerLen / 4) << 4

        var tcp: [UInt8] = []
        tcp.reserveCapacity(headerLen + payload.count)
        tcp += [UInt8(srcPort >> 8), UInt8(srcPort & 0xFF), UInt8(dstPort >> 8), UInt8(dstPort & 0xFF)]
        tcp += be32(seq)
        tcp += be32(ack)
        tcp += [dataOffset, flags, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00]
        tcp += opts
        tcp += payload

        let pseudo: [UInt8] = srcIP + dstIP + [0x00, 0x06, UInt8((tcp.count >> 8) & 0xFF), UInt8(tcp.count & 0xFF)]
        let c = checksum(pseudo + tcp)
        tcp[16] = UInt8(c >> 8)
        tcp[17] = UInt8(c & 0xFF)
        return ipPacket(srcIP: srcIP, dstIP: dstIP, proto: 0x06, payload: tcp)
    }

    static func udp(srcIP: [UInt8], srcPort: UInt16, dstIP: [UInt8], dstPort: UInt16,
                    payload: [UInt8]) -> Data? {
        var udp: [UInt8] = []
        udp += [UInt8(srcPort >> 8), UInt8(srcPort & 0xFF), UInt8(dstPort >> 8), UInt8(dstPort & 0xFF)]
        let len = 8 + payload.count
        udp += [UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF), 0x00, 0x00]
        udp += payload
        // IPv4 下 UDP 校验和填 0 表示不校验，兼容性最好，杜绝自算错被客户端丢包
        udp[6] = 0x00
        udp[7] = 0x00
        return ipPacket(srcIP: srcIP, dstIP: dstIP, proto: 0x11, payload: udp)
    }

    private static func ipPacket(srcIP: [UInt8], dstIP: [UInt8], proto: UInt8, payload: [UInt8]) -> Data {
        var ip: [UInt8] = [0x45, 0x00]
        let total = 20 + payload.count
        ip += [UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF)]
        ip += [0x00, 0x00, 0x40, 0x00, 0x40, proto, 0x00, 0x00]
        ip += srcIP + dstIP
        let ic = checksum(ip)
        ip[10] = UInt8(ic >> 8)
        ip[11] = UInt8(ic & 0xFF)
        return Data(ip + payload)
    }

    static func be32(_ v: UInt32) -> [UInt8] {
        return [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum & 0xFFFF)
    }
}

/// 一条 UDP 会话（客户端五元组 → 目标），复用同一个 socket
final class UDPFlowBox {
    let fd: Int32
    var last: Date
    init(fd: Int32) {
        self.fd = fd
        self.last = Date()
    }
}

