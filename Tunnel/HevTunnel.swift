import Foundation
import Darwin
import HevSocks5Tunnel

/// 直接调用 hev-socks5-tunnel（lwIP 全量接管）的极薄封装。
///
/// 只做三件事：拿到 NetworkExtension 已经建好的 utun fd、把 yaml 配置丢给引擎、
/// 需要时让它退出。不用 SPM，静态库随供应商 xcframework 一起链接进 appex。
enum HevTunnel {

    /// Darwin 的 CTLIOCGINFO（_IOWR('N', 3, struct ctl_info)），Swift 里没有导入，这里写死。
    private static let ctliocginfo: UInt = 0xC064_4E03

    /// 遍历 fd 找 NE 的 utun 控制 socket，拿到的 fd 就可以直接给 hev 读写。
    private static func tunnelFileDescriptor() -> Int32? {
        var ctlInfo = ctl_info()
        withUnsafeMutablePointer(to: &ctlInfo.ctl_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) {
                _ = strcpy($0, "com.apple.net.utun_control")
            }
        }
        for fd: Int32 in 0...1024 {
            var addr = sockaddr_ctl()
            var ret: Int32 = -1
            var len = socklen_t(MemoryLayout.size(ofValue: addr))
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    ret = getpeername(fd, $0, &len)
                }
            }
            if ret != 0 || addr.sc_family != 32 {
                continue
            }
            if ctlInfo.ctl_id == 0 {
                ret = ioctl(fd, ctliocginfo, &ctlInfo)
                if ret != 0 {
                    continue
                }
            }
            if addr.sc_id == ctlInfo.ctl_id {
                return fd
            }
        }
        return nil
    }

    /// 诊断用：直接探测当前能否找到 utun fd
    static func findFD() -> Int32 {
        return tunnelFileDescriptor() ?? -1
    }

    /// 最近一次找到的 utun fd（-1 = 没找到），供诊断用
    static private(set) var lastFD: Int32 = -1

    /// 阻塞运行，直到 quit() 或出错。返回 0 表示正常跑完。
    static func run(config: String) -> Int32 {
        guard let fd = tunnelFileDescriptor() else {
            lastFD = -1
            return -1
        }
        lastFD = fd
        var bytes = Array(config.utf8)
        bytes.append(0)
        let code = bytes.withUnsafeBufferPointer { (buf: UnsafeBufferPointer<UInt8>) -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return hev_socks5_tunnel_main_from_str(base, UInt32(bytes.count - 1), fd)
        }
        return code
    }

    static func quit() {
        hev_socks5_tunnel_quit()
    }

    static var stats: (upPackets: Int, upBytes: Int, downPackets: Int, downBytes: Int) {
        var tp: size_t = 0
        var tb: size_t = 0
        var rp: size_t = 0
        var rb: size_t = 0
        hev_socks5_tunnel_stats(&tp, &tb, &rp, &rb)
        return (Int(tp), Int(tb), Int(rp), Int(rb))
    }
}
