//  AppInject.h - 把插件（libHeiTaoA.dylib）注入到目标 App 里。
//
//  先在 SpringBoard 里拿到内核通道，再进目标 App 的进程把 dylib 载进去。
//  应用列表不再问 SpringBoard：本机直接读 /var/containers/Bundle 和数据容器的元信息，毫秒级。
#import <UIKit/UIKit.h>

@interface TargetApp : NSObject
@property (nonatomic, copy) NSString *bundle, *name, *executable, *path, *container, *iconPath;
@end

NSArray<TargetApp *> *app_list(void);                       // 上次扫描的结果（缓存），没有就是空
void app_scan(void (^done)(NSArray<TargetApp *> *apps));    // 后台扫一遍，完成后回主线程
NSString *app_container(NSString *bundle);                   // 数据容器路径（缓存，需要时现扫）

BOOL app_payload_installed(NSString *bundle);                // 容器 tmp 里有没有我们的 dylib
BOOL app_payload_running(NSString *bundle);                  // 本次运行是否已把它载进那个 App
BOOL app_is_running_tweaks(NSString *bundle);

void app_inject(NSString *bundle, void (^done)(NSString *error));            // 注入；done 在主线程，nil = 成功
void app_remove_payload(NSString *bundle, void (^done)(NSString *error));    // 杀进程 + 删 dylib

NSArray<NSDictionary *> *app_tweaks(NSString *bundle);
void tweak_script_set_active(NSString *identifier, BOOL on);
BOOL tweak_script_is_running(NSString *identifier);
NSString *app_eval(NSString *code);
NSString *app_hook_stats(void);
