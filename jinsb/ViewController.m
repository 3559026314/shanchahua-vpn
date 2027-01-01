//  ViewController.m - 只留日志和「准备内核」这件事；界面在 AppsUI.m。
#include <stdatomic.h>
#include <sys/mount.h>
#import "ViewController.h"
#import "Prefs.h"

#import "Kernel.h"
extern int inject_bootstrap(void);  // Inject.m
#import "Bridge.h"
#include <fcntl.h>
#include <string.h>
#include <time.h>
#include <mach/mach.h>
#include <objc/message.h>
extern int g_inj_local; extern int inject_local(void); extern int g_inj_ready;
static void inject_hook(void) { int r = inject_bootstrap(); app_log(r == 2 ? "[INJ] RESULT: target threads armed" : r ? "[INJ] RESULT: bootstrap failed" : "[INJ] RESULT: SpringBoard call channel ready"); }

#include <pthread.h>
#include <sys/stat.h>
#define LOG_MAX 4000000
NSString *const AppLogDidChange = @"AppLogDidChange";
static NSMutableString *gLog; static FILE *gLogFile;
static NSString *Docs(void) { return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject; }
void app_log(const char *line) {
    static dispatch_once_t once; dispatch_once(&once, ^{ gLog = [NSMutableString string]; });
    static pthread_mutex_t fl = PTHREAD_MUTEX_INITIALIZER; pthread_mutex_lock(&fl);
    if (gLogFile && ftell(gLogFile) > LOG_MAX) { fclose(gLogFile); gLogFile = NULL; }
    if (!gLogFile) {        // a log that has grown too large becomes jinsb_log_old.txt, in place of the one before it
        NSString *f = [Docs() stringByAppendingPathComponent:@"jinsb_log.txt"]; struct stat st;
        if (!stat(f.fileSystemRepresentation, &st) && st.st_size > LOG_MAX) rename(f.fileSystemRepresentation, [Docs() stringByAppendingPathComponent:@"jinsb_log_old.txt"].fileSystemRepresentation);
        gLogFile = fopen(f.fileSystemRepresentation, "a"); if (gLogFile) fseek(gLogFile, 0, SEEK_END); }
    // lines of the injection are forced to disk: after a kernel panic they are the only record of how far it got
    if (gLogFile) {         // the time, once a minute, on a line of its own
        time_t now = time(NULL); static _Atomic long last; long m = now / 60;
        if (atomic_exchange(&last, m) != m) { struct tm tm; localtime_r(&now, &tm); char t[48]; strftime(t, sizeof t, "[TIME] %Y-%m-%d %H:%M", &tm); fprintf(gLogFile, "%s\n", t); } }
    if (gLogFile) { fprintf(gLogFile, "%s\n", line); fflush(gLogFile); if (!strncmp(line, "[INJ]", 5) || !strncmp(line, "[HOOK]", 6) || !strncmp(line, "[K]", 3) || !strncmp(line, "===", 3)) fcntl(fileno(gLogFile), F_FULLFSYNC); }
    pthread_mutex_unlock(&fl);
    NSLog(@"[jinsb] %s", line);
    NSString *s = [NSString stringWithUTF8String:line] ?: @"(non-utf8 line)";
    @synchronized (gLog) { [gLog appendFormat:@"%@\n", s]; if (gLog.length > 1500000) [gLog deleteCharactersInRange:NSMakeRange(0, 500000)]; }
    dispatch_async(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:AppLogDidChange object:nil]; });
}
NSString *app_log_text(void) { if (!gLog) return @""; @synchronized (gLog) { return [gLog copy]; } }

@implementation ViewController
@end

@implementation MainViewController { BOOL _busy; void (^_done)(void); }
+ (instancetype)shared { static MainViewController *c; static dispatch_once_t once; dispatch_once(&once, ^{ c = [self new]; }); return c; }
- (BOOL)busy { return _busy; }
- (void)injectThen:(void (^)(void))done { void (^before)(void) = _done; _done = ^{ if (before) before(); done(); }; [self inject]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    // A suspended app cannot answer hooks and SpringBoard's main thread would hang in the next hooked call: without a
    // keep-alive assertion the hooks leave when the app goes to the background and come back with it.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if (g_rl_ready && !g_rl_keepalive && !g_inj_local) { app_log("[HOOK] going to the background without keep-alive: hooks removed until the app is opened again"); rl_hooks_remove_all(); } }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if (g_rl_ready && !g_rl_keepalive && !g_inj_local) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ rl_hooks_install_pending(); }); }];
    NSArray *args = NSProcessInfo.processInfo.arguments;
    { extern const void *_dyld_get_shared_cache_range(size_t *length); size_t len = 0; const void *b = _dyld_get_shared_cache_range(&len);
      rl_log(@"[INJ] jinsb %@, shared cache: 0x%llx (slide 0x%llx, %zu MB)", [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"], (uint64_t)b, (uint64_t)b - 0x180000000ull, len >> 20); }
    if ([args containsObject:@"inject"]) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self inject]; });
}
- (void)inject {
    if (g_rl_ready) { void (^done)(void) = _done; _done = nil; if (done) done(); return; }   // 已经就绪，不必再来一次
    if (_busy) return; _busy = YES; UIApplication.sharedApplication.idleTimerDisabled = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        kernel_run(inject_hook);
        { extern int g_inj_armed, inject_target_phase2(void); if (g_inj_armed) inject_target_phase2(); }       // target mode (an ordinary app), see Inject.m
        if (g_inj_ready && !rl_start()) {
            rl_keepalive(); app_log("=== ready ===");
            rl_log(@"[INJ] 内核通道已就绪");
        } else app_log("=== done ===");
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_busy = NO;
            UIApplication.sharedApplication.idleTimerDisabled = g_rl_ready && !g_rl_keepalive;
            void (^done)(void) = self->_done; self->_done = nil; if (done) done();
        });
    });
}
@end

void jinsb_prepare(void (^done)(NSString *error)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_rl_ready) { if (done) done(nil); return; }
        MainViewController *c = MainViewController.shared; [c loadViewIfNeeded];
        [c injectThen:^{ if (done) done(g_rl_ready ? nil : @"注入通道没建立起来"); }];
    });
}

extern double g_inj_latest;       // Inject.m
// The action of the Shortcuts app (Shortcuts.swift): iOS has started the app in the background, without a window.
void inject_in_background(void (^done)(NSString *why)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        prefs_keep_copy(); MainViewController *c = MainViewController.shared;
        if (g_rl_ready) { done(nil); return; }
        app_log("[INJ] shortcut: injecting in the background");
        UIApplication *app = UIApplication.sharedApplication; __block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithName:@"inject" expirationHandler:^{ app_log("[INJ] shortcut: iOS ends the background time"); [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }];
        [c loadViewIfNeeded]; g_inj_latest = CFAbsoluteTimeGetCurrent() + 16;
        [c injectThen:^{
            g_inj_latest = 0;
            NSString *why = nil;
            if (!g_rl_ready) why = @"注入失败，打开 App 看日志";
            else if (!g_rl_keepalive && app.applicationState == UIApplicationStateBackground) { rl_hooks_remove_all(); why = @"iOS 不让 App 在后台跑，请直接打开 App"; }
            done(why); if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }
        }];
    });
}
