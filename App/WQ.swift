#if !NOINJECT
import Foundation
import Darwin

/// 跨容器取沙箱扩展。两条路都要求签名里有 App Group：
///   ① bad_query（3105/3106 用的就是这条）：container_query + part_domain 相对路径
///   ② worse_query：把 group 的 Library/Caches 换成指向目标的符号链接
/// 符号签名：
///   container_query_create / set_class(q,7) / set_group_identifiers(q, group)
///   operation_set_part(q,3) / operation_set_part_domain(q, "../../../..…"+target)  ← 单参 char*
///   operation_set_flags(q,0x8000000000) / get_single_result(q) → copy_sandbox_token → consume
enum WQ {

    static let groupID = "group.com.heitaoA.vpn"

    static let flagMain: UInt64 = 0x0000008000000000
    static let flagAlt: UInt64  = 0x0000000800000000

    static var lastNote = ""

    private typealias Create   = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetU64   = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Void
    private typealias SetObj   = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    private typealias SetStr   = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    private typealias GetOne   = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias GetTok   = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias Free1    = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias XStr     = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
    private typealias Consume  = @convention(c) (UnsafePointer<CChar>?) -> Int64

    private struct Syms {
        let create: Create
        let setClass: SetU64
        let setGroups: SetObj
        let setPart: SetU64
        let setPartDomain: SetStr
        let setFlags: SetU64
        let getOne: GetOne
        let free: Free1
        let getTok: GetTok
        let consume: Consume
        let xstr: XStr
    }

    private static func load() -> Syms? {
        guard let mgr = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL) else {
            return nil
        }
        func sym<T>(_ name: String, _ t: T.Type) -> T? {
            guard let p = dlsym(mgr, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let create = sym("container_query_create", Create.self),
              let setClass = sym("container_query_set_class", SetU64.self),
              let setGroups = sym("container_query_set_group_identifiers", SetObj.self),
              let setPart = sym("container_query_operation_set_part", SetU64.self),
              let setPartDomain = sym("container_query_operation_set_part_domain", SetStr.self),
              let setFlags = sym("container_query_operation_set_flags", SetU64.self),
              let getOne = sym("container_query_get_single_result", GetOne.self),
              let qFree = sym("container_query_free", Free1.self),
              let getTok = sym("container_copy_sandbox_token", GetTok.self),
              let xpcLib = dlopen("/usr/lib/system/libxpc.dylib", RTLD_NOW),
              let xp = dlsym(xpcLib, "xpc_string_create"),
              let con = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_extension_consume")
        else { return nil }

        return Syms(create: create, setClass: setClass, setGroups: setGroups,
                    setPart: setPart, setPartDomain: setPartDomain, setFlags: setFlags,
                    getOne: getOne, free: qFree, getTok: getTok,
                    consume: unsafeBitCast(con, to: Consume.self),
                    xstr: unsafeBitCast(xp, to: XStr.self))
    }

    static var groupPath: String? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?.path
    }

    /// ① bad_query：拿 group 的 Library/Caches(part 3) 当跳板，part_domain 给相对路径
    private static func badQuery(_ target: String, group: String, flags: UInt64) -> Int64 {
        guard let s = load() else { lastNote = "MCM 符号缺失"; return -2 }
        guard let q = s.create() else { lastNote = "create 失败"; return -3 }

        s.setClass(q, 7)
        if let ids = group.withCString({ s.xstr($0) }) { s.setGroups(q, ids) }
        s.setPart(q, 3)

        let dots = String(repeating: "../", count: 9)
        (dots + target).withCString { s.setPartDomain(q, $0) }
        s.setFlags(q, flags)

        guard let r = s.getOne(q) else {
            s.free(q)
            lastNote = "查询无结果"
            return -5
        }
        guard let tok = s.getTok(r) else {
            s.free(q)
            lastNote = "没给 token"
            return -6
        }
        let h = s.consume(UnsafePointer<CChar>(tok))
        free(tok)
        s.free(q)
        lastNote = "handle=\(h)"
        return h
    }

    /// ② worse_query：符号链接换 token
    private static func symlinkQuery(_ target: String, group: String, flags: UInt64) -> Int64 {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return -1
        }
        guard let s = load() else { return -2 }
        let fm = FileManager.default
        let caches = root.appendingPathComponent("Library/Caches").path

        guard let q = s.create() else { return -3 }
        s.setClass(q, 7)
        if let ids = group.withCString({ s.xstr($0) }) { s.setGroups(q, ids) }
        s.setPart(q, 3)
        s.setFlags(q, flags)

        try? fm.removeItem(atPath: caches)
        try? fm.createDirectory(atPath: (caches as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true)
        do { try fm.createSymbolicLink(atPath: caches, withDestinationPath: target) }
        catch { s.free(q); return -4 }

        func restore() {
            try? fm.removeItem(atPath: caches)
            try? fm.createDirectory(atPath: caches, withIntermediateDirectories: false)
        }
        guard let r = s.getOne(q) else { restore(); s.free(q); return -5 }
        guard let tok = s.getTok(r) else { restore(); s.free(q); return -6 }
        let h = s.consume(UnsafePointer<CChar>(tok))
        free(tok)
        restore()
        s.free(q)
        return h
    }

    /// 给这些路径各申请一次，任意一个成功即可
    @discardableResult
    static func unlock(paths: [String]) -> Bool {
        guard groupPath != nil else {
            lastNote = "签名没有 App Group"
            MCM.log("WQ FAIL no-group")
            return false
        }
        MCM.log("WQ group=\(groupID)")
        for p in paths {
            for flags in [flagMain, flagAlt] {
                let h = badQuery(p, group: groupID, flags: flags)
                MCM.log("WQ badq …\(p.suffix(26)) flags=\(flags) -> \(h) \(lastNote)")
                if h >= 0 { return true }
            }
            for flags in [flagMain, flagAlt] {
                let h = symlinkQuery(p, group: groupID, flags: flags)
                MCM.log("WQ link …\(p.suffix(26)) flags=\(flags) -> \(h)")
                if h >= 0 { return true }
            }
        }
        return false
    }
}
#endif
