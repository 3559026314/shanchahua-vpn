//  AppInject.m - 见 AppInject.h。
#import "AppInject.h"
#include <signal.h>
#import "Bridge.h"
#import "Kernel.h"
#import "Prefs.h"
#import "Script.h"
#import "Sources.h"
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <objc/message.h>

extern void app_log(const char *line);
@implementation TargetApp
@end

// ---------------- the engines ----------------
#define ENGINE(n) \
    extern void ae##n##_inject_set_target(NSString *, NSString *, NSString *, int); extern int ae##n##_inject_bootstrap(void), ae##n##_inject_app_channel(void), ae##n##_rl_start(void), ae##n##_g_rl_ready, ae##n##_g_inj_armed; \
    extern void ae##n##_script_set_active(NSString *, BOOL); extern BOOL ae##n##_script_is_running(NSString *); extern NSString *ae##n##_script_eval(NSString *), *ae##n##_rl_hook_stats(void); extern dispatch_queue_t ae##n##_rl_tweak_queue(void); extern int ae##n##_inj_target_alive(void);
ENGINE(1) ENGINE(2) ENGINE(3)
typedef struct {
    void (*set_target)(NSString *, NSString *, NSString *, int); int (*bootstrap)(void), (*channel)(void), (*start)(void), *ready, *armed;
    void (*set_active)(NSString *, BOOL); BOOL (*is_running)(NSString *); NSString *(*eval)(NSString *), *(*stats)(void); int (*alive)(void);
    __unsafe_unretained NSString *bundle; int used;
} engine;
#define E(n) { ae##n##_inject_set_target, ae##n##_inject_bootstrap, ae##n##_inject_app_channel, ae##n##_rl_start, &ae##n##_g_rl_ready, &ae##n##_g_inj_armed, ae##n##_script_set_active, ae##n##_script_is_running, ae##n##_script_eval, ae##n##_rl_hook_stats, ae##n##_inj_target_alive, nil, 0 }
static engine gE[] = { E(1), E(2), E(3) };
enum { NE = sizeof gE / sizeof *gE };
static engine *gNow; static BOOL gBusy;
static engine *engine_of(NSString *bundle) { for (int i = 0; i < NE; i++) if (gE[i].bundle && *gE[i].ready && [gE[i].bundle isEqualToString:bundle] && gE[i].alive()) return &gE[i]; return NULL; }
BOOL app_is_running_tweaks(NSString *bundle) { return engine_of(bundle) != NULL; }
static void release_engine(NSString *bundle) {
    for (int i = 0; i < NE; i++) if (gE[i].bundle && [gE[i].bundle isEqualToString:bundle]) { gE[i].used = 0; gE[i].bundle = nil; if (gNow == &gE[i]) gNow = NULL; }
}

// ---------------- 本机扫描：不经过 SpringBoard ----------------
// 原来每个 App 要往 SpringBoard 打三次跨进程调用（bundle / 可执行名 / 名字），一百多个 App 就是几百次往返，
// 十几秒才出列表，没注入内核时还是空的。现在直接读 /var/containers/Bundle 的 Info.plist，毫秒级。
static NSArray<TargetApp *> *gApps;
static NSDictionary<NSString *, NSString *> *gContainers;

static NSString *apps_cache_path(void) {
    static NSString *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *d = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES)[0] stringByAppendingPathComponent:@"scan"];
        [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        p = [d stringByAppendingPathComponent:@"apps.plist"];
    });
    return p;
}

static NSDictionary<NSString *, NSString *> *containers_map(void) {
    if (gContainers) return gContainers;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *root = @"/var/mobile/Containers/Data/Application";
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *u in [fm contentsOfDirectoryAtPath:root error:nil]) {
        NSString *meta = [[root stringByAppendingPathComponent:u] stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
        NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:meta];
        NSString *bid = [m isKindOfClass:NSDictionary.class] ? m[@"MCMMetadataIdentifier"] : nil;
        if (bid.length) out[bid] = [root stringByAppendingPathComponent:u];
    }
    gContainers = out;
    return gContainers;
}

static NSString *icon_path_in(NSString *bundlePath, NSDictionary *info) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *cands = [NSMutableArray array];
    id icons = [info[@"CFBundleIcons"] isKindOfClass:NSDictionary.class] ? info[@"CFBundleIcons"][@"CFBundlePrimaryIcon"] : nil;
    NSArray *names = [icons isKindOfClass:NSDictionary.class] ? icons[@"CFBundleIconFiles"] : nil;
    if (![names isKindOfClass:NSArray.class] || !names.count) names = info[@"CFBundleIconFiles"];
    if ([names isKindOfClass:NSArray.class]) for (id base in names) {
        if (![base isKindOfClass:NSString.class]) continue;
        [cands addObject:base];
        [cands addObject:[base stringByAppendingString:@"@2x.png"]];
        [cands addObject:[base stringByAppendingString:@"@3x.png"]];
        [cands addObject:[base stringByAppendingString:@".png"]];
    }
    NSString *best = nil; long long bestSize = -1;
    for (NSString *c in cands) {
        NSString *p = [bundlePath stringByAppendingPathComponent:c];
        NSDictionary *at = [fm attributesOfItemAtPath:p error:nil];
        if (!at) continue;
        long long sz = [at[NSFileSize] longLongValue];
        if (sz > bestSize) { bestSize = sz; best = p; }
    }
    if (best) return best;
    for (NSString *f in [fm contentsOfDirectoryAtPath:bundlePath error:nil]) {      // 兜底：包里最大的图标 png
        NSString *low = [f lowercaseString];
        if (![low hasSuffix:@".png"]) continue;
        if (![low hasPrefix:@"appicon"] && ![low containsString:@"icon"]) continue;
        NSString *p = [bundlePath stringByAppendingPathComponent:f];
        NSDictionary *at = [fm attributesOfItemAtPath:p error:nil];
        if (!at) continue;
        long long sz = [at[NSFileSize] longLongValue];
        if (sz > bestSize) { bestSize = sz; best = p; }
    }
    return best;
}

static NSArray<TargetApp *> *scan_now(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary<NSString *, NSString *> *containers = containers_map();
    NSString *root = @"/var/containers/Bundle/Application";
    NSString *selfID = NSBundle.mainBundle.bundleIdentifier;
    for (NSString *u in [fm contentsOfDirectoryAtPath:root error:nil]) {
        NSString *dir = [root stringByAppendingPathComponent:u];
        for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![item hasSuffix:@".app"]) continue;
            NSString *path = [dir stringByAppendingPathComponent:item];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
            if (![info isKindOfClass:NSDictionary.class]) continue;
            NSString *bundle = info[@"CFBundleIdentifier"], *exe = info[@"CFBundleExecutable"];
            if (![bundle isKindOfClass:NSString.class] || !bundle.length || ![exe isKindOfClass:NSString.class] || !exe.length || [bundle isEqualToString:selfID]) continue;
            NSString *type = info[@"CFBundlePackageType"];
            if ([type isKindOfClass:NSString.class] && type.length && ![type isEqualToString:@"APPL"]) continue;
            TargetApp *a = [TargetApp new];
            a.bundle = bundle; a.executable = exe; a.path = path; a.container = containers[bundle];
            id dn = info[@"CFBundleDisplayName"], bn = info[@"CFBundleName"];
            a.name = [dn isKindOfClass:NSString.class] && [dn length] ? dn : [bn isKindOfClass:NSString.class] && [bn length] ? bn : bundle;
            a.iconPath = icon_path_in(path, info);
            [out addObject:a];
        }
    }
    return [out sortedArrayUsingComparator:^NSComparisonResult(TargetApp *x, TargetApp *y) { return [x.name localizedCaseInsensitiveCompare:y.name]; }];
}

static void save_apps(NSArray<TargetApp *> *apps) {
    NSMutableArray *d = [NSMutableArray array];
    for (TargetApp *a in apps) [d addObject:@{ @"b": a.bundle ?: @"", @"n": a.name ?: a.bundle ?: @"", @"e": a.executable ?: @"",
                                              @"p": a.path ?: @"", @"c": a.container ?: @"", @"i": a.iconPath ?: @"" }];
    [d writeToFile:apps_cache_path() atomically:YES];
}

static NSArray<TargetApp *> *load_apps(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in [NSArray arrayWithContentsOfFile:apps_cache_path()]) {
        if (![d isKindOfClass:NSDictionary.class] || ![d[@"b"] length]) continue;
        TargetApp *a = [TargetApp new];
        a.bundle = d[@"b"]; a.name = [d[@"n"] length] ? d[@"n"] : d[@"b"]; a.executable = d[@"e"];
        a.path = d[@"p"]; a.container = d[@"c"]; a.iconPath = d[@"i"];
        [out addObject:a];
    }
    return out;
}

NSArray<TargetApp *> *app_list(void) {
    @synchronized ([TargetApp class]) { if (!gApps) gApps = load_apps(); return gApps ?: @[]; }
}

void app_scan(void (^done)(NSArray<TargetApp *> *apps)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool {
        NSArray<TargetApp *> *fresh = scan_now();
        save_apps(fresh);
        @synchronized ([TargetApp class]) { gApps = fresh; }
        dispatch_async(dispatch_get_main_queue(), ^{ rl_log(@"[APPS] 扫到 %lu 个应用", (unsigned long)fresh.count); if (done) done(fresh); });
    } });
}

NSString *app_container(NSString *bundle) {
    if (!bundle.length) return nil;
    for (TargetApp *a in app_list()) if ([a.bundle isEqualToString:bundle] && a.container.length) return a.container;
    return containers_map()[bundle];
}

static NSString *payload_file(NSString *bundle) {
    NSString *c = app_container(bundle);
    return c.length ? [[c stringByAppendingPathComponent:@"tmp"] stringByAppendingPathComponent:@"libHeiTaoA.dylib"] : nil;
}

BOOL app_payload_installed(NSString *bundle) {
    NSString *p = payload_file(bundle);
    return p.length && [NSFileManager.defaultManager fileExistsAtPath:p];
}

BOOL app_payload_running(NSString *bundle) { return app_is_running_tweaks(bundle); }

// ---------------- SpringBoard 那边的信息（只在真正注入时用） ----------------
@interface NSObject (AppInjectRemote)
+ (id)defaultWorkspace; - (NSArray *)allInstalledApplications; + (id)applicationProxyForIdentifier:(NSString *)i;
- (NSString *)applicationIdentifier; - (NSString *)localizedName; - (NSString *)bundleExecutable; - (NSURL *)bundleURL; - (NSURL *)dataContainerURL; - (NSString *)applicationType;
+ (id)sharedInstance; - (id)applicationWithBundleIdentifier:(NSString *)i; - (id)processState; - (int)pid;
- (BOOL)launchApplicationWithIdentifier:(NSString *)i suspended:(BOOL)s;
@end
static TargetApp *describe(id proxy) {
    NSString *bundle = [proxy applicationIdentifier], *exe = [proxy bundleExecutable]; if (!bundle.length || !exe.length) return nil;
    TargetApp *a = [TargetApp new]; a.bundle = bundle; a.executable = exe; a.name = [proxy localizedName] ?: bundle; return a;
}
static void locations(TargetApp *a) {       // the two paths, asked for only when they are needed
    id proxy = [(id)rl_getClass("LSApplicationProxy") applicationProxyForIdentifier:a.bundle];
    NSString *(^path)(id) = ^NSString *(id url) { NSString *p = url ? ((NSString *(*)(id, SEL))objc_msgSend)(url, @selector(path)) : nil; return p.length && ![p hasPrefix:@"/private"] ? [@"/private" stringByAppendingString:p] : p; };
    a.path = path([proxy bundleURL]); a.container = path([proxy dataContainerURL]);
}
static int pid_of(NSString *bundle) {
    @try { id state = [[[(id)rl_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bundle] processState]; return state ? [state pid] : 0; } @catch (id e) { return 0; }
}
static void open_app(NSString *bundle, BOOL behind) {
    @try { [(id)[(id)rl_getClass("UIApplication") sharedApplication] launchApplicationWithIdentifier:bundle suspended:behind]; } @catch (id e) { rl_log(@"[APPS] opening %@: %@", bundle, e); }
}
static int is_arm64e(NSString *file) {      // apps from the App Store are arm64: their pointers carry no signatures
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:file]; NSData *d = [h readDataUpToLength:4096 error:nil]; if (d.length < 32) return 0;
    const struct mach_header_64 *m = d.bytes; if (m->magic == MH_MAGIC_64) return (m->cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E;
    const struct fat_header *f = d.bytes; if (OSSwapBigToHostInt32(f->magic) != FAT_MAGIC) return 0;
    const struct fat_arch *a = (const void *)(f + 1); for (uint32_t i = 0; i < OSSwapBigToHostInt32(f->nfat_arch) && i < 8; i++)
        if (OSSwapBigToHostInt32(a[i].cputype) == CPU_TYPE_ARM64 && (OSSwapBigToHostInt32(a[i].cpusubtype) & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E) return 1;
    return 0;
}

// ---- 黑桃A payload ----
static void install_payload(NSString *container) {
    NSString *src = [[NSBundle mainBundle] pathForResource:@"libHeiTaoA" ofType:@"dylib"];
    if (!src) { rl_log(@"[HA] payload missing in bundle"); return; }
    NSData *d = [NSData dataWithContentsOfFile:src];
    if (!d.length) { rl_log(@"[HA] payload read failed"); return; }
    NSString *tmp = [container stringByAppendingPathComponent:@"tmp"];
    [[NSFileManager defaultManager] createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *out = [tmp stringByAppendingPathComponent:@"libHeiTaoA.dylib"];
    NSError *err = nil;
    BOOL ok = [d writeToFile:out options:NSDataWritingAtomic error:&err];
    rl_log(@"[HA] payload -> %@ : %s %@", out, ok ? "ok" : "fail", err ?: @"");
}

void app_remove_payload(NSString *bundle, void (^done)(NSString *error)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool {
        NSString *err = nil;
        int pid = pid_of(bundle);
        if (pid > 0) rl_c("kill", 2, (uint64_t)pid, (uint64_t)SIGKILL);
        usleep(700000);
        NSString *p = payload_file(bundle);
        if (p.length) {
            [NSFileManager.defaultManager removeItemAtPath:p error:nil];
            if ([NSFileManager.defaultManager fileExistsAtPath:p]) err = @"插件文件删不掉，请再试一次";
        } else err = @"找不到这个应用的目录";
        release_engine(bundle);
        rl_log(@"[HA] removed %@ (pid %d, %@)", bundle, pid, p ?: @"no container");
        dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(err); });
    } });
}

// ---------------- entering an app ----------------
static void kernel_part(void) { int r = gNow->bootstrap(); app_log(r == 2 ? "[APPS] the app's threads are prepared" : "[APPS] the app could not be prepared"); }
static NSString *enter(NSString *bundle) {
    if (!g_rl_ready) return @"内核还没准备好，等状态变成「已就绪」再点注入";
    if (engine_of(bundle)) { open_app(bundle, NO); return nil; }
    engine *e = NULL; for (int i = 0; i < NE && !e; i++) if (!gE[i].used) e = &gE[i];
    if (!e) return @"这次已经注入过太多应用了，关掉本 App 重开再试";
    TargetApp *a = nil; @try { a = describe([(id)rl_getClass("LSApplicationProxy") applicationProxyForIdentifier:bundle]); if (a) locations(a); } @catch (id x) { rl_log(@"[APPS] %@: %@", bundle, x); }
    if (!a.path.length || !a.container.length) return @"找不到这个应用的路径";
    install_payload(a.container);
    if (!pid_of(bundle)) {          // it has to run, asleep behind this app
        rl_log(@"[APPS] starting %@ in the background", a.name); open_app(bundle, YES);
        for (int i = 0; i < 40 && !pid_of(bundle); i++) usleep(250000);
        if (!pid_of(bundle)) return @"应用没能启动，先手动打开它一次再回来注入";
        sleep(4);
    }
    int e64 = is_arm64e([a.path stringByAppendingPathComponent:a.executable]);
    rl_log(@"[APPS] entering %@ (%@, pid %d, %s)", a.name, bundle, pid_of(bundle), e64 ? "arm64e" : "arm64");
    e->used = 1; gNow = e; e->bundle = CFBridgingRelease(CFRetain((__bridge CFTypeRef)[bundle copy])); static NSMutableArray *kept; if (!kept) kept = [NSMutableArray array]; [kept addObject:e->bundle];
    e->set_target(a.executable, bundle, a.container, e64); *e->armed = 0;
    // The app stands still while its threads are looked at: a thread that ends in that time leaves freed memory behind, and
    // reading that is a kernel panic (three of them on 31 Dec 2026, in apps that had just been started).
    int pid = pid_of(bundle); if (!pid || (int)rl_c("kill", 2, (uint64_t)pid, (uint64_t)SIGSTOP)) { e->used = 0; e->bundle = nil; return @"这个应用准备不起来，关掉它再试一次"; }
    usleep(300000); kernel_run(kernel_part);
    if ((int)rl_c("kill", 2, (uint64_t)pid, (uint64_t)SIGCONT)) rl_log(@"[APPS] %@ could not be woken again: close it", a.name);
    if (!*e->armed) { e->used = 0; e->bundle = nil; return @"这个应用准备不起来，关掉它再试一次"; }
    open_app(bundle, NO);           // its threads run again and one of them calls in
    if (e->channel() || e->start()) return @"没能连上这个应用，关掉它再试一次";
    rl_log(@"[APPS] === tweaks run in %@ ===", a.name); return nil;
}
void app_inject(NSString *bundle, void (^done)(NSString *)) {
    if (gBusy) { if (done) done(@"正在处理另一个应用，等它完成"); return; } gBusy = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool {
        NSString *error = enter(bundle); if (error) rl_log(@"[APPS] %@: %@", bundle, error);
        dispatch_async(dispatch_get_main_queue(), ^{ gBusy = NO; if (done) done(error); }); } });
}

// ---------------- the tweaks ----------------
static NSString *app_of(NSDictionary *p) { id a = p[@"app"]; return [a isKindOfClass:NSString.class] && [a length] ? a : nil; }
NSArray<NSDictionary *> *app_tweaks(NSString *bundle) {
    NSMutableArray *a = [NSMutableArray array]; for (NSDictionary *p in sources_installed()) if ([app_of(p) isEqualToString:bundle] && rl_device_fits(p[@"only"])) [a addObject:p]; return a;
}
void tweak_script_set_active(NSString *identifier, BOOL on) {
    NSString *app = app_of(sources_installed_package(identifier)); if (!app) { script_set_active(identifier, on); return; }
    engine *e = engine_of(app); if (e) e->set_active(identifier, on);
}
BOOL tweak_script_is_running(NSString *identifier) {
    NSString *app = app_of(sources_installed_package(identifier)); if (!app) return script_is_running(identifier);
    engine *e = engine_of(app); return e && e->is_running(identifier);
}
NSString *app_eval(NSString *code) { return gNow && *gNow->ready ? gNow->eval(code) : @"no app entered"; }
NSString *app_hook_stats(void) { return gNow && *gNow->ready ? gNow->stats() : @"no app entered"; }
