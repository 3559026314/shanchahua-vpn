// 注入补丁：只给「早已编译好的」VPN 扩展进程加两件事，原代码一行不改。
//  1) 扩展把路由交给系统前，把下面这批 IP 段追加进 includedRoutes（等于"只加 IP"）
//  2) 扩展自己开出去的 socket 绑物理网卡，避免大段路由造成的"自己连自己"回环
#import <Foundation/Foundation.h>
#import <NetworkExtension/NetworkExtension.h>
#import <objc/runtime.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <net/if.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <string.h>
#import <dlfcn.h>
#import <stdlib.h>

static const char *kCIDR[] = {
    "50.0.0.0/7",  "52.0.0.0/6",  "56.0.0.0/6",  "60.0.0.0/7",  "62.0.0.0/7",
    "64.0.0.0/4",  "80.0.0.0/8",
    "101.0.0.0/8", "102.0.0.0/7", "104.0.0.0/5", "112.0.0.0/5", "120.0.0.0/6",
    "124.0.0.0/7", "126.0.0.0/8",
    "128.0.0.0/4", "144.0.0.0/6", "148.0.0.0/7", "150.0.0.0/8",
    "173.0.0.0/8", "174.0.0.0/7", "176.0.0.0/6", "180.0.0.0/6", "184.0.0.0/7",
    "186.0.0.0/7", "188.0.0.0/7", "190.0.0.0/8",
    "200.0.0.0/6", "204.0.0.0/6", "208.0.0.0/5", "216.0.0.0/5"
};
static const int kCIDRCount = (int)(sizeof(kCIDR) / sizeof(kCIDR[0]));

static NSString *maskForPrefix(int p) {
    if (p <= 0) return @"0.0.0.0";
    if (p >= 32) return @"255.255.255.255";
    uint32_t m = (p == 0) ? 0 : (0xFFFFFFFFu << (32 - p));
    return [NSString stringWithFormat:@"%u.%u.%u.%u",
            (m >> 24) & 0xFF, (m >> 16) & 0xFF, (m >> 8) & 0xFF, m & 0xFF];
}

// ---------- 物理网卡序号 ----------
static int gIfIndex = -1;
static int physicalIndex(void) {
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) != 0 || ifa == NULL) return -1;
    int best = -1;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
        const char *n = p->ifa_name;
        if (!n) continue;
        if (strncmp(n, "utun", 4) == 0 || strncmp(n, "ipsec", 5) == 0 ||
            strncmp(n, "lo", 2) == 0 || strncmp(n, "gif", 3) == 0 ||
            strncmp(n, "stf", 3) == 0) continue;
        int idx = (int)if_nametoindex(n);
        if (idx <= 0) continue;
        if (strncmp(n, "en", 2) == 0 || strncmp(n, "pdp_ip", 6) == 0) {
            freeifaddrs(ifa);
            return idx;
        }
        if (best < 0) best = idx;
    }
    freeifaddrs(ifa);
    return best;
}

static void bindToPhysical(int fd) {
    if (fd < 0) return;
    if (gIfIndex <= 0) gIfIndex = physicalIndex();
    if (gIfIndex <= 0) return;
    int idx = gIfIndex;
    if (setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx)) != 0) {
        // 网卡切换后序号会变：重查一次再试
        gIfIndex = physicalIndex();
        idx = gIfIndex;
        if (idx > 0)
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx));
    }
}

// ---------- 1) 拦截 connect：出网 socket 先绑物理网卡 ----------
static int (*gOrigConnect)(int, const struct sockaddr *, socklen_t) = NULL;
static int myConnect(int fd, const struct sockaddr *addr, socklen_t len) {
    if (addr && addr->sa_family == AF_INET && len >= (socklen_t)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
        uint32_t a = ntohl(sin->sin_addr.s_addr);
        unsigned o1 = (a >> 24) & 0xFF;
        // 回环 / 未指定 / 组播 不绑（否则会连不上本机服务）
        if (o1 != 127 && o1 != 0 && o1 < 224) bindToPhysical(fd);
    }
    return gOrigConnect(fd, addr, len);
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} gInterposings[] __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)myConnect, (const void *)connect },
};

// ---------- 2) 拦截"设置隧道网络参数"：追加 IP 段 ----------
typedef void (*SetSettingsIMP)(id, SEL, NEPacketTunnelNetworkSettings *, void (^)(NSError *));
static SetSettingsIMP gOrigSet[8];
static int gOrigCount = 0;

static void appendRoutes(NEPacketTunnelNetworkSettings *settings) {
    if (!settings) return;
    NEIPv4Settings *v4 = settings.IPv4Settings;
    if (!v4) return;
    NSArray<NEIPv4Route *> *cur = v4.includedRoutes;
    NSMutableArray<NEIPv4Route *> *all =
        [NSMutableArray arrayWithCapacity:(cur.count + kCIDRCount)];
    if (cur.count) [all addObjectsFromArray:cur];
    for (int i = 0; i < kCIDRCount; i++) {
        NSString *cidr = [NSString stringWithUTF8String:kCIDR[i]];
        NSArray<NSString *> *seg = [cidr componentsSeparatedByString:@"/"];
        if (seg.count != 2) continue;
        NSString *mask = maskForPrefix([seg[1] intValue]);
        NEIPv4Route *r = [[NEIPv4Route alloc] initWithDestinationAddress:seg[0]
                                                             subnetMask:mask];
        if (r) [all addObject:r];
    }
    v4.includedRoutes = all;
}

static void mySetTunnelSettingsAt(id self, SEL _cmd, NEPacketTunnelNetworkSettings *settings,
                                 void (^completion)(NSError *), int slot) {
    @try {
        appendRoutes(settings);
    } @catch (NSException *e) {
        NSLog(@"[inject] append routes failed: %@", e);
    }
    if (slot >= 0 && slot < gOrigCount && gOrigSet[slot])
        gOrigSet[slot](self, _cmd, settings, completion);
}

static void mySetTunnelSettings0(id s, SEL c, id a, id b) { mySetTunnelSettingsAt(s, c, a, b, 0); }
static void mySetTunnelSettings1(id s, SEL c, id a, id b) { mySetTunnelSettingsAt(s, c, a, b, 1); }

static void installHookOn(Class cls) {
    SEL sel = NSSelectorFromString(@"setTunnelNetworkSettings:completionHandler:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (gOrigCount >= 2) return;
    IMP target = (IMP)(gOrigCount == 0 ? mySetTunnelSettings0 : mySetTunnelSettings1);
    IMP old = class_replaceMethod(cls, sel, target, method_getTypeEncoding(m));
    if (!old) old = method_getImplementation(m);
    gOrigSet[gOrigCount++] = (SetSettingsIMP)old;
    NSLog(@"[inject] hooked %@ (orig=%p)", NSStringFromClass(cls), old);
}

static void installHooks(void) {
    Class base = NSClassFromString(@"NEPacketTunnelProvider");
    if (base) installHookOn(base);
    // 我们的扩展类是 Swift 子类，如果它自己重写了这个方法，也要挂上
    int n = objc_getClassList(NULL, 0);
    if (n > 0) {
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)n);
        n = objc_getClassList(list, n);
        for (int i = 0; i < n; i++) {
            Class c = list[i];
            if (!c || c == base) continue;
            Class s = class_getSuperclass(c);
            while (s) {
                if (s == base) { installHookOn(c); break; }
                s = class_getSuperclass(s);
            }
            if (gOrigCount >= 2) break;
        }
        free(list);
    }
}

__attribute__((constructor)) static void patch_init(void) {
    gOrigConnect = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_DEFAULT, "connect");
    installHooks();
}
