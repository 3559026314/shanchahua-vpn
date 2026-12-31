import SwiftUI
import UIKit

/// 主界面：黑金配色，一屏看完全部状态
///  · 顶部：Logo + 名称 + 设置入口
///  · 中部：连接状态卡、账号密码卡（直接在主界面输入）
///  · 底部：一键连接、验证账号、证书引导
struct ContentView: View {
    @ObservedObject private var vpn = VPNManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var showCert = false
    @State private var showSettings = false
    @State private var showProbe = false

    @State private var user = ""
    @State private var pass = ""
    @State private var savedTip = false

    private let gold = Color(red: 0.95, green: 0.78, blue: 0.38)
    private let goldDeep = Color(red: 0.72, green: 0.50, blue: 0.12)
    private let ink = Color(red: 0.05, green: 0.05, blue: 0.04)

    var body: some View {
        ZStack {
            background

            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    header
                    statusCard
                    accountCard
                    connectButton
                    quickRow
                    certCard
                    footer
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }

            if let err = vpn.lastError {
                errorBanner(err)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            user = vpn.user
            pass = vpn.pass
            vpn.beginPolling()
        }
        .onDisappear {
            vpn.endPolling()
        }
        .onChange(of: scenePhase) { phase in
            // 切后台停轮询省电；回前台立刻对齐一次，界面不会停在“连接中”
            if phase == .active {
                vpn.syncNow()
                vpn.beginPolling()
            } else {
                vpn.endPolling()
            }
        }
        .sheet(isPresented: $showCert) {
            CertSheet(onInstall: { vpn.openCertInstall() })
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet()
        }
        .sheet(isPresented: $showProbe) {
            ProbeSheet()
        }
        .onChange(of: vpn.probeMsg) { msg in
            if msg != nil { showProbe = true }
        }
    }

    // MARK: - 背景

    private var background: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.09, green: 0.08, blue: 0.06), ink, Color.black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            RadialGradient(colors: [gold.opacity(vpn.isOn ? 0.16 : 0.08), Color.clear],
                           center: .init(x: 0.5, y: 0.26),
                           startRadius: 8, endRadius: 320)
                .ignoresSafeArea()
        }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image("Logo")
                .resizable()
                .scaledToFill()
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(gold.opacity(0.42), lineWidth: 1))

            VStack(alignment: .leading, spacing: 3) {
                Text("黑桃A♠")
                    .font(.system(size: 24, weight: .heavy))
                    .foregroundColor(gold)
                Text("纯 VPN · 只转名单流量")
                    .font(.system(size: 11))
                    .foregroundColor(Color.white.opacity(0.42))
            }

            Spacer()

            Button(action: { showSettings = true }) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(gold)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(0.06)))
                    .overlay(Circle().stroke(gold.opacity(0.22), lineWidth: 1))
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.top, 4)
    }

    // MARK: - 状态卡

    private var statusCard: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 6)
                    .frame(width: 62, height: 62)
                Circle()
                    .trim(from: 0, to: vpn.isOn ? 1 : 0.28)
                    .stroke(vpn.isOn ? gold : Color.white.opacity(0.22),
                            style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .frame(width: 62, height: 62)
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.5), value: vpn.isOn)
                Image(systemName: vpn.isOn ? "bolt.shield.fill" : "shield.slash")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(vpn.isOn ? gold : Color.white.opacity(0.35))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(vpn.statusTitle)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(vpn.isOn ? gold : .white)
                Text(vpn.statusHint)
                    .font(.system(size: 12))
                    .foregroundColor(Color.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.055)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(vpn.isOn ? gold.opacity(0.42) : Color.white.opacity(0.08), lineWidth: 1))
    }

    // MARK: - 账号密码（主页直接输入）

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(gold)
                Text("账号 / 密码")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.78))
                Spacer()
                if savedTip {
                    Text("已保存")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(gold.opacity(0.9))
                }
            }

            HStack(spacing: 10) {
                TextField("账号", text: $user)
                    .keyboardType(.asciiCapable)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(Color.white.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(Color.white.opacity(0.09), lineWidth: 1))

                SecureField("密码", text: $pass)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(Color.white.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(Color.white.opacity(0.09), lineWidth: 1))

                Button(action: saveAccount) {
                    Text("保存")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(ink)
                        .frame(width: 62, height: 42)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(LinearGradient(colors: [gold, goldDeep],
                                                             startPoint: .topLeading, endPoint: .bottomTrailing)))
                }
                .buttonStyle(PlainButtonStyle())
            }

            Text("只存在本机；改完保存，再点一次「一键连接」生效。")
                .font(.system(size: 10))
                .foregroundColor(Color.white.opacity(0.32))
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.055)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func saveAccount() {
        vpn.saveCredentials(user: user, pass: pass)
        savedTip = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { savedTip = false }
    }

    // MARK: - 主按钮

    private var connectButton: some View {
        Button(action: {
            vpn.saveCredentials(user: user, pass: pass)
            vpn.toggle()
        }) {
            HStack(spacing: 8) {
                if vpn.busy || vpn.status == .connecting || vpn.status == .disconnecting {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: vpn.isOn ? gold : ink))
                } else {
                    Image(systemName: vpn.isOn ? "stop.fill" : "power")
                        .font(.system(size: 14, weight: .bold))
                }
                Text(vpn.isOn ? "断开连接" : "一键连接")
                    .font(.system(size: 17, weight: .bold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(
                Group {
                    if vpn.isOn {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(LinearGradient(colors: [gold, goldDeep],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(vpn.isOn ? gold.opacity(0.45) : Color.clear, lineWidth: 1)
            )
            .foregroundColor(vpn.isOn ? gold : ink)
            .shadow(color: vpn.isOn ? Color.clear : gold.opacity(0.28), radius: 14, y: 5)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(vpn.busy && !vpn.isOn)
    }

    // MARK: - 两个小按钮

    private var quickRow: some View {
        HStack(spacing: 12) {
            smallButton(title: vpn.probing ? "验证中…" : "验证账号",
                        icon: "person.badge.key.fill") {
                vpn.saveCredentials(user: user, pass: pass)
                vpn.testCredentials()
            }
            .disabled(vpn.probing)

            smallButton(title: "证书引导", icon: "checkmark.shield.fill") {
                showCert = true
            }
        }
    }

    private func smallButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(0.055)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.09), lineWidth: 1))
            .foregroundColor(Color.white.opacity(0.82))
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 证书入口

    private var certCard: some View {
        Button(action: { showCert = true }) {
            HStack(spacing: 12) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(gold)
                VStack(alignment: .leading, spacing: 3) {
                    Text("安装证书（可选）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                    Text("抓包用；不装也能正常加速")
                        .font(.system(size: 11))
                        .foregroundColor(Color.white.opacity(0.4))
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.25))
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 底部说明

    private var footer: some View {
        VStack(spacing: 6) {
            Text("首次连接会弹「添加 VPN 配置」，点允许即可")
            Text("状态栏出现 VPN 图标表示隧道在跑；图标消失就是断开了")
        }
        .font(.system(size: 10))
        .foregroundColor(Color.white.opacity(0.28))
        .multilineTextAlignment(.center)
        .padding(.top, 4)
    }

    // MARK: - 错误提示

    private func errorBanner(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 12))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(red: 0.72, green: 0.22, blue: 0.22).opacity(0.92)))
                .padding(.horizontal, 18)
                .padding(.bottom, 24)
                .onTapGesture { vpn.lastError = nil }
        }
        .transition(.opacity)
    }
}

// MARK: - 证书引导（提示文字照抄 6.0.3 那版）

private struct CertSheet: View {
    let onInstall: () -> Void
    @Environment(\.presentationMode) private var presentation

    private let gold = Color(red: 0.95, green: 0.78, blue: 0.38)
    private let ink = Color(red: 0.05, green: 0.05, blue: 0.04)

    var body: some View {
        ZStack {
            Color(red: 0.06, green: 0.06, blue: 0.05).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("安装证书")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                    Button("关闭") { presentation.wrappedValue.dismiss() }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(gold)
                }

                step("1", "设置 → 通用 → VPN与设备管理 → 点这个证书安装")
                step("2", "设置 → 通用 → 关于本机 → 证书信任设置 → 打开开关")

                Text("首次会弹「添加 VPN 配置」，点允许")
                    .font(.system(size: 11))
                    .foregroundColor(Color.white.opacity(0.42))
                    .fixedSize(horizontal: false, vertical: true)

                Text("不装也能正常连接，只是抓不到 HTTPS 内容。")
                    .font(.system(size: 11))
                    .foregroundColor(Color.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()

                Button(action: onInstall) {
                    Text("一键安装证书")
                        .font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(LinearGradient(colors: [gold, Color(red: 0.72, green: 0.50, blue: 0.12)],
                                                             startPoint: .topLeading, endPoint: .bottomTrailing)))
                        .foregroundColor(ink)
                }
                .buttonStyle(PlainButtonStyle())

                Button(action: { presentation.wrappedValue.dismiss() }) {
                    Text("我已安装完成")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(Color.white.opacity(0.06)))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(gold.opacity(0.35), lineWidth: 1))
                        .foregroundColor(gold)
                }
                .buttonStyle(PlainButtonStyle())
            }
            .padding(20)
        }
        .preferredColorScheme(.dark)
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(n)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(ink)
                .frame(width: 22, height: 22)
                .background(Circle().fill(gold))
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(Color.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 设置（只留服务器地址，端口不再显示）

private struct SettingsSheet: View {
    @Environment(\.presentationMode) private var presentation
    @ObservedObject private var vpn = VPNManager.shared

    @State private var host = ""

    private let gold = Color(red: 0.95, green: 0.78, blue: 0.38)
    private let ink = Color(red: 0.05, green: 0.05, blue: 0.04)

    var body: some View {
        ZStack {
            Color(red: 0.06, green: 0.06, blue: 0.05).ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("设置")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.white)
                        Spacer()
                        Button("关闭") { presentation.wrappedValue.dismiss() }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(gold)
                    }

                    field("服务器地址", $host, placeholder: VPNManager.defaultHost, keyboard: .URL)

                    Text("账号和密码回主页填；端口已固定，不用管。")
                        .font(.system(size: 10))
                        .foregroundColor(Color.white.opacity(0.35))

                    Button(action: save) {
                        Text("保存")
                            .font(.system(size: 15, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(LinearGradient(colors: [gold, Color(red: 0.72, green: 0.50, blue: 0.12)],
                                                                 startPoint: .topLeading, endPoint: .bottomTrailing)))
                            .foregroundColor(ink)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .padding(.top, 4)
                }
                .padding(20)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            host = vpn.host
        }
    }

    private func save() {
        vpn.saveEndpoint(host: host.isEmpty ? VPNManager.defaultHost : host,
                         user: vpn.user, pass: vpn.pass)
        presentation.wrappedValue.dismiss()
    }

    private func field(_ title: String, _ binding: Binding<String>,
                       placeholder: String, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.45))
            TextField(placeholder, text: binding)
                .keyboardType(keyboard)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .font(.system(size: 14))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .frame(height: 42)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Color.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Color.white.opacity(0.09), lineWidth: 1))
        }
    }
}

// MARK: - 验证结果

private struct ProbeSheet: View {
    @Environment(\.presentationMode) private var presentation
    @ObservedObject private var vpn = VPNManager.shared

    private let gold = Color(red: 0.95, green: 0.78, blue: 0.38)
    private let ink = Color(red: 0.05, green: 0.05, blue: 0.04)

    var body: some View {
        ZStack {
            Color(red: 0.06, green: 0.06, blue: 0.05).ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: vpn.probeOK == true ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 42))
                    .foregroundColor(vpn.probeOK == true ? gold : Color(red: 0.92, green: 0.55, blue: 0.30))

                Text(vpn.probeOK == true ? "验证成功" : "验证失败")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.white)

                Text(vpn.probeMsg ?? "")
                    .font(.system(size: 13))
                    .foregroundColor(Color.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Button(action: {
                    vpn.probeMsg = nil
                    presentation.wrappedValue.dismiss()
                }) {
                    Text("知道了")
                        .font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(LinearGradient(colors: [gold, Color(red: 0.72, green: 0.50, blue: 0.12)],
                                                             startPoint: .topLeading, endPoint: .bottomTrailing)))
                        .foregroundColor(ink)
                }
                .buttonStyle(PlainButtonStyle())
                .padding(.top, 4)
            }
            .padding(24)
        }
        .preferredColorScheme(.dark)
    }
}
