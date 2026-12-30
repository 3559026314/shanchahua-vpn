#if !NOINJECT
import Foundation
import Darwin

/// 把内置 pak / 存档写进目标游戏的数据容器（跨容器注入）。
///
/// 依赖签名里的这组权限（App.entitlements）：
///   com.apple.private.security.storage.AppDataContainers
///   com.apple.private.MobileContainerManager.allowed
///   com.apple.security.exception.files.absolute-path.read-write = "/"
/// 定位容器走两条链：LSApplicationProxy → 扫描容器目录比对 MCMMetadataIdentifier。
final class Injector {

    static let shared = Injector()

    // MARK: - 目标与预置

    enum Target: String {
        case pubg  = "com.tencent.tmgp.pubgmhd"   // 和平精英
        case dfm   = "com.tencent.tmgp.dfm"       // 三角洲行动
        case codev = "com.tencent.tmgp.codev"     // 穿越火线枪战王者
    }

    struct Preset: Identifiable {
        let id: String
        let name: String
        let detail: String
        let target: Target
        let files: [(bundle: String, rel: String)]
    }

    /// 只保留和平精英的三套（绿 / 黄紫 / 打击范围）
    static let presets: [Preset] = [
        Preset(id: "green",
               name: "全显单内透（绿）",
               detail: "16290 + 16370 · 100.7 MB",
               target: .pubg,
               files: [
                ("green_16290.pak", "Documents/ShadowTrackerExtra/Saved/Paks/game_patch_1.39.13.16290.pak"),
                ("green_16370.pak", "Documents/ShadowTrackerExtra/Saved/Paks/game_patch_1.39.13.16370.pak")
               ]),
        Preset(id: "purple",
               name: "全显掩体内透 + 微广角（黄紫）",
               detail: "16290 + 16370 · 100.7 MB",
               target: .pubg,
               files: [
                ("purple_16290.pak", "Documents/ShadowTrackerExtra/Saved/Paks/game_patch_1.39.13.16290.pak"),
                ("purple_16370.pak", "Documents/ShadowTrackerExtra/Saved/Paks/game_patch_1.39.13.16370.pak")
               ]),
        Preset(id: "active",
               name: "人物打击范围",
               detail: "SaveGames 存档 · 7 KB",
               target: .pubg,
               files: [
                ("active_Active.sav", "Documents/ShadowTrackerExtra/Saved/SaveGames/Active.sav"),
                ("active_Cached.sav", "Documents/ShadowTrackerExtra/Saved/SaveGames/Cached.sav")
               ]),
        Preset(id: "fresh",
               name: "全新内透（16390）",
               detail: "game_patch_1.39.13.16390 · 137 MB",
               target: .pubg,
               files: [
                ("fresh_16390.pak", "Documents/ShadowTrackerExtra/Saved/Paks/game_patch_1.39.13.16390.pak")
               ])
    ]

    /// 注入会用到的 pak 文件名（还原时全删）
    private static let injectedPakNames = [
        "game_patch_1.39.13.16290.pak",
        "game_patch_1.39.13.16370.pak",
        "game_patch_1.39.13.16311.pak",
        "map_mode_common_1.39.13.16220.pak"
    ]

    private let fm = FileManager.default

    // MARK: - 容器定位

    /// 目标 App 的数据容器根：/var/mobile/Containers/Data/Application/<UUID>
    func containerPath(for bundleID: String) -> String? {
        // 链 0：直接问 MCM 要路径（不用扫目录，最可靠）
        let (mcmPath, note) = MCM2.containerPath(bundleID: bundleID)
        lastLocateNote = "mcm: \(note)"
        if let p = mcmPath, validContainer(p) { return canonical(p) }

        if let p = proxyContainer(bundleID), validContainer(p) { return canonical(p) }
        ensureContainerBaseAccess()
        if let p = scanContainer(bundleID) { return canonical(p) }
        return nil
    }

    /// 上一次找容器的过程记录，失败时给用户看
    private(set) var lastLocateNote = ""

    /// 链 1：LSApplicationProxy.dataContainerURL
    private func proxyContainer(_ bundleID: String) -> String? {
        guard let cls: AnyObject = NSClassFromString("LSApplicationProxy") else { return nil }
        let sel = NSSelectorFromString("applicationProxyForIdentifier:")
        guard cls.responds(to: sel) else { return nil }

        typealias MakeProxy = @convention(c) (AnyObject, Selector, NSString) -> Unmanaged<AnyObject>?
        let makeFn = unsafeBitCast(cls.method(for: sel), to: MakeProxy.self)
        guard let proxy = makeFn(cls, sel, bundleID as NSString)?.takeUnretainedValue() else { return nil }

        for key in ["dataContainerURL", "containerURL"] {
            let s = NSSelectorFromString(key)
            guard proxy.responds(to: s) else { continue }
            typealias GetURL = @convention(c) (AnyObject, Selector) -> Unmanaged<NSURL>?
            let getFn = unsafeBitCast(proxy.method(for: s), to: GetURL.self)
            if let u = getFn(proxy, s)?.takeUnretainedValue(), let path = u.path as String? {
                if fm.fileExists(atPath: path + "/Documents") { return path }
            }
        }
        return nil
    }

    /// 链 2：扫容器目录，比对每个容器里的 MCMMetadataIdentifier
    private func scanContainer(_ bundleID: String) -> String? {
        let base = "/private/var/mobile/Containers/Data/Application"
        guard let dirs = try? fm.contentsOfDirectory(atPath: base) else { return nil }
        for d in dirs {
            let root = base + "/" + d
            let meta = root + "/.com.apple.mobile_container_manager.metadata.plist"
            guard let dict = NSDictionary(contentsOfFile: meta) as? [String: Any] else { continue }
            guard (dict["MCMMetadataIdentifier"] as? String) == bundleID else { continue }
            if fm.fileExists(atPath: root + "/Documents") { return root }
        }
        return nil
    }

    /// 统一成 /private/var/... 形式：hotd0g 的路径判定只认这个前缀
    func canonical(_ p: String) -> String {
        if p == "/var" { return "/private/var" }
        if p.hasPrefix("/var/") { return "/private" + p }
        return p
    }

    /// 拿到的容器路径必须真的是 Containers/Data/Application/<UUID>
    /// （LSApplicationProxy 有时会回 /var/mobile 这类没用的路径）
    private func validContainer(_ p: String) -> Bool {
        guard p.contains("/Containers/Data/Application/") else { return false }
        let docs = canonical(p) + "/Documents"
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: docs, isDirectory: &isDir) && isDir.boolValue
    }

    /// 容器总目录都读不了就没法按 bundle id 找，先用 hotd0g 把父目录打开
    func ensureContainerBaseAccess() {
        let base = "/private/var/mobile/Containers/Data/Application"
        if let list = try? fm.contentsOfDirectory(atPath: base), !list.isEmpty { return }
        _ = HD.grant(base)
        _ = HD.grant("/private/var/mobile/Containers")
    }

    /// 一键诊断：把权限、容器、载体的实际情况全打出来
    func diagnose() -> String {
        var out: [String] = []
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        out.append("版本 \(ver)")
        out.append("签名：siri=\(Ent.siri ? "有" : "无") appGroup=\(Ent.appGroup ? "有" : "无") platform=\(Ent.platform ? "有" : "无")")
        out.append("appGroup=\((WQ.groupPath != nil) ? "有" : "无")")

        out.append("MCM 可用=\(MCM2.available ? "是" : "否")")
        let (n2, note2) = MCM2.count(class: 2)
        out.append("MCM 应用容器数=\(n2) \(note2)")
        let (p, note) = MCM2.containerPath(bundleID: Target.pubg.rawValue)
        out.append("MCM 查和平精英=\(p ?? "nil") \(note)")
        let (ok, note3) = MCM2.activate(bundleID: Target.pubg.rawValue)
        out.append("MCM 激活=\(ok) \(note3)")

        let base = "/private/var/mobile/Containers/Data/Application"
        out.append("容器目录直读=\(self.count(base))")
        _ = HD.grant(base)
        out.append("grant(base)后=\(self.count(base))")
        _ = HD.grant("/private/var/mobile/Containers")
        out.append("grant(Containers)后=\(self.count(base))")
        out.append("载体现状：")
        out.append(HD.xpcDead ? "xpc 已被系统打断（签名没有 Siri 权限），跳过探测" : HD.carrierReport)
        let names = (try? fm.contentsOfDirectory(atPath: base)) ?? []
        var hit = "没找到"
        for d in names {
            let root = base + "/" + d
            let meta = root + "/.com.apple.mobile_container_manager.metadata.plist"
            if let dict = NSDictionary(contentsOfFile: meta) as? [String: Any],
               let id = dict["MCMMetadataIdentifier"] as? String,
               id == Target.pubg.rawValue {
                hit = root
            }
        }
        out.append("和平精英容器=\(hit)")
        out.append("--- hd log ---")
        out.append(contentsOf: HD.log.split(separator: "\n").map(String.init))
        return out.joined(separator: "\n")
    }

    private func count(_ p: String) -> Int {
        (try? fm.contentsOfDirectory(atPath: p))?.count ?? -1
    }

    // MARK: - 注入

    func install(_ preset: Preset,
                 progress: ((Double) -> Void)? = nil,
                 completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let root = self.containerPath(for: preset.target.rawValue) else {
                completion(.failure(self.err("没找到游戏容器\n\(self.lastLocateNote)\nhd：\(HD.logTail(6))")))
                return
            }
            if self.probeErrno(root) != 0 {
                progress?(0.05)
            }
            var missing: [String] = []
            for f in preset.files where self.bundleURL(f.bundle) == nil { missing.append(f.bundle) }
            if !missing.isEmpty {
                completion(.failure(self.err("包里没有资源文件：\(missing.joined(separator: "、"))")))
                return
            }

            // ① 主进程能直接写就走直写
            if self.probeErrno(root) == 0 {
                if let m = self.writeFiles(preset, root: root, progress: progress) {
                    completion(.failure(self.err(m)))
                } else {
                    progress?(1.0)
                    completion(.success("已注入 \(preset.name)"))
                }
                return
            }

            // ② MCM 直接激活这个容器的沙箱扩展（3105 同款最短链）
            HD.clear()
            let (actOK, actNote) = MCM2.activate(bundleID: preset.target.rawValue)
            if actOK { NSLog("scw mcm activate %@", actNote) }
            // ③ worse_query（签名带 App Group 才可能成）
            if self.probeErrno(root) != 0, WQ.groupPath != nil {
                _ = WQ.unlock(paths: [root, root + "/Documents"])
            }
            // ④ hotd0g（不需要 App Group，但要 Siri 权限）；已判定 XPC 不可用就不再浪费你时间
            if self.probeErrno(root) != 0, !HD.xpcDead {
                _ = HD.grant(root)
                if self.probeErrno(root) != 0, !HD.xpcDead { _ = HD.grant(root + "/Documents") }
            }
            let e2 = self.probeErrno(root)
            if e2 != 0 {
                let wqTail = MCM.readLog().split(separator: "\n").suffix(3).joined(separator: " / ")
                let hdTail = HD.logTail(8)
                completion(.failure(self.err("写入被拒 errno=\(e2) \(String(cString: strerror(e2)))\n目标：\(root)\nwq：\(wqTail)\nhd：\(hdTail)")))
                return
            }
            if let m = self.writeFiles(preset, root: root, progress: progress) {
                completion(.failure(self.err(m)))
            } else {
                progress?(1.0)
                completion(.success("已注入 \(preset.name)"))
            }
        }
    }

    /// 把 preset 里的文件一个个写进去，返回 nil 表示全成功
    func writeFiles(_ preset: Preset, root: String, progress: ((Double) -> Void)? = nil) -> String? {
        var written: [String] = []
        let total = max(preset.files.count, 1)
        for (idx, f) in preset.files.enumerated() {
            progress?(Double(idx) / Double(total))
            guard let src = bundleURL(f.bundle) else { continue }
            let dst = root + "/" + f.rel
            let dir = (dst as NSString).deletingLastPathComponent
            if !fm.fileExists(atPath: dir) {
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            if mkdirp(dir) != 0 { return "建目录失败 \(dir)：\(errText(errno))" }
            let tmp = dir + "/." + (f.bundle) + ".part"
            unlink(tmp)
            let e = Injector.copyFile(src.path, tmp)
            if e != 0 { return "写入被拒 \(f.bundle)：\(errText(e))" }
            if rename(tmp, dst) != 0 { return "替换失败 \(f.bundle)：\(errText(errno))" }
            chmod(dst, 0o644)
            written.append((dst as NSString).lastPathComponent)
        }
        return nil
    }

    /// 子进程结果翻译成人话
    private func helperFailureText(_ r: (code: Int32, signal: Int32, spawnErr: Int32),
                                   bundle: String, root: String) -> String? {
        if r.spawnErr != 0 {
            return "子进程起不来：\(errText(r.spawnErr))"
        }
        if r.signal != 0 {
            // 子进程被系统杀了：说明取 token 那步被沙箱判违规
            return "取容器权限时被系统终止（signal \(r.signal)），容器：\(root)"
        }
        if r.code == 0 { return nil }
        let e = r.code
        return "写入被拒 errno=\(e) \(String(cString: strerror(e)))，容器：\(root)"
    }

    // MARK: - 子进程里跑的实现

    func helperInject(bundle: String, root: String, preset id: String) -> Int32 {
        guard let preset = Injector.presets.first(where: { $0.id == id }) else { return 92 }
        _ = WQ.unlock(paths: [root])
        let e0 = probeErrno(root)
        if e0 != 0 { return clampCode(e0) }
        for f in preset.files {
            guard let src = bundleURL(f.bundle) else { continue }
            let dst = root + "/" + f.rel
            let dir = (dst as NSString).deletingLastPathComponent
            let em = mkdirp(dir)
            if em != 0 { return clampCode(em) }
            let tmp = dir + "/." + (f.bundle) + ".part"
            unlink(tmp)
            let e = Injector.copyFile(src.path, tmp)
            if e != 0 { return clampCode(e) }
            if rename(tmp, dst) != 0 { return clampCode(errno) }
            chmod(dst, 0o644)
        }
        return 0
    }

    func helperClear(bundle: String, root: String) -> Int32 {
        _ = WQ.unlock(paths: [root])
        let p = root + "/Documents/ano_tmp"
        if !fm.fileExists(atPath: p) { return 0 }
        if removeTree(p) != 0 { return clampCode(errno) }
        return 0
    }

    func helperRevert(bundle: String, root: String) -> Int32 {
        _ = WQ.unlock(paths: [root])
        let dir = root + "/Documents/ShadowTrackerExtra/Saved/Paks"
        for n in Injector.injectedPakNames {
            let p = dir + "/" + n
            if fm.fileExists(atPath: p) { unlink(p) }
        }
        return 0
    }

    private func clampCode(_ e: Int32) -> Int32 {
        if e <= 0 || e > 120 { return 120 }
        return e
    }

    func bundleURL(_ name: String) -> URL? {
        let ns = name as NSString
        return Bundle.main.url(forResource: ns.deletingPathExtension, withExtension: ns.pathExtension)
    }

    // MARK: - 清理 / 还原

    /// 删掉目标游戏 Documents 里的 ano_tmp 文件夹
    func clearAnoTmp(completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var done: [String] = []
            var failed: [String] = []
            for t in [Target.pubg, .dfm, .codev] {
                guard let root = self.containerPath(for: t.rawValue) else { continue }
                let p = root + "/Documents/ano_tmp"
                if self.fm.fileExists(atPath: p) {
                    if self.probeErrno(root) != 0 {
                        _ = WQ.unlock(paths: [root, root + "/Documents"])
                        if self.probeErrno(root) != 0 { _ = HD.grant(root + "/Documents") }
                    }
                    if self.removeTree(p) == 0 {
                        done.append(t == .pubg ? "和平精英" : (t == .dfm ? "三角洲" : "穿越火线"))
                    } else {
                        failed.append("\(t.rawValue)：\(self.errText(errno))")
                    }
                }
            }
            if !failed.isEmpty {
                completion(.failure(self.err("部分没删掉：\(failed.joined(separator: "；"))")))
            } else if done.isEmpty {
                completion(.success("没找到 ano_tmp，已经是干净的"))
            } else {
                completion(.success("已删除 ano_tmp：\(done.joined(separator: "、"))"))
            }
        }
    }

    /// 还原：删掉注入的 pak，游戏回到官方资源
    func removeInjected(completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let root = self.containerPath(for: Target.pubg.rawValue) else {
                completion(.failure(self.err("没找到和平精英容器")))
                return
            }
            let pakDir = root + "/Documents/ShadowTrackerExtra/Saved/Paks"
            var removed: [String] = []
            if self.probeErrno(root) != 0 {
                _ = WQ.unlock(paths: [root])
                if self.probeErrno(root) != 0 { _ = HD.grant(root) }
            }
            for name in Injector.injectedPakNames {
                let p = pakDir + "/" + name
                if self.fm.fileExists(atPath: p) {
                    if unlink(p) == 0 { removed.append(name) }
                }
            }
            if removed.isEmpty {
                completion(.success("没有注入过的 pak，不用还原"))
            } else {
                completion(.success("已删除 \(removed.count) 个 pak，重启游戏即恢复官方资源"))
            }
        }
    }

    /// 往目标容器 Documents 里试写一个文件，0 表示能写
    func probeErrno(_ root: String) -> Int32 {
        let p = root + "/Documents/.scw_probe"
        let fd = open(p, O_CREAT | O_WRONLY, 0o644)
        if fd < 0 { return errno }
        let n = write(fd, "1", 1)
        close(fd)
        unlink(p)
        return n == 1 ? 0 : EIO
    }

    private func err(_ msg: String) -> NSError {
        NSError(domain: "Injector", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    func errText(_ e: Int32) -> String {
        let s = String(cString: strerror(e))
        return "errno=\(e) \(s)"
    }

    /// mkdir -p
    func mkdirp(_ dir: String) -> Int32 {
        if dir.isEmpty || dir == "/" { return 0 }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dir, isDirectory: &isDir) {
            return isDir.boolValue ? 0 : ENOTDIR
        }
        let parent = (dir as NSString).deletingLastPathComponent
        if parent != dir {
            let e = mkdirp(parent)
            if e != 0 && e != EEXIST { return e }
        }
        if mkdir(dir, 0o755) != 0 && errno != EEXIST { return errno }
        return 0
    }

    /// rm -rf
    func removeTree(_ p: String) -> Int32 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: p, isDirectory: &isDir) else { return 0 }
        if isDir.boolValue {
            if let kids = try? fm.contentsOfDirectory(atPath: p) {
                for k in kids {
                    let e = removeTree(p + "/" + k)
                    if e != 0 { return e }
                }
            }
            if rmdir(p) != 0 && errno != ENOENT { return errno }
            return 0
        }
        if unlink(p) != 0 && errno != ENOENT { return errno }
        return 0
    }

    /// 直接走 POSIX open/write，绕开 FileManager 的属性处理
    static func copyFile(_ src: String, _ dst: String) -> Int32 {
        // ① APFS 克隆：同一卷上直接秒完成，不搬字节
        if clonefile(src, dst, 0) == 0 { return 0 }
        if errno != EXDEV && errno != ENOTSUP && errno != EINVAL {
            // 不支持克隆就算了，继续走复制
        }
        unlink(dst)
        // ② 内核级 copyfile，比用户态循环快得多
        if copyfile(src, dst, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW_SRC)) == 0 {
            return 0
        }
        unlink(dst)

        // ③ 兜底：用户态分块复制（1MB 一块）
        let inFd = open(src, O_RDONLY)
        if inFd < 0 { return errno }
        defer { close(inFd) }
        let outFd = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if outFd < 0 { return errno }
        defer { close(outFd) }

        var buf = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { p -> Int in
                Darwin.read(inFd, p.baseAddress!, p.count)
            }
            if n < 0 { return errno }
            if n == 0 { break }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { p -> Int in
                    Darwin.write(outFd, p.baseAddress!.advanced(by: off), n - off)
                }
                if w <= 0 { return errno }
                off += w
            }
        }
        return 0
    }
}
#endif
