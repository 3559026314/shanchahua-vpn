//  AppsUI.m - 唯一的主界面：应用列表（本机秒扫）+ 单个应用的注入页。
#import "AppsUI.h"
#import "AppInject.h"
#import "ViewController.h"
#import "Prefs.h"
#import "Bridge.h"

extern int g_rl_ready;

static UIImage *icon_image(TargetApp *a) {
    static NSCache *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 400; });
    UIImage *known = [cache objectForKey:a.bundle];
    if (known) return known;
    if (!a.iconPath.length) return nil;
    UIImage *raw = [UIImage imageWithContentsOfFile:a.iconPath];
    if (!raw) return nil;
    CGSize s = CGSizeMake(38, 38);
    UIImage *small = [[[UIGraphicsImageRenderer alloc] initWithSize:s] imageWithActions:^(UIGraphicsImageRendererContext *c) {
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, s.width, s.height) cornerRadius:9] addClip];
        [raw drawInRect:CGRectMake(0, 0, s.width, s.height)];
    }];
    if (small) [cache setObject:small forKey:a.bundle];
    return small;
}

static NSString *state_text(NSString *bundle) {
    if (app_payload_running(bundle)) return @"已注入 · 插件在运行";
    if (app_payload_installed(bundle)) return @"已注入 · 游戏没打开";
    return @"未注入";
}

#pragma mark - 日志

@interface JinsbLogViewController : UIViewController
@end
@implementation JinsbLogViewController { UITextView *_tv; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"日志";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    _tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _tv.editable = NO; _tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    [self.view addSubview:_tv];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh) name:AppLogDidChange object:nil];
    [self refresh];
}
- (void)refresh {
    NSString *t = app_log_text();
    if (t.length > 60000) t = [t substringFromIndex:t.length - 60000];
    _tv.text = t;
    [_tv scrollRangeToVisible:NSMakeRange(_tv.text.length, 0)];
}
@end

#pragma mark - 应用列表

@interface AppPageController : UITableViewController
- (instancetype)initWithApp:(TargetApp *)app;
@end

@implementation AppsViewController {
    NSMutableArray<TargetApp *> *_apps;
    UILabel *_status;
    UIActivityIndicatorView *_spinner;
    BOOL _scanning, _preparing;
    NSString *_prepError;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"黑桃A";
    self.tableView.rowHeight = 58;
    [self buildHeader];
    _apps = [app_list() mutableCopy] ?: [NSMutableArray array];
    UIRefreshControl *refresh = [UIRefreshControl new];
    [refresh addTarget:self action:@selector(rescan) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"日志" style:UIBarButtonItemStylePlain target:self action:@selector(openLog)];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(onActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [self rescan];
    [self prepareKernel];
}

- (void)buildHeader {
    UIView *h = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 46)];
    _status = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, h.bounds.size.width - 60, 46)];
    _status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _status.textColor = UIColor.secondaryLabelColor;
    _status.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.center = CGPointMake(h.bounds.size.width - 28, 23);
    _spinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [h addSubview:_status]; [h addSubview:_spinner];
    self.tableView.tableHeaderView = h;
}

- (void)onActive { [self refresh]; }

- (void)openLog {
    [self.navigationController pushViewController:[JinsbLogViewController new] animated:YES];
}

- (void)prepareKernel {
    if (g_rl_ready) { [self refresh]; return; }
    _preparing = YES; _prepError = nil; [self refresh];
    __weak typeof(self) weakSelf = self;
    jinsb_prepare(^(NSString *error) {
        AppsViewController *s = weakSelf; if (!s) return;
        s->_preparing = NO; s->_prepError = error;
        [s refresh];
    });
}

- (void)rescan {
    if (_scanning) { [self.refreshControl endRefreshing]; return; }
    _scanning = YES; [self refresh];
    __weak typeof(self) weakSelf = self;
    app_scan(^(NSArray<TargetApp *> *apps) {
        AppsViewController *s = weakSelf; if (!s) return;
        s->_scanning = NO;
        s->_apps = [apps mutableCopy] ?: [NSMutableArray array];
        [s.refreshControl endRefreshing];
        [s refresh];
    });
}

- (void)refresh {
    if (_scanning || _preparing) [_spinner startAnimating]; else [_spinner stopAnimating];
    if (g_rl_ready) _status.text = [NSString stringWithFormat:@"已就绪 · %lu 个应用", (unsigned long)_apps.count];
    else if (_prepError) _status.text = [NSString stringWithFormat:@"内核没准备好：%@（下拉刷新重试）", _prepError];
    else _status.text = _scanning ? @"正在扫描应用…" : @"正在准备内核…";
    [self.tableView reloadData];
}

- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refresh]; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return _apps.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    TargetApp *a = _apps[ip.row];
    cell.textLabel.text = a.name;
    cell.detailTextLabel.text = state_text(a.bundle);
    cell.detailTextLabel.textColor = app_payload_installed(a.bundle) ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
    cell.imageView.image = icon_image(a);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    [self.navigationController pushViewController:[[AppPageController alloc] initWithApp:_apps[ip.row]] animated:YES];
}

@end

#pragma mark - 单个应用

@implementation AppPageController {
    TargetApp *_app;
    BOOL _busy;
}

- (instancetype)initWithApp:(TargetApp *)app {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) { _app = app; self.title = app.name; }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UIView *h = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 92)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:icon_image(_app)];
    icon.frame = CGRectMake(16, 16, 60, 60);
    icon.layer.cornerRadius = 14; icon.clipsToBounds = YES;
    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(88, 26, h.bounds.size.width - 104, 24)];
    name.text = _app.name; name.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline]; name.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UILabel *bid = [[UILabel alloc] initWithFrame:CGRectMake(88, 48, h.bounds.size.width - 104, 18)];
    bid.text = _app.bundle; bid.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    bid.textColor = UIColor.secondaryLabelColor; bid.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [h addSubview:icon]; [h addSubview:name]; [h addSubview:bid];
    self.tableView.tableHeaderView = h;
}

- (void)reload { [self.tableView reloadData]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return _busy ? 0 : 1; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return s ? @"移除" : @"注入"; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (!s) return nil;
    return [NSString stringWithFormat:@"当前状态：%@\n注入后请保持本 App 在后台运行，插件会一直留在游戏里；移除会先结束游戏再删掉插件文件，重新打开游戏就恢复原样。", state_text(_app.bundle)];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.textAlignment = NSTextAlignmentCenter;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    if (!ip.section) {
        cell.textLabel.text = app_payload_installed(_app.bundle) ? @"重新注入" : @"注入插件";
        cell.textLabel.textColor = self.view.tintColor;
    } else {
        cell.textLabel.text = @"移除注入插件";
        cell.textLabel.textColor = UIColor.systemRedColor;
    }
    return cell;
}

- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    if (!_busy) return nil;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tv.bounds.size.width, 40)];
    UIActivityIndicatorView *a = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    a.center = CGPointMake(v.bounds.size.width / 2, 20); [a startAnimating]; [v addSubview:a];
    return v;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (!ip.section) [self inject]; else [self remove];
}

- (void)alert:(NSString *)title text:(NSString *)text {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:text preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)inject {
    if (_busy) return;
    if (!g_rl_ready) { [self alert:@"内核还没准备好" text:@"列表顶部显示「已就绪」之后再点注入。下拉列表可以重试。"]; return; }
    _busy = YES; [self reload];
    __weak typeof(self) weakSelf = self;
    app_inject(_app.bundle, ^(NSString *error) {
        AppPageController *s = weakSelf; if (!s) return;
        s->_busy = NO; [s reload];
        if (error) [s alert:@"注入失败" text:error];
        else [s alert:@"注入完成" text:@"插件已经载入游戏，回桌面打开游戏就能看到。别把本 App 从后台划掉。"];
    });
}

- (void)remove {
    if (_busy) return;
    _busy = YES; [self reload];
    __weak typeof(self) weakSelf = self;
    app_remove_payload(_app.bundle, ^(NSString *error) {
        AppPageController *s = weakSelf; if (!s) return;
        s->_busy = NO; [s reload];
        if (error) [s alert:@"移除失败" text:error];
        else [s alert:@"已移除" text:@"插件文件已删除，重新打开游戏就是原样。"];
    });
}

@end
