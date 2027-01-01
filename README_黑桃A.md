# jinsb 黑桃A 改版（和平精英注入器）

本目录 = 上游 jinsb（mlgm66/jinsb，GPL-3.0）源码的修改版。改动只有三类，其他原样。

## 改了什么

1. `jinsb/Script.m`
   - 在注入进程的 JS 引擎里加了一个原生函数：`dlopen(path)`。
   - 绑定实现里，相对路径按 `NSHomeDirectory()/path` 解析；签名 `rl_log(@"[HA] dlopen %@ -> %p", ...)` 会把结果打到 Log。
2. `jinsb/AppInject.m`
   - 新增 `install_payload(NSString *container)`：进入目标 App 前，把 jinsb.app 里的 `libHeiTaoA.dylib` 复制到目标 App 容器 `tmp/libHeiTaoA.dylib`。
   - 在 `enter(bundle)` 的 `locations(a)` 之后调用它。
3. `jinsb/default_source.json`
   - 新增一个 App 级 tweak：id `com.heitaoA.pubg`，name `黑桃A`，`app` = `com.tencent.tmgp.pubgmhd`，`script` = `dlopen("tmp/libHeiTaoA.dylib");`
4. `payload/libHeiTaoA.dylib`
   - 我们编好的和平插件（arm64 dylib，ImGui + Metal + PEUE）。
5. `.github/workflows/build.yml`
   - macOS runner 上跑 `xcodebuild`（未签名、arm64e），把 dylib 复制进 `jinsb.app`，打成 `jinsb-unsigned.ipa` 上传 artifact。

## 用法

1. 把本目录整个推到你的 GitHub 仓库（fork 或新仓库都行）。
2. Actions → `build-jinsb` → Run workflow。
3. 下载 artifact `jinsb-ipa` → `jinsb-unsigned.ipa` → 自己签（**保留 arm64e**）。
4. 手机：打开 jinsb → Apps → 选中和平精英 → Inject。
   - 进入后 Log 里应出现 `[HA] payload -> .../tmp/libHeiTaoA.dylib : ok`
   - `[HA] dlopen ... -> 0x...`（非 0 = 加载成功）
   - 加载成功后在游戏里应看到我们的 ImGui 面板（黑桃A / QQ 335388717）。

## 已知不确定点（需要实测日志反馈）

- 沙箱：`install_payload` 往目标 App 容器写文件依赖 jinsb 自己的内核沙箱令牌链路。
  若 Log 里是 `payload -> ... : fail`，说明写入被沙箱拦了，需要改用 jinsb 的 krw 路径落盘再 dlopen。
- `dlopen` 返回 0 说明 dyld 拒绝/加载失败：要看 Log 的 `dlopen` 行和 iOS 的 dyld 报错。
- 插件本身在 `hp_imgui` 工程里，源码/构建脚本都在 `D:\红队\hp_imgui`。
