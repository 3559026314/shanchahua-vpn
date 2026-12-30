# 在 Mac（含云 Mac）上编译山茶花

> 结论先说：**出 ipa 只需要 Mac，能不能「连接」取决于有没有带 Network Extension 权限的开发者证书。**
> 当前这个版本是「本地代理模式」，**不需要** Network Extension，免费 Apple ID 的证书就能正常工作。

## 一、准备（一次性）

```bash
# 1. 装 Xcode（App Store 搜 Xcode，约 10~15 GB，装完打开一次同意协议）
xcode-select --install          # 命令行工具

# 2. 装 xcodegen（工程描述文件生成器）
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
brew install xcodegen
```

没有 brew 的机器，也可以直接从 https://github.com/yonaskolb/XcodeGen/releases 下 `xcodegen.zip`，把里面的 `xcodegen` 丢进 `/usr/local/bin/` 并 `chmod +x`。

## 二、出未签名 ipa（任何 Mac 都能做，不需要账号）

```bash
cd 山茶花-编译工程
chmod +x build.sh
./build.sh
# 产物：build/山茶花-unsigned.ipa
```

把这个 ipa 下载回自己电脑，用爱思助手 / 轻松签 / Sideloadly 自签后装到手机。

## 三、带签名出 ipa（需要付费开发者账号 $99/年）

```bash
./build.sh signed 你的TeamID      # Team ID 是 10 位，Apple 开发者后台 Membership 页面能看到
```

前提：账号后台的 Identifiers 里已创建 `com.shanchahua.vpn` 和 `com.shanchahua.vpn.tunnel`，
两个都勾上 **Network Extensions** 能力；本机 Xcode 已登录该账号（Settings → Accounts）。

## 四、想在 Xcode 里直接跑（注意云 Mac 的限制）

```bash
xcodegen generate
open ShanChaHua.xcodeproj
```

Xcode 里选 `ShanChaHua` scheme → Signing & Capabilities → Team 选自己的账号 → 选真机 → Run。

⚠️ **云 Mac 一般无法通过 USB 连接你的 iPhone**（远程机器接不到你手机），所以云端只能出 ipa，
要装到手机必须把 ipa 下载回本地，用签名工具装。

## 五、报错对照

| 现象 | 原因 |
|---|---|
| `Missing protocol or protocol has invalid type` | 签名里没有 Network Extension 权限（免费证书必然如此） |
| `No signing certificate "iOS Development" found` | Xcode 没登录账号，或 Team 没选 |
| `xcodegen: command not found` | 没装 xcodegen，见上面第一节 |
| 装上了但代理连不通 | 先在 App 里填服务器账号密码，服务器 `103.236.55.246:1080` 强制认证 |
