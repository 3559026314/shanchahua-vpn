#if !NOINJECT
import Foundation
import Darwin

/// 直接问 MobileContainerManager 要容器路径 / 沙箱扩展（3105/3106 的 mcm_bridge 同款）。
/// 好处：不用扫目录、不靠 LSApplicationProxy，bundle id 一查就能拿到真实路径。
///   class 2 = 应用数据容器，set_identifiers(bundle id)，part 0，flags 0x100000000
///   container_object_get_path / container_object_sandbox_extension_activate
enum MCM2 {

    private typealias Create  = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetU64  = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Void
    private typealias SetObj  = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    private typealias GetPtr  = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias GetCStr = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?
    private typealias Free1   = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias GetI32  = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias Act     = @convention(c) (UnsafeMutableRawPointer?, Bool) -> Bool
    private typealias GetTok  = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias XStr    = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
    private typealias Consume = @convention(c) (UnsafePointer<CChar>?) -> Int64
    private typealias Iterate = @convention(c) (UnsafeMutableRawPointer?, @convention(block) (UnsafeMutableRawPointer?) -> Bool) -> Bool

    private struct S {
        let create: Create
        let setClass: SetU64
        let setIDs: SetObj
        let setFlags: SetU64
        let setPart: SetU64?
        let getOne: GetPtr
        let getErr: GetPtr?
        let qFree: Free1
        let getPath: GetCStr
        let copyTok: GetTok?
        let activate: Act?
        let objFree: Free1?
        let errPosix: GetI32?
        let errMsg: GetCStr?
        let iterate: Iterate?
        let xstr: XStr
        let consume: Consume?
    }

    private static let api: S? = {
        guard let h = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL) else {
            return nil
        }
        func f<T>(_ n: String, _ t: T.Type) -> T? {
            guard let p = dlsym(h, n) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let create = f("container_query_create", Create.self),
              let setClass = f("container_query_set_class", SetU64.self),
              let setIDs = f("container_query_set_identifiers", SetObj.self),
              let setFlags = f("container_query_operation_set_flags", SetU64.self),
              let getOne = f("container_query_get_single_result", GetPtr.self),
              let qFree = f("container_query_free", Free1.self),
              let getPath = f("container_object_get_path", GetCStr.self),
              let xpcLib = dlopen("/usr/lib/system/libxpc.dylib", RTLD_NOW),
              let xp = dlsym(xpcLib, "xpc_string_create")
        else { return nil }

        var consumeFn: Consume? = nil
        if let c = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_extension_consume") {
            consumeFn = unsafeBitCast(c, to: Consume.self)
        }

        return S(create: create,
                 setClass: setClass,
                 setIDs: setIDs,
                 setFlags: setFlags,
                 setPart: f("container_query_operation_set_part", SetU64.self),
                 getOne: getOne,
                 getErr: f("container_query_get_last_error", GetPtr.self),
                 qFree: qFree,
                 getPath: getPath,
                 copyTok: f("container_copy_sandbox_token", GetTok.self),
                 activate: f("container_object_sandbox_extension_activate", Act.self),
                 objFree: f("container_object_free", Free1.self),
                 errPosix: f("container_error_get_posix_errno", GetI32.self),
                 errMsg: f("container_error_get_message", GetCStr.self),
                 iterate: f("container_query_iterate_results_sync", Iterate.self),
                 xstr: unsafeBitCast(xp, to: XStr.self),
                 consume: consumeFn)
    }()

    static var available: Bool { api != nil }

    /// 错误详情："posix=1 Operation not permitted"
    private static func errText(_ s: S, _ q: UnsafeMutableRawPointer?) -> String {
        guard let getErr = s.getErr, let e = getErr(q) else { return "无错误对象" }
        let code = s.errPosix?(e) ?? 0
        let msg = s.errMsg?(e).map { String(cString: $0) } ?? ""
        return "posix=\(code) \(code > 0 ? String(cString: strerror(code)) : "") \(msg)"
    }

    /// 查应用数据容器路径
    static func containerPath(bundleID: String) -> (String?, String) {
        guard let s = api else { return (nil, "MCM 符号缺失") }
        guard let q = s.create() else { return (nil, "query create 失败") }
        defer { s.qFree(q) }

        s.setClass(q, 2)
        if let ids = bundleID.withCString({ s.xstr($0) }) { s.setIDs(q, ids) }
        s.setFlags(q, 0x100000000)
        s.setPart?(q, 0)

        guard let r = s.getOne(q) else { return (nil, "查询被拒 \(errText(s, q))") }
        guard let p = s.getPath(r).map({ String(cString: $0) }) else {
            return (nil, "无路径")
        }
        let path = p.hasPrefix("/var") ? "/private" + p : p
        return (path, "ok")
    }

    /// 直接激活容器对象的沙箱扩展（比 consume token 更短的一条链）
    static func activate(bundleID: String) -> (Bool, String) {
        guard let s = api else { return (false, "MCM 符号缺失") }
        guard let q = s.create() else { return (false, "query create 失败") }
        defer { s.qFree(q) }

        s.setClass(q, 2)
        if let ids = bundleID.withCString({ s.xstr($0) }) { s.setIDs(q, ids) }
        s.setFlags(q, 0x100000000)
        s.setPart?(q, 0)

        guard let r = s.getOne(q) else { return (false, "查询被拒 \(errText(s, q))") }

        if let act = s.activate, act(r, true) {
            s.objFree?(r)
            return (true, "activate ok")
        }
        if let tokFn = s.copyTok, let con = s.consume, let tok = tokFn(r) {
            let h = con(UnsafePointer<CChar>(tok))
            free(tok)
            s.objFree?(r)
            return (h >= 0, "consume handle=\(h)")
        }
        s.objFree?(r)
        return (false, "对象无法激活")
    }

    /// 列出某个 class 的 identifier 数量（诊断用）
    static func count(class cls: UInt64) -> (Int, String) {
        guard let s = api, let it = s.iterate else { return (-1, "无 iterate") }
        guard let q = s.create() else { return (-1, "query create 失败") }
        defer { s.qFree(q) }
        s.setClass(q, cls)
        s.setFlags(q, 0x100000000)
        var n = 0
        let ok = it(q, { _ in n += 1; return n < 5000 })
        return (n, ok ? "ok" : errText(s, q))
    }
}
#endif
