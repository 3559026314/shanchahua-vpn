# 山茶花 VPN（源码 + 打包工程）

- 服务器：`103.236.55.246:1080`（SOCKS5，无认证）
- 应用显示名：`山茶花`；bundle id `com.shanchahua.vpn`，扩展 `com.shanchahua.vpn.tunnel`
- 证书：`山茶花/Resources/sxm666.cer`（App 内置，通过 127.0.0.1 本地 HTTP 服务安装）

## 目录

```
project.yml                       XcodeGen 工程描述（在仓库根目录执行 xcodegen）
build.sh                          macOS 打包脚本（unsigned / signed 两种模式）
exportOptions.plist               导出配置（signed 模式用）
.github/workflows/build.yml       GitHub Actions：云端 macOS 出 ipa
山茶花/                            主 App
  ShanChaHuaApp.swift / ContentView.swift / VPNManager.swift / CertWebServer.swift
  Info.plist / 山茶花.entitlements / Resources/sxm666.cer
山茶花Tunnel/                      Packet Tunnel 扩展（tun2socks）
  PacketTunnelProvider.swift / Info.plist / 山茶花Tunnel.entitlements
```

> 工程描述在**根目录**，`xcodegen generate` 要在根目录跑，不要在 `山茶花/` 子目录跑（之前 README 写错的地方已改）。

## 路线 A：没有 Mac —— 用 GitHub Actions 出 ipa（推荐）

1. 新建一个 GitHub 仓库（私有公开都行），把本目录所有文件传上去（含 `.github/`）。
2. 仓库 → **Actions** → 左边选 `Build IPA` → 右边 **Run workflow** → 分支选 main → `sign` 保持 `false` → 运行。
3. 等 5～10 分钟（第一次要装 xcodegen，久一点），跑完后点进这次运行，页面底部 **Artifacts** → 下载 `山茶花-unsigned-ipa`。
4. 解压得到 `山茶花-unsigned.ipa`（未签名）。

## 路线 B：有 Mac

```bash
brew install xcodegen
chmod +x build.sh
./build.sh              # 出 build/山茶花-unsigned.ipa
```

想直接在 Xcode 里选中证书调试：

```bash
xcodegen generate && open ShanChaHua.xcodeproj
```

## 路线 C：有付费开发者账号，直接出可安装 ipa

```bash
./build.sh signed 你的TEAM_ID
# 产物：build/ipa/*.ipa
```

前提：Apple Developer 后台给 `com.shanchahua.vpn` 和 `com.shanchahua.vpn.tunnel` 都勾上
**Network Extensions → Packet Tunnel**，App ID 建好、设备 UDID 加进 profile。CI 版本见
`.github/workflows/build.yml` 的 `signed-ipa` job（需要 6 个 Secrets）。

## 装到手机（unsigned ipa）

- **Windows**：爱思助手 → 工具箱 → IPA 签名 / Sideloadly（需要 Apple ID）
- **越狱/TrollStore 设备**：TrollStore 直接安装，无需签名
- **Mac**：Xcode → Devices 拖入，或 Apple Configurator

⚠️ 关键限制：`com.apple.developer.networking.networkextension` 这个权限 **免费 Apple ID 拿不到**。
自己用免费 ID 签出来的包装得上、界面能开，但点「连接」会起不来隧道（报
`NEVPNErrorDomain` / 配置无效）。想真跑通，只有三条路：付费开发者账号签名、越狱设备、
或 TrollStore（能不能用取决于系统版本，自己试）。

## 工作方式（简述）

1. 点「连接」→ `NEVPNManager` 写入 `NETunnelProviderProtocol`（`providerConfiguration = {host, port}`）→ `startVPNTunnel()`。
2. 扩展里 `setTunnelNetworkSettings`（10.8.0.1/24，DNS 8.8.8.8/1.1.1.1），逐包处理：
   TCP 每个 SYN 开一条到 SOCKS5 的 socket，自己回 SYN-ACK 并转发；UDP 只处理 53，转 DoTCP 走 SOCKS5。
3. 状态变 `.connected` 时弹「是否前往 www.baidu.com 验证？」。

## 已知简化

原版 `RuleEngine`（DOMAIN-KEYWORD / IP-CIDR / DST-PORT 分流）未实现：所有 TCP 都走 SOCKS5，
仅排除内网段直连；DNS 只有 UDP→TCP 兜底，其它 UDP 直接丢弃（游戏 UDP 语音/加速不走）。

## 在 Linux/Windows 上能做什么

编不了。`xcodebuild` 只有 macOS 有，交叉编译 iOS 二进制也绕不开 Xcode 的 SDK 与签名。
能用的是：改代码、改配置、跑 CI（路线 A）。
