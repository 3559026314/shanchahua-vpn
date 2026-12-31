//
//  blob_swap.h
//  hotd0g / blobswap 路线（siriactionsd resolveBookmarkData + PhotosFileProvider 路径穿越）
//  取自 rooootdev/blobswap（GPL-3.0-or-later），作者 ruter；
//  上游漏洞由 Simon Münch (lostfnm) 公开，https://github.com/lostfnm/hotd0g
//
//  支持 iOS 15.0 – 27.3 RC：不依赖 App Group，只要求签名里有
//  com.apple.developer.siri（TrollStore 假签名一般不受此限）。
//

#ifndef blob_swap_h
#define blob_swap_h

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 给 target 申请沙箱扩展并 consume，成功（access 通过）返回 true。
/// target 必须在 /private/var/mobile/Containers、Media 或 Library 下。
bool bs_grant(const char *target);

/// 把用户从「文件」里选的文件夹存成载体（carrier），返回是否可用。
bool bs_save_carrier(const char *path);

/// 是否已有可用载体。
bool bs_has_carrier(void);

/// 各候选载体的检查结果（诊断用）
const char *bs_carrier_report(void);

const char *bs_get_log(void);
void bs_clear_log(void);

/// XPC 已被系统打断（没有 siri 权限），本进程内不用再试
bool bs_xpc_dead(void);

#ifdef __cplusplus
}
#endif

#endif /* blob_swap_h */
