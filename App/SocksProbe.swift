import Foundation
import Darwin

/// 在 App 侧直接跟服务器做一次 SOCKS5 握手，用来验证「账号密码对不对、服务器通不通」。
/// 和隧道里跑的是同一套协议，只是目标固定成 www.ifeng.com:443。
enum SocksProbe {

    struct Result {
        let ok: Bool
        let detail: String
    }

    static func run(host: String, port: UInt16, user: String, pass: String, timeout: Int32 = 6) -> Result {
        let ip = resolves(host)
        guard !ip.isEmpty else { return Result(ok: false, detail: "服务器地址解析不了") }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return Result(ok: false, detail: "建 socket 失败") }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))

        // 非阻塞 connect + 超时（阻塞 connect 在手机网络差时会挂很久）
        let fl = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, ip, &addr.sin_addr) != 1 { return Result(ok: false, detail: "服务器地址无效") }

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS { return Result(ok: false, detail: "连不上服务器（errno \(errno)）") }
            var wfds = fd_set()
            fdZero(&wfds); fdSet(fd, &wfds)
            var wt = timeval(tv_sec: Int(timeout), tv_usec: 0)
            let sel = select(fd + 1, nil, &wfds, nil, &wt)
            if sel <= 0 { return Result(ok: false, detail: "连接服务器超时") }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            if soErr != 0 { return Result(ok: false, detail: "连不上服务器（errno \(soErr)）") }
        }
        _ = fcntl(fd, F_SETFL, fl)

        var ub = Array(user.utf8), pb = Array(pass.utf8)
        let hasAuth = !ub.isEmpty
        if ub.count > 255 { ub = Array(ub.prefix(255)) }
        if pb.count > 255 { pb = Array(pb.prefix(255)) }

        // 有账号时只认「用户名密码」这一种方式：服务器不能退化成无认证，防止密码错也判成功
        var methods: [UInt8] = hasAuth ? [0x02] : [0x00]
        if !writeAll(fd, [0x05, UInt8(methods.count)] + methods) { return Result(ok: false, detail: "握手发送失败") }

        var rep = [UInt8](repeating: 0, count: 2)
        if !readExact(fd, &rep, 2) { return Result(ok: false, detail: "服务器没回应（可能端口被拦）") }
        if rep[0] != 0x05 { return Result(ok: false, detail: "对面不是 SOCKS5 服务") }

        if rep[1] == 0x02 {
            if ub.isEmpty { return Result(ok: false, detail: "服务器要求账号密码，但没填") }
            let auth: [UInt8] = [0x01, UInt8(ub.count)] + ub + [UInt8(pb.count)] + pb
            if !writeAll(fd, auth) { return Result(ok: false, detail: "账号密码发送失败") }
            var ar = [UInt8](repeating: 0, count: 2)
            if !readExact(fd, &ar, 2) { return Result(ok: false, detail: "服务器没回认证结果") }
            if ar[1] != 0x00 { return Result(ok: false, detail: "账号或密码不对") }
        } else if rep[1] == 0xFF {
            return Result(ok: false, detail: "服务器不接受当前认证方式")
        } else if rep[1] != 0x00 {
            return Result(ok: false, detail: "服务器要求未知认证（0x\(String(rep[1], radix: 16))）")
        }

        let domain = Array("www.ifeng.com".utf8)
        var req: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(domain.count)] + domain + [0x00, 0x50]
        req[0] = 0x05
        if !writeAll(fd, req) { return Result(ok: false, detail: "请求发送失败") }

        var head = [UInt8](repeating: 0, count: 4)
        if !readExact(fd, &head, 4) { return Result(ok: false, detail: "服务器没回请求结果") }
        if head[1] != 0x00 {
            return Result(ok: false, detail: "服务器拒绝转发（code \(head[1])）")
        }
        var rest = 0
        switch head[3] {
        case 0x01: rest = 6
        case 0x04: rest = 18
        case 0x03:
            var l = [UInt8](repeating: 0, count: 1)
            if !readExact(fd, &l, 1) { return Result(ok: false, detail: "响应不完整") }
            rest = Int(l[0]) + 2
        default: rest = 0
        }
        if rest > 0 {
            var junk = [UInt8](repeating: 0, count: rest)
            if !readExact(fd, &junk, rest) { return Result(ok: false, detail: "响应不完整") }
        }

        // 认证 + 建链都过了，再真发一次 HTTP 请求：能回数据才算线路百分百通（不改判定的主结论）
        let http = Array("HEAD / HTTP/1.0\r\nHost: www.ifeng.com\r\nUser-Agent: probe\r\nConnection: close\r\n\r\n".utf8)
        if writeAll(fd, http) {
            var tv2 = timeval(tv_sec: 6, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv2, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 256)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base, 256, 0)
            }
            if n > 0 {
                let reply = String(bytes: buf.prefix(n), encoding: .utf8) ?? ""
                if reply.hasPrefix("HTTP/") {
                    return Result(ok: true, detail: "账号密码正确，线路已通（服务器已回数据）")
                }
            }
        }
        return Result(ok: true, detail: "账号密码正确（出口没回数据，可能被限速，连接后用起来看）")
    }

    // MARK: - 小工具

    private static func resolves(_ host: String) -> String {
        var addr = in_addr()
        if inet_pton(AF_INET, host, &addr) == 1 { return host }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return "" }
        defer { freeaddrinfo(first) }
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let p = cur {
            if p.pointee.ai_family == AF_INET, let sa = p.pointee.ai_addr {
                var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    return String(cString: buf)
                }
            }
            cur = p.pointee.ai_next
        }
        return ""
    }

    private static func fdZero(_ set: inout fd_set) {
        withUnsafeMutablePointer(to: &set) { p in
            memset(p, 0, MemoryLayout<fd_set>.size)
        }
    }

    private static func fdSet(_ fd: Int32, _ set: inout fd_set) {
        let n = Int(fd) / 32
        let bit = Int32(1) << (Int(fd) % 32)
        withUnsafeMutablePointer(to: &set) { p in
            p.withMemoryRebound(to: Int32.self, capacity: 32) { q in
                q[n] |= bit
            }
        }
    }

    private static func writeAll(_ fd: Int32, _ buf: [UInt8]) -> Bool {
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

    private static func readExact(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: got), count - got, 0)
            }
            if n <= 0 {
                if errno == EINTR { continue }
                return false
            }
            got += n
        }
        return true
    }
}
