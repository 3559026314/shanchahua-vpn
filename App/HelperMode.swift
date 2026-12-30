#if !NOINJECT
import Foundation
import Darwin

/// 子进程模式：私有容器 API 一旦参数/权限不对会被系统直接 SIGKILL，
/// 所以把「取 sandbox token + 跨容器写」整段放到子进程里跑，主 App 不会被带走。
enum HelperMode {

    static let flag = "--scw-helper"

    /// App 启动最早期调用，命中就直接在子进程里干完活退出（posix_spawn 路线用）
    static func runIfNeeded() {
        let a = CommandLine.arguments
        guard a.count >= 4, a[1] == flag else { return }
        exit(dispatch(op: a[2], bundle: a[3], root: a[4], preset: a.count >= 6 ? a[5] : ""))
    }

    private static func dispatch(op: String, bundle: String, root: String, preset: String) -> Int32 {
        switch op {
        case "inject": return Injector.shared.helperInject(bundle: bundle, root: root, preset: preset)
        case "clear":  return Injector.shared.helperClear(bundle: bundle, root: root)
        case "revert": return Injector.shared.helperRevert(bundle: bundle, root: root)
        default:       return 91
        }
    }

    /// args = [flag, op, bundle, root, (preset)]；先用 fork，不行再试 posix_spawn
    static func spawn(_ args: [String]) -> (code: Int32, signal: Int32, spawnErr: Int32) {
        guard args.count >= 4 else { return (-1, 0, EINVAL) }
        let op = args[1], bundle = args[2], root = args[3]
        let preset = args.count >= 5 ? args[4] : ""

        // ① fork：最省事，子进程直接继承签名和权限（Swift 把 fork 标了 unavailable，走 dlsym 取）
        let pid = mfork()
        if pid == 0 {
            _exit(dispatch(op: op, bundle: bundle, root: root, preset: preset))
        }
        if pid > 0 {
            return waitChild(pid)
        }
        let forkErr = errno

        // ② fork 被拒就退到 posix_spawn 再拉一次自己
        guard let exe = Bundle.main.executablePath else { return (-1, 0, ENOENT) }
        var spid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = []
        argv.append(strdup(exe))
        for a in [flag, op, bundle, root, preset] { argv.append(strdup(a)) }
        argv.append(nil)

        var env: [UnsafeMutablePointer<CChar>?] = []
        env.append(strdup("HOME=/var/mobile"))
        env.append(strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        env.append(nil)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        let r = posix_spawn(&spid, exe, nil, &attr, &argv, &env)
        posix_spawnattr_destroy(&attr)
        for p in argv { free(p) }
        for p in env { free(p) }
        if r != 0 { return (-1, 0, forkErr != 0 ? forkErr : r) }
        return waitChild(spid)
    }

    private static func mfork() -> pid_t {
        let h = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW)
        guard let p = dlsym(h, "fork") else { return -1 }
        typealias Fork = @convention(c) () -> pid_t
        return unsafeBitCast(p, to: Fork.self)()
    }

    private static func waitChild(_ pid: pid_t) -> (code: Int32, signal: Int32, spawnErr: Int32) {
        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(240)
        while true {
            let w = waitpid(pid, &status, WNOHANG)
            if w == pid { break }
            if w == -1 { return (-1, 0, errno) }
            if Date() > deadline {
                kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
                return (0, SIGKILL, 0)
            }
            usleep(100_000)
        }
        let sig = status & 0x7f
        if sig == 0 { return ((status >> 8) & 0xff, 0, 0) }
        return (0, sig, 0)
    }
}
#endif
