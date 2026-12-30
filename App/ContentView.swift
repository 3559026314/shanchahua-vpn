import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject private var vpn = VPNManager.shared

    @AppStorage("socks_user") private var account: String = ""
    @AppStorage("socks_pass") private var password: String = ""

    @State private var savedTip = false
    @State private var showCertSheet = false
    @State private var certTip = false
    @State private var certError: String?

    #if !NOINJECT
    @State private var injectBusy = false
    @State private var injectMsg: String?
    @State private var injectOK = false
    @State private var showCarrierPicker = false
    #endif

    private let cardFill = Color.white.opacity(0.06)
    private let cardStroke = Color.white.opacity(0.10)

    var body: some View {
        ZStack {
            WebBackground()
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    titleBar
                    if !Variant.injectOnly {
                        statusCard
                        connectButton
                        accountCard
                        tipsCard
                    }
                    sloganCard
                    #if !NOINJECT
                    injectCard
                    #endif
                    if !Variant.injectOnly {
                        certCard
                        diagCard
                    }
                    footer
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 34)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { if !Variant.injectOnly { vpn.load() } }
        .sheet(isPresented: $showCertSheet) { certSheet }
    }

    // MARK: - 顶部

    private var titleBar: some View {
        HStack(spacing: 10) {
            Image("Logo")
                .resizable()
                .scaledToFill()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("黑桃A♠")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
            }
            Spacer()
        }
        .padding(.bottom, 2)
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(statusColor.opacity(0.18)).frame(width: 42, height: 42)
                    Circle().fill(statusColor).frame(width: 10, height: 10)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(statusText)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                    Text(endpointText)
                        .font(.system(size: 11))
                        .foregroundColor(Color.white.opacity(0.45))
                }
                Spacer()
            }

            if let error = vpn.lastError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(Color(red: 1, green: 0.42, blue: 0.42))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(cardStroke, lineWidth: 1))
    }

    private var statusText: String {
        switch vpn.status {
        case .connected: return "已连接 · 加速生效"
        case .connecting: return "正在连接…"
        case .reasserting: return "正在重连…"
        case .disconnecting: return "正在断开…"
        case .invalid: return "未配置"
        default: return "未连接"
        }
    }

    private var endpointText: String {
        return "安全通道已建立 · 流畅不卡顿"
    }

    private var statusColor: Color {
        switch vpn.status {
        case .connected: return Color(red: 0.30, green: 0.85, blue: 0.55)
        case .connecting, .reasserting, .disconnecting: return Color(red: 1.0, green: 0.72, blue: 0.25)
        default: return Color.white.opacity(0.35)
        }
    }

    // MARK: - 连接按钮

    private var connectButton: some View {
        Button(action: {
            if vpn.status == .connected || vpn.status == .connecting || vpn.status == .reasserting {
                vpn.stop()
            } else {
                if account.isEmpty {
                    vpn.lastError = "服务器强制账号密码认证，请先在下面填写账号和密码"
                    return
                }
                vpn.start()
            }
        }) {
            HStack(spacing: 8) {
                Image(systemName: vpn.isBusyState ? "stop.fill" : "bolt.horizontal.fill")
                    .font(.system(size: 15, weight: .bold))
                Text(vpn.isBusyState ? "断开连接" : "一键连接")
                    .font(.system(size: 17, weight: .bold))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            gradient: Gradient(colors: vpn.isBusyState
                                ? [Color(red: 0.85, green: 0.30, blue: 0.38), Color(red: 0.62, green: 0.16, blue: 0.32)]
                                : [Color(red: 0.95, green: 0.78, blue: 0.38), Color(red: 0.70, green: 0.48, blue: 0.10)]),
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
            )
            .shadow(color: Color(red: 0.85, green: 0.66, blue: 0.28).opacity(0.35), radius: 14, x: 0, y: 6)
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 账号

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "person.crop.circle")
                    .foregroundColor(Color(red: 0.95, green: 0.78, blue: 0.38))
                Text("账号设置")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                Spacer()
                if savedTip {
                    Text("已保存")
                        .font(.system(size: 11))
                        .foregroundColor(Color(red: 0.30, green: 0.85, blue: 0.55))
                }
            }

            HStack(spacing: 10) {
                Image(systemName: "person")
                    .font(.system(size: 13))
                    .foregroundColor(Color.white.opacity(0.35))
                    .frame(width: 18)
                TextField("账号", text: $account)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .keyboardType(.asciiCapable)
                    .font(.system(size: 15))
                    .foregroundColor(.white)
                    .accentColor(Color(red: 0.95, green: 0.78, blue: 0.38))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))

            HStack(spacing: 10) {
                Image(systemName: "lock")
                    .font(.system(size: 13))
                    .foregroundColor(Color.white.opacity(0.35))
                    .frame(width: 18)
                SecureField("密码", text: $password)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .font(.system(size: 15))
                    .foregroundColor(.white)
                    .accentColor(Color(red: 0.95, green: 0.78, blue: 0.38))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))

            Text("该服务器强制账号密码认证，不填连不上")
                .font(.system(size: 10))
                .foregroundColor(Color.white.opacity(0.45))
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(red: 1.0, green: 0.72, blue: 0.25))
                Text("必须验证成功再开游戏")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(red: 1.0, green: 0.80, blue: 0.42))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(red: 1.0, green: 0.72, blue: 0.25).opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color(red: 1.0, green: 0.72, blue: 0.25).opacity(0.30), lineWidth: 1))

            Button(action: {
                saveAccount()
                vpn.testCredentials()
            }) {
                HStack(spacing: 9) {
                    if vpn.probingNow {
                        ProgressView()
                            .scaleEffect(0.85)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    Text(vpn.probingNow ? "验证中…" : "验证账号")
                        .font(.system(size: 17, weight: .bold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(LinearGradient(
                        gradient: Gradient(colors: [Color(red: 0.95, green: 0.78, blue: 0.38), Color(red: 0.70, green: 0.48, blue: 0.10)]),
                        startPoint: .leading,
                        endPoint: .trailing)))
                .shadow(color: Color(red: 0.85, green: 0.66, blue: 0.28).opacity(0.30), radius: 12, x: 0, y: 5)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(vpn.probingNow)

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(action: saveAccount) {
                    Text("保存账号")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color.white.opacity(0.85))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.09)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                }
                .buttonStyle(PlainButtonStyle())
                Spacer(minLength: 0)
            }

            if let msg = vpn.probeMsg {
                HStack(spacing: 6) {
                    Image(systemName: vpn.probeOK == true ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                    Text(msg).font(.system(size: 10))
                    Spacer(minLength: 0)
                }
                .foregroundColor(vpn.probeOK == true
                                 ? Color(red: 0.30, green: 0.85, blue: 0.55)
                                 : Color(red: 1, green: 0.55, blue: 0.50))
            }

        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(cardStroke, lineWidth: 1))
    }

    private func saveAccount() {
        UserDefaults.standard.set(account, forKey: "socks_user")
        UserDefaults.standard.set(password, forKey: "socks_pass")
        withAnimation(.easeInOut(duration: 0.2)) { savedTip = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeInOut(duration: 0.2)) { savedTip = false }
        }
    }

    // MARK: - 说明

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "globe.asia.australia.fill")
                    .foregroundColor(Color(red: 0.95, green: 0.78, blue: 0.38))
                Text("连接说明")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                Spacer()
            }

            step("1", "点上面「一键连接」", "首次会弹「添加 VPN 配置」，点允许")
            step("2", "状态变「已连接」即生效", "该加速的走加速线路，其他应用全部直连")
            step("3", "规则命中走加速线路", "名单里的流量交给服务器转发，其余直连，不改你的 DNS")
            step("4", "不用时点「断开连接」", "右上角 VPN 图标消失就断开了")

            Text("名单之外的流量不进隧道，游戏、直播、下载都不受影响。")
                .font(.system(size: 10))
                .foregroundColor(Color(red: 1.0, green: 0.72, blue: 0.25).opacity(0.85))
                .padding(.top, 2)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(cardStroke, lineWidth: 1))
    }

    private func step(_ n: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(n)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color(red: 0.92, green: 0.84, blue: 0.62))
                .frame(width: 17, height: 17)
                .background(Circle().fill(Color(red: 0.95, green: 0.78, blue: 0.38).opacity(0.20)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundColor(Color.white.opacity(0.38))
            }
        }
    }

    // MARK: - 一句话提示

    private var sloganCard: some View {
        HStack(spacing: 11) {
            Image(systemName: "leaf.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color(red: 0.30, green: 0.85, blue: 0.55))
            VStack(alignment: .leading, spacing: 3) {
                Text("只走该走的路")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                Text("其余应用全程直连，不占带宽、不拖慢游戏")
                    .font(.system(size: 10))
                    .foregroundColor(Color.white.opacity(0.38))
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(cardStroke, lineWidth: 1))
    }

    // MARK: - 资源注入

    #if !NOINJECT
    private var injectCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "square.and.arrow.down.on.square.fill")
                    .foregroundColor(Color(red: 0.92, green: 0.74, blue: 0.35))
                Text("资源注入")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                Spacer()
                if injectBusy {
                    ProgressView().scaleEffect(0.55).frame(width: 18, height: 18)
                } else {
                    Text("和平精英")
                        .font(.system(size: 9))
                        .foregroundColor(Color.white.opacity(0.30))
                }
            }

            Text("只往游戏的 Documents 目录写资源，不动游戏本体")
                .font(.system(size: 10))
                .foregroundColor(Color.white.opacity(0.38))

            ForEach(Injector.presets) { p in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                        Text(p.detail)
                            .font(.system(size: 9))
                            .foregroundColor(Color.white.opacity(0.33))
                    }
                    Spacer(minLength: 6)
                    Button(action: { runInject(p) }) {
                        Text("注入")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color(red: 0.72, green: 0.52, blue: 0.14).opacity(injectBusy ? 0.35 : 0.90)))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(injectBusy)
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 11)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.black.opacity(0.24)))
            }

            HStack(spacing: 9) {
                Button(action: { runClearAnoTmp() }) {
                    HStack(spacing: 5) {
                        Image(systemName: "trash.fill").font(.system(size: 10, weight: .semibold))
                        Text("清理 ano_tmp").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 1.0, green: 0.55, blue: 0.50))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(red: 0.90, green: 0.28, blue: 0.28).opacity(0.13)))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color(red: 0.90, green: 0.28, blue: 0.28).opacity(0.30), lineWidth: 1))
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(injectBusy)

                Button(action: { runRestore() }) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 10, weight: .semibold))
                        Text("还原资源").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(Color.white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.white.opacity(0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.white.opacity(0.13), lineWidth: 1))
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(injectBusy)
            }

            if let m = injectMsg {
                Text(m)
                    .font(.system(size: 10))
                    .foregroundColor(injectOK
                        ? Color(red: 0.30, green: 0.85, blue: 0.55).opacity(0.9)
                        : Color(red: 1, green: 0.42, blue: 0.42))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 14) {
                Button(action: {
                    let t = MCM.readLog()
                    injectOK = false
                    injectMsg = t.isEmpty ? "还没有日志" : String(t.suffix(1200))
                }) {
                    Text("看日志")
                        .font(.system(size: 10))
                        .foregroundColor(Color.white.opacity(0.42))
                        .underline()
                }
                .buttonStyle(PlainButtonStyle())

                Button(action: {
                    guard !injectBusy else { return }
                    injectBusy = true
                    injectMsg = "诊断中…"
                    DispatchQueue.global(qos: .userInitiated).async {
                        let t = Injector.shared.diagnose()
                        DispatchQueue.main.async {
                            injectBusy = false
                            injectOK = false
                            injectMsg = t
                        }
                    }
                }) {
                    Text("诊断")
                        .font(.system(size: 10))
                        .foregroundColor(Color(red: 0.88, green: 0.78, blue: 0.52))
                        .underline()
                }
                .buttonStyle(PlainButtonStyle())

                if !HD.hasCarrier {
                    Button(action: { showCarrierPicker = true }) {
                        Text("选载体文件夹")
                            .font(.system(size: 10))
                            .foregroundColor(Color(red: 0.85, green: 0.72, blue: 0.30))
                            .underline()
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(cardStroke, lineWidth: 1))
        .fileImporter(isPresented: $showCarrierPicker,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { r in
            switch r {
            case .success(let urls):
                guard let u = urls.first else { return }
                let p = u.path
                let ok = HD.saveCarrier(p)
                injectOK = ok
                injectMsg = ok ? "载体已保存" : "这个文件夹不行，换一个（我的 iPhone 或 iCloud 云盘里的）"
            case .failure(let e):
                injectOK = false
                injectMsg = "选择失败：\(e.localizedDescription)"
            }
        }
        .onAppear {
            if let step = MCM.pendingStep(), injectMsg == nil {
                injectOK = false
                injectMsg = "上次在「\(step)」这一步被系统终止"
            }
        }
    }

    private func runInject(_ p: Injector.Preset) {
        guard !injectBusy else { return }
        injectBusy = true
        injectOK = true
        injectMsg = "正在写入 \(p.name)…"
        WebBackground.pause()
        Injector.shared.install(p, progress: { v in
            DispatchQueue.main.async {
                injectMsg = "正在写入 \(p.name)… \(Int(v * 100))%"
            }
        }) { result in
            DispatchQueue.main.async {
                injectBusy = false
                WebBackground.resume()
                switch result {
                case .success(let m):
                    injectOK = true
                    injectMsg = m
                case .failure(let e):
                    injectOK = false
                    injectMsg = "失败：\(e.localizedDescription)"
                }
            }
        }
    }

    private func runClearAnoTmp() {
        guard !injectBusy else { return }
        injectBusy = true
        injectOK = true
        injectMsg = "正在清理 ano_tmp…"
        Injector.shared.clearAnoTmp { result in
            DispatchQueue.main.async {
                injectBusy = false
                switch result {
                case .success(let m):
                    injectOK = true
                    injectMsg = m
                case .failure(let e):
                    injectOK = false
                    injectMsg = "失败：\(e.localizedDescription)"
                }
            }
        }
    }

    private func runRestore() {
        guard !injectBusy else { return }
        injectBusy = true
        injectOK = true
        injectMsg = "正在还原…"
        Injector.shared.removeInjected { result in
            DispatchQueue.main.async {
                injectBusy = false
                switch result {
                case .success(let m):
                    injectOK = true
                    injectMsg = m
                case .failure(let e):
                    injectOK = false
                    injectMsg = "失败：\(e.localizedDescription)"
                }
            }
        }
    }
    #endif

    // MARK: - 安装证书

    private var certCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: {
                certError = nil
                certTip = false
                showCertSheet = true
            }) {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("安装证书")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Color.white.opacity(0.30))
                }
                .foregroundColor(Color(red: 0.30, green: 0.85, blue: 0.55))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(red: 0.30, green: 0.85, blue: 0.55).opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color(red: 0.30, green: 0.85, blue: 0.55).opacity(0.30), lineWidth: 1))
            }
            .buttonStyle(PlainButtonStyle())

            VStack(alignment: .leading, spacing: 4) {
                Text("1. 设置 → 通用 → VPN与设备管理 → 点这个证书安装")
                Text("2. 设置 → 通用 → 关于本机 → 证书信任设置 → 打开开关")
            }
            .font(.system(size: 10))
            .foregroundColor(Color.white.opacity(0.34))

            if certTip {
                Text("已按完成处理，证书在系统里就能被信任了")
                    .font(.system(size: 10))
                    .foregroundColor(Color(red: 0.30, green: 0.85, blue: 0.55).opacity(0.9))
            }
            if let e = certError {
                Text(e)
                    .font(.system(size: 10))
                    .foregroundColor(Color(red: 1, green: 0.42, blue: 0.42))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(cardStroke, lineWidth: 1))
    }

    private var certSheet: some View {
        ZStack {
            Color(red: 0.05, green: 0.045, blue: 0.035).ignoresSafeArea()

            VStack(spacing: 16) {
                Capsule()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 36, height: 4)
                    .padding(.top, 8)

                HStack(spacing: 9) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(Color(red: 0.30, green: 0.85, blue: 0.55))
                    Text("安装证书")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("点「一键安装」会自动打开浏览器下载证书，下载完回设置里装：")
                        .font(.system(size: 12))
                        .foregroundColor(Color.white.opacity(0.55))

                    certStep("1", "设置 → 通用 → VPN与设备管理 → 点这个证书 → 安装")
                    certStep("2", "设置 → 通用 → 关于本机 → 证书信任设置 → 打开开关")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 0)

                VStack(spacing: 10) {
                    Button(action: { startCertInstall() }) {
                        Text("一键安装")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color(red: 0.05, green: 0.10, blue: 0.07))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(Color(red: 0.30, green: 0.85, blue: 0.55)))
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button(action: {
                        certTip = true
                        showCertSheet = false
                    }) {
                        Text("我已安装完成")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Color.white.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(Color.white.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button(action: { showCertSheet = false }) {
                        Text("取消")
                            .font(.system(size: 13))
                            .foregroundColor(Color.white.opacity(0.35))
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 22)
        }
        .preferredColorScheme(.dark)
    }

    /// 诊断：隧道收了哪些 IP、解析成功几条、最近代理了谁
    private var diagCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("连接诊断")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.85))
                Spacer()
                Button(action: { vpn.fetchDiag() }) {
                    Text("刷新")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(red: 0.95, green: 0.90, blue: 0.74))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                }
                .buttonStyle(PlainButtonStyle())
            }
            Text(vpn.diagText ?? "点“刷新”看隧道收了多少 IP、解析成功几条、最近代理了谁")
                .font(.system(size: 11))
                .foregroundColor(Color.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 1))
    }

    private func certStep(_ n: String, _ text: String) -> some View {        HStack(alignment: .top, spacing: 9) {
            Text(n)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color(red: 0.92, green: 0.84, blue: 0.62))
                .frame(width: 17, height: 17)
                .background(Circle().fill(Color(red: 0.95, green: 0.78, blue: 0.38).opacity(0.20)))
            Text(text)
                .font(.system(size: 12))
                .foregroundColor(Color.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func startCertInstall() {
        certError = nil
        if CertWebServer.shared.loadCert() == nil {
            certError = "包里没找到证书文件"
            showCertSheet = false
            return
        }
        do {
            let port = try CertWebServer.shared.start()
            guard port != 0, let url = URL(string: "http://127.0.0.1:\(port)/sxm666.cer") else {
                certError = "证书服务没起来，再点一次试试"
                showCertSheet = false
                return
            }
            UIApplication.shared.open(url)
        } catch {
            certError = "证书服务启动失败：\(error.localizedDescription)"
            showCertSheet = false
        }
    }


    private var footer: some View {
        VStack(spacing: 5) {
            Text("黑桃A♠")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.28))
            Text("Network Extension")
                .font(.system(size: 9))
                .foregroundColor(Color.white.opacity(0.18))
        }
        .padding(.top, 6)
    }
}
