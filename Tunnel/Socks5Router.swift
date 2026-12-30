import Foundation
import Darwin

/// 本地 socks5 中转服务（只监听 127.0.0.1）。
///
/// 隧道由 hev(lwIP) 全量接管，所有连接都会以 socks5 请求的形式打到这里，
/// 于是“按端口分流”在系统层面不存在的问题，在这里用一行判断解决：
///   - 目的端口命中（默认 17500）或域名命中 → 串联到远端 socks5 服务器
///   - 其余一律真实直连（NE 进程里的 socket 不经过隧道，等于走物理网卡）
final class Socks5Router {

    static let shared = Socks5Router()

    var upstreamHost: String = ""
    var upstreamPort: UInt16 = 1080
    var upstreamUser: String = ""
    var upstreamPass: String = ""

    /// 需要走服务器的目的端口
    var proxyPorts: Set<UInt16> = [17500]
    /// 需要走服务器的域名（后缀匹配，空表示不额外加）
    var proxyDomains: [String] = []
    /// 名单域名解析出来的 IP（内部已用 IP 表示，命中就照旧走服务器）
    var proxyIPs: Set<String> = []

    private var listenFD: Int32 = -1
    private(set) var running = false
    private(set) var port: UInt16 = 0

    /// 出口物理网卡 ifindex：不靠名字猜，逐个物理网卡真连一次公网 443 实测挑通的。
    /// 扩展进程自己建的 socket 默认会被系统再送回本隧道形成死循环，
    /// 必须用 IP_BOUND_IF 绑到真正能出网的物理网卡，直连才能通。
    private let egressLock = NSLock()
    private var egressIf: Int32 = 0
    private var egressName: String = "未探测"
    private var egressPicked = false
    private var lastEgressPick = Date(timeIntervalSince1970: 0)
    /// 直连诊断计数
    private(set) var directOK = 0
    private(set) var directFail = 0
    private(set) var lastConnectErr: Int32 = 0
    private var inflightDirect = 0
    private var failLog: [String] = []
    private let statLock = NSLock()

    // MARK: - 生命周期

    @discardableResult
    func start(preferredPort: UInt16 = 17890) -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        if running { return port }
        Thread.detachNewThread { [weak self] in self?.ensureEgress() }

        for candidate in [preferredPort, 0] {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let ok = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok != 0 { close(fd); continue }
            if listen(fd, 128) != 0 { close(fd); continue }

            var got = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &got) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getsockname(fd, sa, &len)
                }
            }
            listenFD = fd
            port = UInt16(bigEndian: got.sin_port)
            running = true
            Thread.detachNewThread { [weak self] in self?.acceptLoop() }
            return port
        }
        return 0
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    private let lock = NSLock()

    private func acceptLoop() {
        while running {
            let fd = listenFD
            if fd < 0 { break }
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &len)
                }
            }
            if c < 0 {
                if errno == EINTR { continue }
                usleep(30_000)
                continue
            }
            Thread.detachNewThread { [weak self] in self?.handle(client: c) }
        }
    }

    // MARK: - 单个客户端

    private func handle(client: Int32) {
        defer { close(client) }
        setTimeout(client, 30)

        // 握手：只支持 no-auth / user-pass
        guard let hello = readExact(client, 2), hello[0] == 0x05 else { return }
        let n = Int(hello[1])
        guard n > 0, let methods = readExact(client, n) else { return }
        var useAuth = false
        for m in methods {
            if m == 0x00 { useAuth = false; break }
            if m == 0x02 { useAuth = true }
        }
        if writeAll(client, [0x05, useAuth ? 0x02 : 0x00]) == false { return }
        if useAuth {
            guard let v = readExact(client, 2), v[0] == 0x01 else { return }
            let ul = Int(v[1])
            guard let u = readExact(client, ul) else { return }
            guard let pl = readExact(client, 1) else { return }
            guard let p = readExact(client, Int(pl[0])) else { return }
            _ = u; _ = p
            if writeAll(client, [0x01, 0x00]) == false { return }
        }

        // 请求
        guard let head = readExact(client, 4), head[0] == 0x05 else { return }
        let cmd = head[1]
        let atyp = head[3]
        var host = ""
        var ipv4: UInt32 = 0
        var isIPv4 = false

        switch atyp {
        case 0x01:
            guard let b = readExact(client, 4) else { return }
            var raw: UInt32 = 0
            b.withUnsafeBytes { raw = $0.load(as: UInt32.self) }
            ipv4 = raw
            isIPv4 = true
            host = "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
        case 0x03:
            guard let l = readExact(client, 1) else { return }
            guard let d = readExact(client, Int(l[0])), let s = String(bytes: d, encoding: .utf8) else { return }
            host = s
        case 0x04:
            guard let b = readExact(client, 16) else { return }
            var arr = [UInt8]()
            for i in stride(from: 0, to: 16, by: 2) { arr.append(b[i]) }
            host = "[" + b.map { String(format: "%02x", $0) }.joined() + "]"
            _ = arr
        default:
            return
        }
        guard let pb = readExact(client, 2) else { return }
        let dport = UInt16(pb[0]) << 8 | UInt16(pb[1])

        switch cmd {
        case 0x01:
            let viaProxy = shouldProxy(host: host, port: dport)
            var outFD: Int32 = -1
            if viaProxy {
                outFD = connectUpstream(host: host, port: dport, isIPv4: isIPv4, ipv4: ipv4)
                if outFD < 0 {
                    // 服务器这条线没成，绝不能让 App 直接连不上：同一连接退回直连
                    outFD = connectDirect(host: host, port: dport)
                    if outFD >= 0 { TunnelLog.add("线路回退直连 ok") }
                }
            } else {
                outFD = connectDirect(host: host, port: dport)
                statLock.lock()
                if outFD >= 0 {
                    directOK += 1
                } else {
                    directFail += 1
                    failLog.insert("\(host):\(dport) err=\(lastConnectErr)", at: 0)
                    if failLog.count > 3 { failLog.removeLast(failLog.count - 3) }
                }
                statLock.unlock()
            }
            guard outFD >= 0 else {
                _ = writeAll(client, [0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                return
            }
            defer { close(outFD) }
            // 成功应答（BND 固定 0.0.0.0:0）
            if writeAll(client, [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) == false { return }
            setTimeout(client, 60)
            setTimeout(outFD, 60)
            relay(client, outFD)

        case 0x03:
            // UDP ASSOCIATE：全部按直连处理（DNS、QUIC 这些本来也不该走服务器）
            udpAssociate(client)

        default:
            _ = writeAll(client, [0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        }
    }

    // MARK: - 分流判断

    private func shouldProxy(host: String, port: UInt16) -> Bool {
        if proxyPorts.contains(port) { return true }
        if proxyIPs.contains(host) { return true }
        let h = host.lowercased()
        for d in proxyDomains {
            let dd = d.lowercased()
            if h == dd || h.hasSuffix("." + dd) { return true }
        }
        return false
    }

    // MARK: - 出站

    /// 所有有 IPv4 的物理网卡（排除 lo0/utun/ipsec/awdl 等），en* 排前、pdp_ip* 其次
    private static func physicalCandidates() -> [(Int32, String)] {
        var out: [(Int32, String)] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let base = addrs else { return out }
        defer { freeifaddrs(base) }
        var cur: UnsafeMutablePointer<ifaddrs>? = base
        while let p = cur {
            cur = p.pointee.ifa_next
            let flags = Int32(p.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            if name.hasPrefix("lo") || name.hasPrefix("utun") || name.hasPrefix("ipsec")
                || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("anpi")
                || name.hasPrefix("gif") || name.hasPrefix("stf") || name.hasPrefix("bridge")
                || name.hasPrefix("ap") { continue }
            let idx = Int32(if_nametoindex(p.pointee.ifa_name))
            if idx > 0 && !out.contains(where: { $0.0 == idx }) { out.append((idx, name)) }
        }
        func rank(_ n: String) -> Int { n.hasPrefix("en") ? 0 : (n.hasPrefix("pdp_ip") ? 1 : 2) }
        return out.sorted { rank($0.1) < rank($1.1) }
    }

    /// 用指定网卡（0 = 不绑）对 host:port 做一次 TCP 连接实测，2.5 秒超时
    private static func tcpProbe(host: String, port: UInt16, ifIndex: Int32) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(res) }
        let fd = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
        if fd < 0 { return false }
        defer { close(fd) }
        if ifIndex > 0 {
            var idx = ifIndex
            _ = setsockopt(fd, IPPROTO_IP, 25 /* IP_BOUND_IF */, &idx, socklen_t(MemoryLayout<Int32>.size))
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen)
        if rc == 0 { return true }
        if errno != EINPROGRESS { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if poll(&pfd, 1, 2500) <= 0 { return false }
        var soErr: Int32 = 0
        var sl = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &sl)
        return soErr == 0
    }

    /// 取出口网卡：只读网卡列表，不做任何网络实测。
    /// 这里绝对不能跑真连探测 —— 探测要 2.5 秒×多目标，会把每条连接都拖过
    /// hev 的 connect-timeout，表现就是“连上以后整机啥都不通”。
    private func ensureEgress(force: Bool = false) {
        egressLock.lock()
        defer { egressLock.unlock() }
        if force { egressPicked = false }
        if egressPicked { return }
        let cands = Socks5Router.physicalCandidates()
        if let first = cands.first {
            egressIf = first.0
            var n = "\(first.1)#\(first.0)"
            if cands.count > 1 {
                n += " 备选:" + cands.dropFirst().map { "\($0.1)#\($0.0)" }.joined(separator: ",")
            }
            egressName = n
        } else {
            egressIf = 0
            egressName = "无物理网卡"
        }
        egressPicked = true
        lastEgressPick = Date()
    }

    /// 只在自检里用的实测：逐张网卡真连一次，命中就换用它（后台跑，不挡连接）
    private func probeEgress() {
        var probeHost = "223.5.5.5"
        if let ip = PacketTunnelProvider.resolveLocal("www.baidu.com").first { probeHost = ip }
        let targets: [(String, UInt16)] = [(probeHost, 443), ("223.5.5.5", 443), ("114.114.114.114", 53)]
        var chosen: Int32 = 0
        var chosenName = "无"
        var notes: [String] = []
        for (idx, name) in Socks5Router.physicalCandidates() {
            var ok = false
            for (h, pt) in targets where !ok {
                ok = Socks5Router.tcpProbe(host: h, port: pt, ifIndex: idx)
            }
            notes.append("\(name)#\(idx)=\(ok ? "通" : "断")")
            if ok && chosen == 0 { chosen = idx; chosenName = name }
        }
        egressLock.lock()
        let curName = egressName
        let detail = notes.isEmpty ? "无物理网卡" : notes.joined(separator: " ")
        if chosen > 0 {
            egressIf = chosen
            egressName = "\(chosenName)#\(chosen) " + detail
        } else {
            egressName = curName + " [实测全断: " + detail + "]"
        }
        egressPicked = true
        lastEgressPick = Date()
        egressLock.unlock()
        TunnelLog.add("自检 实测出口: \(egressInfo())")
    }

    func egressInfo() -> String {
        egressLock.lock()
        defer { egressLock.unlock() }
        return "出口 \(egressName)"
    }

    /// 开机自检：把网卡、各网卡实测、直连实测、上游握手结果全部写进日志文件。
    /// 用户连上以后不管有没有网，日志里都能看到到底卡在哪一步。
    func selfTest() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let cands = Socks5Router.physicalCandidates()
            TunnelLog.add("自检 物理网卡: " + (cands.isEmpty ? "一个都没有" :
                cands.map { "\($0.1)#\($0.0)" }.joined(separator: ",")))

            guard let ip = PacketTunnelProvider.resolveLocal("www.baidu.com").first else {
                TunnelLog.add("自检 DNS: www.baidu.com 解析失败")
                return
            }
            TunnelLog.add("自检 DNS: www.baidu.com -> \(ip)")

            let unbound = Socks5Router.tcpProbe(host: ip, port: 443, ifIndex: 0)
            TunnelLog.add("自检 裸socket 连 \(ip):443 -> \(unbound ? "通" : "断")")

            // 上游服务器 TCP + SOCKS5 握手
            let fd = self.connectAny(host: self.upstreamHost, port: self.upstreamPort, preferBound: false)
            if fd < 0 {
                TunnelLog.add("自检 上游 \(self.upstreamHost):\(self.upstreamPort) TCP 不通 err=\(self.lastConnectErr)")
            } else {
                let needAuth = !self.upstreamUser.isEmpty
                var hello: [UInt8] = [0x05, needAuth ? 0x02 : 0x01]
                hello.append(needAuth ? 0x02 : 0x00)
                let wrote = self.writeAll(fd, hello)
                var res = "写失败"
                if wrote, let r = self.readExact(fd, 2) {
                    res = "method=\(r[1])"
                    if r[1] == 0x02 {
                        var ab: [UInt8] = [0x01]
                        let u = Array(self.upstreamUser.utf8), p = Array(self.upstreamPass.utf8)
                        ab.append(UInt8(u.count)); ab.append(contentsOf: u)
                        ab.append(UInt8(p.count)); ab.append(contentsOf: p)
                        if self.writeAll(fd, ab), let ar = self.readExact(fd, 2) {
                            res += " 认证=" + (ar[1] == 0x00 ? "成功" : "失败(\(ar[1]))")
                            if ar[1] == 0 {
                                var req: [UInt8] = [0x05, 0x01, 0x00, 0x03]
                                let hb = Array("www.ifeng.com".utf8)
                                req.append(UInt8(hb.count)); req.append(contentsOf: hb)
                                req.append(0x00); req.append(0x50)
                                if self.writeAll(fd, req), let h = self.readExact(fd, 4) {
                                    res += " CONNECT=" + (h[1] == 0x00 ? "成功" : "拒绝(\(h[1]))")
                                } else {
                                    res += " CONNECT=无应答"
                                }
                            }
                        } else {
                            res += " 认证无应答"
                        }
                    }
                }
                close(fd)
                TunnelLog.add("自检 上游 \(self.upstreamHost):\(self.upstreamPort) \(res)")
            }

            // 直连（走端口规则外的路径）
            let t0 = Date()
            let dfd = self.connectAny(host: ip, port: 443, preferBound: true)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if dfd >= 0 { close(dfd) }
            TunnelLog.add("自检 直连 \(ip):443 -> \(dfd >= 0 ? "通" : "不通 err=\(self.lastConnectErr)") \(ms)ms")
        }
    }

    /// 诊断自测：从扩展里直接连一个公网目标，返回 fd（<0 = 失败，错误码在 lastConnectErr）
    func probeDirect(host: String, port: UInt16) -> Int32 {
        let fd = connectDirect(host: host, port: port)
        if fd >= 0 { close(fd) }
        return fd
    }

    func statLine() -> String {
        statLock.lock()
        let ok = directOK, bad = directFail, log = failLog
        statLock.unlock()
        let tail = log.isEmpty ? "" : " [" + log.joined(separator: " | ") + "]"
        return "直连 成\(ok) 败\(bad)\(tail)"
    }

    private func connectDirect(host: String, port: UInt16) -> Int32 {
        // 兜底防回环雪崩：万一某版系统行为不同、直连包又被打回隧道，
        // 这里把并发直连卡在上限内，保证规则线路（走服务器）永远拿得到会话。
        statLock.lock()
        if inflightDirect >= 300 {
            statLock.unlock()
            lastConnectErr = EMFILE
            return -1
        }
        inflightDirect += 1
        statLock.unlock()
        defer {
            statLock.lock()
            inflightDirect -= 1
            statLock.unlock()
        }
        return connectAny(host: host, port: port, preferBound: true)
    }

    /// preferBound = true：直连目标优先绑物理网卡（绕开自己的隧道），失败再不绑重试。
    /// preferBound = false：上游服务器地址本来就在路由排除列表里，先不绑更稳。
    func connectAny(host: String, port: UInt16, preferBound: Bool) -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            lastConnectErr = -1
            return -1
        }
        defer { freeaddrinfo(res) }
        _ = preferBound
        // 一律不绑网卡。依据 Apple DTS 的明确说明（forums.developer.apple.com 714370）：
        // NE 进程自己发起的连接由系统 NECP 机制保证“不回环进本隧道”，所以裸 socket 直连
        // 本身就是走物理网络；反过来强行 IP_BOUND_IF 到物理网卡不会生效，只会让连接空等
        // 3.5 秒后失败 —— 这就是“连上了却整机啥都不通”的直接原因。
        var p: UnsafeMutablePointer<addrinfo>? = first
        var used = 0
        while let cur = p, used < 2 {
            used += 1
            if let fd = tryConnect(cur) { lastConnectErr = 0; return fd }
            p = cur.pointee.ai_next
        }
        return -1
    }

    private func tryConnect(_ cur: UnsafeMutablePointer<addrinfo>) -> Int32? {
        let fd = socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
        if fd < 0 { return nil }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = connect(fd, cur.pointee.ai_addr, cur.pointee.ai_addrlen)
        var ok = (rc == 0)
        var lastErr: Int32 = rc == 0 ? 0 : errno
        if !ok && lastErr == EINPROGRESS {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, 3500)
            if pr > 0 {
                var soErr: Int32 = 0
                var sl = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &sl)
                if soErr == 0 { ok = true } else { lastErr = soErr }
            } else {
                lastErr = ETIMEDOUT
            }
        }
        if ok {
            _ = fcntl(fd, F_SETFL, flags)
            return fd
        }
        lastConnectErr = lastErr
        close(fd)
        return nil
    }

    private func connectUpstream(host: String, port: UInt16, isIPv4: Bool, ipv4: UInt32) -> Int32 {
        // 上游服务器地址已在清理后的路由排除表里，先不绑网卡（最稳），不通再绑
        let fd = connectAny(host: upstreamHost, port: upstreamPort, preferBound: false)
        if fd < 0 {
            TunnelLog.add("上游连不上 \(upstreamHost):\(upstreamPort) err=\(lastConnectErr)")
            return -1
        }
        setTimeout(fd, 15)

        let needAuth = !upstreamUser.isEmpty
        var hello: [UInt8] = [0x05, needAuth ? 0x02 : 0x01]
        if needAuth { hello.append(0x02) } else { hello.append(0x00) }
        if writeAll(fd, hello) == false { close(fd); return -1 }
        guard let r = readExact(fd, 2), r[0] == 0x05 else { close(fd); return -1 }
        if r[1] == 0x02 {
            var ab: [UInt8] = [0x01]
            let u = Array(upstreamUser.utf8), p = Array(upstreamPass.utf8)
            ab.append(UInt8(u.count)); ab.append(contentsOf: u)
            ab.append(UInt8(p.count)); ab.append(contentsOf: p)
            if writeAll(fd, ab) == false { close(fd); return -1 }
            guard let ar = readExact(fd, 2), ar[1] == 0x00 else { close(fd); return -1 }
        } else if r[1] != 0x00 {
            close(fd); return -1
        }

        var req: [UInt8] = [0x05, 0x01, 0x00]
        if isIPv4 {
            req.append(0x01)
            req.append(UInt8((ipv4 >> 0) & 0xff))
            req.append(UInt8((ipv4 >> 8) & 0xff))
            req.append(UInt8((ipv4 >> 16) & 0xff))
            req.append(UInt8((ipv4 >> 24) & 0xff))
        } else {
            let hb = Array(host.utf8)
            req.append(0x03); req.append(UInt8(min(hb.count, 255))); req.append(contentsOf: hb.prefix(255))
        }
        req.append(UInt8(port >> 8)); req.append(UInt8(port & 0xff))
        if writeAll(fd, req) == false { close(fd); return -1 }

        guard let h = readExact(fd, 4), h[1] == 0x00 else { close(fd); return -1 }
        // 吃掉 BND 地址
        switch h[3] {
        case 0x01: if readExact(fd, 4) == nil { close(fd); return -1 }
        case 0x03:
            if let l = readExact(fd, 1), readExact(fd, Int(l[0])) == nil { close(fd); return -1 }
        case 0x04: if readExact(fd, 16) == nil { close(fd); return -1 }
        default: break
        }
        if readExact(fd, 2) == nil { close(fd); return -1 }
        setTimeout(fd, 60)
        return fd
    }

    // MARK: - 双向转发

    private func relay(_ a: Int32, _ b: Int32) {
        var buf = [UInt8](repeating: 0, count: 32768)
        var open = true
        while open {
            var fds = [pollfd(fd: a, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: b, events: Int16(POLLIN), revents: 0)]
            let n = poll(&fds, nfds_t(2), 1000)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { continue }
            for i in 0..<2 where fds[i].revents != 0 {
                let ev = fds[i].revents
                if (ev & Int16(POLLIN)) == 0 {
                    // 只有挂断/错误而没有数据可读：直接结束，避免 poll 空转
                    if (ev & (Int16(POLLHUP) | Int16(POLLERR) | Int16(POLLNVAL))) != 0 { open = false; break }
                    continue
                }
                let src = i == 0 ? a : b
                let dst = i == 0 ? b : a
                let r = buf.withUnsafeMutableBytes { p in
                    recv(src, p.baseAddress, p.count, 0)
                }
                if r <= 0 { open = false; break }
                if writeAll(dst, Array(buf[0..<r])) == false { open = false; break }
            }
        }
        shutdown(a, SHUT_RDWR)
        shutdown(b, SHUT_RDWR)
    }

    // MARK: - UDP ASSOCIATE（直连中转）

    private func udpAssociate(_ client: Int32) {
        // ufd：直连出口；ufdLocal：回包给 hev；ufdProxy：走服务器时的 UDP 出口
        let ufd = socket(AF_INET, SOCK_DGRAM, 0)
        let ufdLocal = socket(AF_INET, SOCK_DGRAM, 0)
        let ufdProxy = socket(AF_INET, SOCK_DGRAM, 0)
        if ufd < 0 || ufdLocal < 0 || ufdProxy < 0 {
            for f in [ufd, ufdLocal, ufdProxy] where f >= 0 { close(f) }
            _ = writeAll(client, [0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            return
        }
        var anyAddr = sockaddr_in()
        anyAddr.sin_family = sa_family_t(AF_INET)
        anyAddr.sin_port = 0
        anyAddr.sin_addr.s_addr = 0
        var bindFailed = false
        for f in [ufd, ufdLocal, ufdProxy] {
            let ok = withUnsafePointer(to: &anyAddr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(f, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok != 0 { bindFailed = true }
        }
        if bindFailed {
            for f in [ufd, ufdLocal, ufdProxy] { close(f) }
            _ = writeAll(client, [0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            return
        }
        var got = sockaddr_in()
        var glen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &got) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(ufd, sa, &glen)
            }
        }
        let sport = UInt16(bigEndian: got.sin_port)
        let reply: [UInt8] = [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1,
                              UInt8(sport >> 8), UInt8(sport & 0xff)]
        if writeAll(client, reply) == false {
            for f in [ufd, ufdLocal, ufdProxy] { close(f) }
            return
        }

        // 端口规则：命中 proxyPorts 的 UDP 也要走服务器（和 TCP 一样），
        // 否则游戏 17500 的 UDP 是手机直连出去的，等于没加速。
        var proxyReady = false
        var proxyFD: Int32 = -1
        var proxySrv = sockaddr_in()
        var clientUDP: sockaddr_in? = nil

        func openProxy() -> Bool {
            let tfd = connectAny(host: upstreamHost, port: upstreamPort, preferBound: false)
            if tfd < 0 {
                TunnelLog.add("UDP 控制连接失败 err=\(lastConnectErr)")
                return false
            }
            setTimeout(tfd, 10)
            let needAuth = !upstreamUser.isEmpty
            var hello: [UInt8] = [0x05, needAuth ? 0x02 : 0x01]
            hello.append(needAuth ? 0x02 : 0x00)
            if writeAll(tfd, hello) == false { close(tfd); return false }
            guard let r = readExact(tfd, 2), r[0] == 0x05 else { close(tfd); return false }
            if r[1] == 0x02 {
                var ab: [UInt8] = [0x01]
                let u = Array(upstreamUser.utf8), p = Array(upstreamPass.utf8)
                ab.append(UInt8(u.count)); ab.append(contentsOf: u)
                ab.append(UInt8(p.count)); ab.append(contentsOf: p)
                if writeAll(tfd, ab) == false { close(tfd); return false }
                guard let ar = readExact(tfd, 2), ar[1] == 0x00 else { close(tfd); return false }
            } else if r[1] != 0x00 {
                close(tfd); return false
            }
            // CMD 0x03 UDP ASSOCIATE，DST 0.0.0.0:0
            let req: [UInt8] = [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
            if writeAll(tfd, req) == false { close(tfd); return false }
            guard let h = readExact(tfd, 4) else { close(tfd); return false }
            if h[0] != 0x05 || h[1] != 0x00 {
                TunnelLog.add("UDP ASSOCIATE 被拒 code=\(h[1])")
                close(tfd)
                return false
            }
            var bnd = sockaddr_in()
            bnd.sin_family = sa_family_t(AF_INET)
            switch h[3] {
            case 0x01:
                guard let b = readExact(tfd, 6) else { close(tfd); return false }
                bnd.sin_addr.s_addr = UInt32(b[0]) | (UInt32(b[1]) << 8)
                    | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
                bnd.sin_port = (UInt16(b[4]) << 8 | UInt16(b[5])).bigEndian
            case 0x03:
                guard let l = readExact(tfd, 1), let d = readExact(tfd, Int(l[0])),
                      let pb = readExact(tfd, 2) else { close(tfd); return false }
                let name = String(decoding: d, as: UTF8.self)
                var resolved = in_addr()
                if inet_pton(AF_INET, name, &resolved) == 1 { bnd.sin_addr = resolved }
                bnd.sin_port = (UInt16(pb[0]) << 8 | UInt16(pb[1])).bigEndian
            default:
                close(tfd)
                return false
            }
            // 有的服务器回 0.0.0.0:0，表示"发到我这个 socks 端口就行"
            if bnd.sin_addr.s_addr == 0 { _ = inet_pton(AF_INET, upstreamHost, &bnd.sin_addr) }
            if bnd.sin_port == 0 { bnd.sin_port = upstreamPort.bigEndian }
            proxyFD = tfd
            proxySrv = bnd
            proxyReady = true
            TunnelLog.add("UDP 中继就绪 \(upstreamHost):\(upstreamPort)")
            return true
        }

        var buf = [UInt8](repeating: 0, count: 65535)
        while true {
            var pfds = [pollfd(fd: client, events: Int16(POLLIN), revents: 0),
                        pollfd(fd: ufd, events: Int16(POLLIN), revents: 0),
                        pollfd(fd: ufdProxy, events: Int16(POLLIN), revents: 0)]
            let pr = pfds.withUnsafeMutableBufferPointer { bp -> Int32 in
                poll(bp.baseAddress, 3, 2000)
            }
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            if pr == 0 { continue }

            // 客户端那边断了就收摊
            if (pfds[0].revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR))) != 0 {
                var one: UInt8 = 0
                let r = recv(client, &one, 1, 0)
                if r <= 0 { break }
            }

            // 服务器回的 UDP（带 socks5 UDP 头）
            if (pfds[2].revents & Int16(POLLIN)) != 0 {
                var src = sockaddr_in()
                var slen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { p -> Int in
                    withUnsafeMutablePointer(to: &src) { sp in
                        sp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            recvfrom(ufdProxy, p.baseAddress, p.count, 0, sa, &slen)
                        }
                    }
                }
                if n > 10 {
                    let data = Array(buf[0..<n])
                    if data[0] == 0x00 && data[1] == 0x00 && data[2] == 0x00 {
                        var payload: [UInt8]? = nil
                        var sip: [UInt8] = [0, 0, 0, 0]
                        var sp: UInt16 = 0
                        if data[3] == 0x01, data.count > 10 {
                            sip = [data[4], data[5], data[6], data[7]]
                            sp = UInt16(data[8]) << 8 | UInt16(data[9])
                            payload = Array(data[10...])
                        } else if data[3] == 0x03, data.count > 5 {
                            let l = Int(data[4])
                            if data.count > 5 + l + 2 {
                                var resolved = in_addr()
                                let name = String(decoding: data[5..<(5 + l)], as: UTF8.self)
                                if inet_pton(AF_INET, name, &resolved) == 1 {
                                    sip = [UInt8(resolved.s_addr & 0xff), UInt8((resolved.s_addr >> 8) & 0xff),
                                           UInt8((resolved.s_addr >> 16) & 0xff), UInt8((resolved.s_addr >> 24) & 0xff)]
                                }
                                sp = UInt16(data[5 + l]) << 8 | UInt16(data[6 + l])
                                payload = Array(data[(7 + l)...])
                            }
                        }
                        if let body = payload, let cu = clientUDP {
                            var out: [UInt8] = [0x00, 0x00, 0x00, 0x01]
                            out.append(contentsOf: sip)
                            out.append(UInt8(sp >> 8)); out.append(UInt8(sp & 0xff))
                            out.append(contentsOf: body)
                            var cu2 = cu
                            _ = withUnsafePointer(to: &cu2) { p in
                                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                    out.withUnsafeBytes { raw in
                                        sendto(ufd, raw.baseAddress, out.count, 0, sa,
                                               socklen_t(MemoryLayout<sockaddr_in>.size))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // hev 发来的（或直连目标回来的）
            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                var src = sockaddr_in()
                var slen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { p -> Int in
                    withUnsafeMutablePointer(to: &src) { sp in
                        sp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            recvfrom(ufd, p.baseAddress, p.count, 0, sa, &slen)
                        }
                    }
                }
                if n > 0 {
                    let data = Array(buf[0..<n])
                    if data.count > 8 && data[0] == 0x00 && data[1] == 0x00 && data[2] == 0x00 {
                        // 本地客户端来的：带 socks5 UDP 头（00 00 00 ATYP ...）
                        clientUDP = src
                        if data[3] == 0x01, data.count >= 10 {
                            let ipBytes = [data[4], data[5], data[6], data[7]]
                            let port = UInt16(data[8]) << 8 | UInt16(data[9])
                            let payload = Array(data[10...])
                            var dst = sockaddr_in()
                            dst.sin_family = sa_family_t(AF_INET)
                            dst.sin_addr.s_addr = UInt32(ipBytes[0]) | (UInt32(ipBytes[1]) << 8)
                                | (UInt32(ipBytes[2]) << 16) | (UInt32(ipBytes[3]) << 24)
                            dst.sin_port = port.bigEndian

                            let needProxy = proxyPorts.contains(port)
                            if needProxy && proxyReady {
                                // 裹上 socks5 UDP 头发给服务器
                                var pkt: [UInt8] = [0x00, 0x00, 0x00, 0x01]
                                pkt.append(contentsOf: ipBytes)
                                pkt.append(UInt8(port >> 8)); pkt.append(UInt8(port & 0xff))
                                pkt.append(contentsOf: payload)
                                var srv = proxySrv
                                _ = withUnsafePointer(to: &srv) { p in
                                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                        pkt.withUnsafeBytes { raw in
                                            sendto(ufdProxy, raw.baseAddress, pkt.count, 0, sa,
                                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                                        }
                                    }
                                }
                            } else if needProxy && !proxyReady && openProxy() {
                                // 刚建好中继，这包先丢，下一包就走服务器
                            } else {
                                // 规则外，或者服务器不支持 UDP：按直连发
                                _ = withUnsafePointer(to: &dst) { p in
                                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                        payload.withUnsafeBytes { raw in
                                            sendto(ufd, raw.baseAddress, payload.count, 0, sa,
                                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                                        }
                                    }
                                }
                            }
                        }
                        continue
                    }

                    // 直连目标回来的：包一层 socks5 UDP 头回给客户端
                    guard let cu = clientUDP else { continue }
                    var out: [UInt8] = [0x00, 0x00, 0x00, 0x01]
                    let ip = src.sin_addr.s_addr
                    out.append(UInt8(ip & 0xff)); out.append(UInt8((ip >> 8) & 0xff))
                    out.append(UInt8((ip >> 16) & 0xff)); out.append(UInt8((ip >> 24) & 0xff))
                    let sp = UInt16(bigEndian: src.sin_port)
                    out.append(UInt8(sp >> 8)); out.append(UInt8(sp & 0xff))
                    out.append(contentsOf: data)
                    var cu2 = cu
                    _ = withUnsafePointer(to: &cu2) { p in
                        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            out.withUnsafeBytes { raw in
                                sendto(ufd, raw.baseAddress, out.count, 0, sa,
                                       socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }
        if proxyFD >= 0 { close(proxyFD) }
        close(ufd)
        close(ufdLocal)
        close(ufdProxy)
    }
    // MARK: - 读写工具

    private func setTimeout(_ fd: Int32, _ seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
        if count == 0 { return [] }
        var out = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let r = recv(fd, &out[got], count - got, 0)
            if r <= 0 { return nil }
            got += r
        }
        return out
    }

    private func writeAll(_ fd: Int32, _ data: [UInt8]) -> Bool {
        if data.isEmpty { return true }
        var sent = 0
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let base = raw.baseAddress!
            while sent < data.count {
                let r = send(fd, base + sent, data.count - sent, 0)
                if r <= 0 { return false }
                sent += r
            }
            return true
        }
    }
}

