// WCAISummary.m  v0.5.0
// 微信「群聊 AI 总结」插件（自签注入版，纯运行时，不依赖 Substrate）
// 功能：聊天页一键总结最近消息（默认100条，群聊为主、私聊亦可）
//       → DeepSeek API → 总结卡片可复制/转发
// v0.3.0：修复 v0.2.0 真机点击总结闪退。真机已验证识别三路、导航栏按钮、
// 长按菜单均正常；闪退发生在调用微信内置 cmd_getChatContext 后（当时在后台
// 线程调用）。本版该接口默认禁用（设置页实验开关默认关，关时绝不调用，
// 开启也只作最后兜底），取数改走 CMessageMgr 常规历史接口并统一在主线程
// 调用（微信管理器多按主线程设计，N≤200 阻塞可控），诊断状态落盘双写、
// 启动恢复，闪退重启后复制诊断仍能看到崩溃前状态。
// v0.4.0：v0.3.0 真机取数路1/路2 已验证各得 30 条，但随后路3旧候选枚举与
// 路4页面对象图深扫时闪退。本版彻底删除枚举调用未知方法与页面深扫，取数
// 只留已验证的路1/路2（任一路取到即停）+ 本地缓存 + 实验 cmd（默认关），
// 按 LocalID/SvrID 去重，实际条数如实显示。
// v0.5.0：v0.4.0 真机总结成功（68 条），但总结页在 viewDidLoad 里读
// safeAreaInsets（此时为 0）导致标题与状态栏重叠、关闭按钮被电池图标
// 压住无法返回；设置页同样固定 y 偏移。本版两页都改到
// viewDidLayoutSubviews 里按真实安全区布局，关闭按钮放大点击区并加下拉
// 关闭手势兜底；Markdown **加粗**/#标题 渲染为富文本，复制/转发用去
// 星号纯文本；提示词改为只在关键处标提出人。
// 诊断只带结构（类名/字段名/类型/条数/签名），不带消息内容与隐私。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>

static NSString *const kWCAIVersion = @"0.5.0";

#pragma mark - 基础工具（全部异常保护，读值按 ivar 偏移，不走 KVC 探测）

static id WCAIMsg(id obj, SEL sel) {
    if (!obj || !sel) return nil;
    @try { if ([obj respondsToSelector:sel]) return ((id (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (__unused id e) {}
    return nil;
}
static id WCAIMsgArg(id obj, SEL sel, id arg) {
    if (!obj || !sel) return nil;
    @try { if ([obj respondsToSelector:sel]) return ((id (*)(id, SEL, id))objc_msgSend)(obj, sel, arg); }
    @catch (__unused id e) {}
    return nil;
}
static Ivar WCAIFindIvar(id obj, const char *name) {
    if (!obj || !name) return NULL;
    Class c = [obj class];
    for (int d = 0; c && d < 8; d++, c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return iv;
        if (c == [NSObject class]) break;
    }
    return NULL;
}
static id WCAIIvar(id obj, const char *name) {
    if (!obj || !name) return nil;
    @try {
        Ivar iv = WCAIFindIvar(obj, name);
        if (!iv) return nil;
        const char *t = ivar_getTypeEncoding(iv);
        if (!t || t[0] != '@') return nil;
        return object_getIvar(obj, iv);
    } @catch (__unused id e) {}
    return nil;
}
static NSString *WCAIIvarStr(id obj, const char *name) {
    id v = WCAIIvar(obj, name);
    return ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) ? v : nil;
}
// 数字型 ivar 按偏移直读（不走 getter/KVC）
static BOOL WCAIIvarNum(id obj, const char *name, long long *out) {
    if (!obj || !name || !out) return NO;
    @try {
        Ivar iv = WCAIFindIvar(obj, name);
        if (!iv) return NO;
        const char *t = ivar_getTypeEncoding(iv);
        if (!t) return NO;
        void *ptr = (void *)((char *)(__bridge void *)obj + ivar_getOffset(iv));
        switch (t[0]) {
            case 'c': *out = *(char *)ptr; return YES;
            case 'C': *out = *(unsigned char *)ptr; return YES;
            case 's': *out = *(short *)ptr; return YES;
            case 'S': *out = *(unsigned short *)ptr; return YES;
            case 'i': *out = *(int *)ptr; return YES;
            case 'I': *out = *(unsigned int *)ptr; return YES;
            case 'l': *out = *(long *)ptr; return YES;
            case 'L': *out = (long long)*(unsigned long *)ptr; return YES;
            case 'q': *out = *(long long *)ptr; return YES;
            case 'Q': *out = (long long)*(unsigned long long *)ptr; return YES;
            case 'f': *out = (long long)*(float *)ptr; return YES;
            case 'd': *out = (long long)*(double *)ptr; return YES;
            case 'B': *out = *(BOOL *)ptr; return YES;
            default: return NO;
        }
    } @catch (__unused id e) {}
    return NO;
}

#pragma mark - 诊断日志 + 崩溃面包屑（同步落盘 fsync）

static NSString *WCAIDocsDir(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *d = dirs.firstObject;
    return d.length ? d : [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
}
static void WCAILog(NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSString *old = [ud stringForKey:@"WCAIDiagLog"] ?: @"";
        NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"MM-dd HH:mm:ss";
        NSString *all = [NSString stringWithFormat:@"%@[%@] %@\n", old,
                         [f stringFromDate:[NSDate date]], line];
        if (all.length > 24000) all = [all substringFromIndex:all.length - 24000];
        [ud setObject:all forKey:@"WCAIDiagLog"];
    } @catch (__unused id e) {}
}
static NSString *WCAIBreadcrumbPath(void) {
    return [WCAIDocsDir() stringByAppendingPathComponent:@"WCAISummary-breadcrumb.txt"];
}
static void WCAIBreadcrumb(NSString *step) {
    @try {
        if (!step.length) return;
        NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"MM-dd HH:mm:ss";
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                          [f stringFromDate:[NSDate date]], step];
        NSString *path = WCAIBreadcrumbPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([[fm attributesOfItemAtPath:path error:nil] fileSize] > 65536)
            [fm removeItemAtPath:path error:nil];
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return;
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh synchronizeFile];
        [fh closeFile];
    } @catch (__unused id e) {}
}
static NSString *WCAIBreadcrumbTail(NSUInteger maxLines) {
    @try {
        NSString *all = [NSString stringWithContentsOfFile:WCAIBreadcrumbPath()
                                                  encoding:NSUTF8StringEncoding error:nil];
        if (!all.length) return @"(无面包屑)";
        NSMutableArray *ne = [NSMutableArray array];
        for (NSString *l in [all componentsSeparatedByString:@"\n"]) if (l.length) [ne addObject:l];
        NSUInteger s = ne.count > maxLines ? ne.count - maxLines : 0;
        return [[ne subarrayWithRange:NSMakeRange(s, ne.count - s)] componentsJoinedByString:@"\n"];
    } @catch (__unused id e) { return @"(面包屑读取失败)"; }
}

#pragma mark - 设置（NSUserDefaults，Key 只存本机）

@interface WCAIStore : NSObject
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy) NSString *apiKey;
@property (nonatomic, copy) NSString *model;
@property (nonatomic, copy) NSString *baseURL;
@property (nonatomic, assign) NSInteger count;
@property (nonatomic, assign) BOOL experimentalContext; // 实验：微信内置上下文接口，默认关
+ (instancetype)shared;
- (void)save;
@end
@implementation WCAIStore
+ (instancetype)shared {
    static WCAIStore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [WCAIStore new];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        s.enabled = [ud objectForKey:@"WCAIEnabled"] ? [ud boolForKey:@"WCAIEnabled"] : YES;
        s.apiKey = [ud stringForKey:@"WCAIApiKey"] ?: @"";
        s.model = [ud stringForKey:@"WCAIModel"] ?: @"deepseek-chat";
        s.baseURL = [ud stringForKey:@"WCAIBaseURL"] ?: @"https://api.deepseek.com/chat/completions";
        NSInteger c = [ud integerForKey:@"WCAICount"];
        s.count = (c == 50 || c == 100 || c == 200) ? c : 100;
        // 默认关：v0.2.0 真机调用 cmd_getChatContext 后闪退，未显式开启绝不调用
        s.experimentalContext = [ud boolForKey:@"WCAIExperimentalContext"];
    });
    return s;
}
- (void)save {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:self.enabled forKey:@"WCAIEnabled"];
    [ud setObject:self.apiKey ?: @"" forKey:@"WCAIApiKey"];
    [ud setObject:self.model.length ? self.model : @"deepseek-chat" forKey:@"WCAIModel"];
    [ud setObject:self.baseURL.length ? self.baseURL
                  : @"https://api.deepseek.com/chat/completions" forKey:@"WCAIBaseURL"];
    [ud setInteger:self.count forKey:@"WCAICount"];
    [ud setBool:self.experimentalContext forKey:@"WCAIExperimentalContext"];
}
@end

#pragma mark - 主题（深灰玻璃 + 黄色 + 条纹字，与 WCGroupForward/WCGlass 同一套）

static BOOL WCAIIsDark(void) {
    if (@available(iOS 13.0, *))
        return [UITraitCollection currentTraitCollection].userInterfaceStyle == UIUserInterfaceStyleDark;
    return NO;
}
static UIColor *WCAIAccent(void) {
    return WCAIIsDark() ? [UIColor colorWithRed:1.0 green:0.851 blue:0.369 alpha:1]
                        : [UIColor colorWithRed:0.788 green:0.576 blue:0.0 alpha:1];
}
static UIColor *WCAITextColor(void) {
    return WCAIIsDark() ? [UIColor colorWithRed:0.961 green:0.961 blue:0.969 alpha:1]
                        : [UIColor colorWithRed:0.11 green:0.11 blue:0.12 alpha:1];
}
static UIColor *WCAISubColor(void) {
    return WCAIIsDark() ? [UIColor colorWithWhite:1 alpha:0.55]
                        : [UIColor colorWithWhite:0 alpha:0.5];
}
static UIColor *WCAIPanelColor(void) {
    return WCAIIsDark() ? [UIColor colorWithWhite:1 alpha:0.06]
                        : [UIColor colorWithWhite:1 alpha:0.72];
}
static UIColor *WCAILineColor(void) {
    return WCAIIsDark() ? [UIColor colorWithWhite:1 alpha:0.09]
                        : [UIColor colorWithWhite:0 alpha:0.07];
}
@interface WCAIGlassView : UIView @end
@implementation WCAIGlassView
+ (Class)layerClass { return [CAGradientLayer class]; }
- (void)applyTheme {
    CAGradientLayer *g = (CAGradientLayer *)self.layer;
    if (WCAIIsDark()) {
        g.colors = @[(id)[UIColor colorWithRed:0.204 green:0.204 blue:0.216 alpha:1].CGColor,
                     (id)[UIColor colorWithRed:0.149 green:0.149 blue:0.157 alpha:1].CGColor];
    } else {
        g.colors = @[(id)[UIColor colorWithRed:0.965 green:0.965 blue:0.973 alpha:1].CGColor,
                     (id)[UIColor colorWithRed:0.91 green:0.91 blue:0.925 alpha:1].CGColor];
    }
    g.startPoint = CGPointMake(0.15, 0);
    g.endPoint = CGPointMake(0.85, 1);
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) [self applyTheme];
    return self;
}
- (void)traitCollectionDidChange:(UITraitCollection *)prev {
    [super traitCollectionDidChange:prev];
    [self applyTheme];
}
@end
@interface WCAIStripedLabel : UILabel @end
@implementation WCAIStripedLabel
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:rect];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGContextSaveGState(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
    CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGFloat gap = 3.6, h = 1.4;
    for (CGFloat yy = gap - h; yy < self.bounds.size.height; yy += gap)
        CGContextFillRect(ctx, CGRectMake(0, yy, self.bounds.size.width, h));
    CGContextRestoreGState(ctx);
}
@end
static WCAIStripedLabel *WCAIStripedTitle(NSString *text, CGFloat size) {
    WCAIStripedLabel *l = [WCAIStripedLabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:UIFontWeightHeavy];
    l.textColor = WCAITextColor();
    l.backgroundColor = [UIColor clearColor];
    l.opaque = NO;
    return l;
}
static UILabel *WCAILabel(NSString *text, CGFloat size, UIFontWeight w, UIColor *color) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:w];
    l.textColor = color;
    l.backgroundColor = [UIColor clearColor];
    return l;
}
static UIView *WCAIPanel(CGFloat radius) {
    UIView *v = [UIView new];
    v.backgroundColor = WCAIPanelColor();
    v.layer.cornerRadius = radius;
    v.layer.borderWidth = 0.5;
    v.layer.borderColor = WCAILineColor().CGColor;
    v.clipsToBounds = YES;
    return v;
}

#pragma mark - 微信服务 / 联系人（真机已验证套路）

static id WCAIService(NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) return nil;
    @try {
        for (NSString *centerName in @[@"MMContext", @"MMServiceCenter"]) {
            Class svcCls = NSClassFromString(centerName);
            if (!svcCls) continue;
            id center = nil;
            for (NSString *name in @[@"defaultContext", @"sharedContext", @"context",
                                     @"defaultCenter", @"sharedInstance", @"defaultServiceCenter"]) {
                SEL sel = NSSelectorFromString(name);
                if ([(id)svcCls respondsToSelector:sel]) { center = WCAIMsg(svcCls, sel); if (center) break; }
            }
            if (center) {
                id svc = WCAIMsgArg(center, NSSelectorFromString(@"getService:"), cls);
                if (svc) return svc;
            }
        }
        for (NSString *name in @[@"sharedInstance", @"defaultCenter", @"sharedMgr", @"instance"]) {
            SEL sel = NSSelectorFromString(name);
            if ([(id)cls respondsToSelector:sel]) { id v = WCAIMsg(cls, sel); if (v) return v; }
        }
    } @catch (__unused id e) {}
    return nil;
}
static id WCAIContactByUsername(NSString *username) {
    if (!username.length) return nil;
    id mgr = WCAIService(@"CContactMgr");
    if (!mgr) return nil;
    for (NSString *name in @[@"getContactByName:", @"getContactByUserName:", @"contactWithUserName:"]) {
        id c = WCAIMsgArg(mgr, NSSelectorFromString(name), username);
        if (c) return c;
    }
    return nil;
}
static NSString *WCAIContactDisplayName(id contact) {
    if (!contact) return nil;
    for (NSString *k in @[@"m_nsRemark", @"m_nsNickName", @"m_nsChatRoomName", @"m_nsGroupName"]) {
        NSString *s = WCAIIvarStr(contact, [k UTF8String]);
        if (s.length) return s;
    }
    for (NSString *name in @[@"getContactDisplayName", @"displayName", @"getDisplayName"]) {
        id v = WCAIMsg(contact, NSSelectorFromString(name));
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    }
    return nil;
}
static NSString *WCAIDisplayNameForUsername(NSString *username) {
    if (!username.length) return @"群友";
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *hit = cache[username];
    if (hit) return hit;
    NSString *name = WCAIContactDisplayName(WCAIContactByUsername(username));
    if (!name.length) name = @"群友"; // 绝不拿原始 wxid 当名字展示/发送
    if (cache.count > 500) [cache removeAllObjects];
    cache[username] = name;
    return name;
}

#pragma mark - 消息解析（CMessageWrap 字段为真机已确认）

// 返回 {sender, content, time} 或 nil；只收文字消息 type==1
static NSDictionary *WCAIParseWrap(id wrap, NSString *chatroom) {
    if (!wrap) return nil;
    @try {
        long long type = -1;
        BOOL hasType = WCAIIvarNum(wrap, "m_uiMessageType", &type);
        if (hasType && type != 1) return nil;
        NSString *content = WCAIIvarStr(wrap, "m_nsContent");
        if (!content.length) return nil;
        if (!hasType) {
            // 无类型字段时只认带内容字段的 wrap 类，避免误收其他对象
            NSString *cn = NSStringFromClass([wrap class]);
            if (![cn containsString:@"Msg"] && ![cn containsString:@"Message"]) return nil;
        }
        NSString *from = WCAIIvarStr(wrap, "m_nsFromUsr") ?: @"";
        NSString *to = WCAIIvarStr(wrap, "m_nsToUsr") ?: @"";
        // 归属校验：from/to 任一与本群相关，或群消息正文带发送者前缀
        BOOL belongs = [from isEqualToString:chatroom] || [to isEqualToString:chatroom];
        NSString *sender = from;
        // 群聊文字正文常见格式 "wxid_xxx:\n正文"
        NSRange colon = [content rangeOfString:@":\n"];
        if ([chatroom hasSuffix:@"@chatroom"] &&
            colon.location != NSNotFound && colon.location > 0 && colon.location < 64) {
            NSString *prefix = [content substringToIndex:colon.location];
            if (![prefix containsString:@" "] && ![prefix containsString:@"\n"]) {
                sender = prefix;
                content = [content substringFromIndex:colon.location + 2];
                belongs = YES;
            }
        }
        if (!belongs && chatroom.length) return nil;
        if (!content.length) return nil;
        long long t = 0;
        WCAIIvarNum(wrap, "m_uiCreateTime", &t);
        long long localID = 0, svrID = 0;
        WCAIIvarNum(wrap, "m_uiMesLocalID", &localID);
        WCAIIvarNum(wrap, "m_n64MesSvrID", &svrID);
        return @{@"sender": sender ?: @"", @"content": content, @"time": @(t),
                 @"localID": @(localID), @"svrID": @(svrID)};
    } @catch (__unused id e) {}
    return nil;
}
static BOOL WCAIIsWrapLike(id obj) {
    if (!obj) return NO;
    return WCAIFindIvar(obj, "m_nsContent") != NULL &&
           WCAIFindIvar(obj, "m_uiMessageType") != NULL;
}

#pragma mark - 本地缓存积累（AddMsg 钩子记录群文字消息，只存本机）

static NSString *WCAICachePath(void) {
    return [WCAIDocsDir() stringByAppendingPathComponent:@"WCAISummary-cache.plist"];
}
static NSMutableDictionary *WCAICacheLoad(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:WCAICachePath()];
    return [d isKindOfClass:[NSDictionary class]] ? [d mutableCopy]
                                                   : [NSMutableDictionary dictionary];
}
static void WCAICacheAppend(NSString *chatroom, NSDictionary *msg) {
    @try {
        if (!chatroom.length || !msg) return;
        static dispatch_queue_t q;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ q = dispatch_queue_create("wcais.cache", DISPATCH_QUEUE_SERIAL); });
        dispatch_async(q, ^{
            @try {
                NSMutableDictionary *all = WCAICacheLoad();
                NSMutableArray *list = [all[chatroom] mutableCopy] ?: [NSMutableArray array];
                [list addObject:msg];
                while (list.count > 500) [list removeObjectAtIndex:0];
                all[chatroom] = list;
                [all writeToFile:WCAICachePath() atomically:YES];
            } @catch (__unused id e) {}
        });
    } @catch (__unused id e) {}
}

#pragma mark - 当前会话识别（三路，只读 ivar 偏移 / 核签名后调用）

static NSString *WCAIMaskedID(NSString *s);
static __weak UIViewController *gWCAICurrentChatVC = nil;
static NSString *gWCAICurrentChatroom = nil;   // 仅群聊时非空（兼容旧逻辑）
static NSString *gWCAICurrentUsername = nil;   // 群聊或私聊的会话 username
static BOOL gWCAICurrentIsGroup = NO;
static NSString *gWCAICurrentChatTitle = nil;
static NSString *gWCAIIdentifyReport = @"(尚未识别)";
static __weak id gWCAILastContactObject = nil;
static NSString *gWCAILastContactSource = nil;
static NSString *gWCAIContextReturnDesc = @"(尚未调用 cmd_getChatContext)";
static NSMutableArray<NSString *> *gWCAIFetchReport = nil; // 取数各路结果（落盘）
static NSString *gWCAIStateTime = nil;                     // 最近一次状态落盘时间
static NSString *gWCAIRestoredStateDesc = nil;             // 启动时恢复的上次状态摘要

#pragma mark - 诊断状态落盘（文件 + NSUserDefaults 双写，闪退重启可恢复）

static NSString *WCAIStatePath(void) {
    return [WCAIDocsDir() stringByAppendingPathComponent:@"WCAISummary-state.plist"];
}
static NSString *WCAINowStamp(void) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    return [f stringFromDate:[NSDate date]];
}
// 只存打码 username / 类型 / 标题长度 / 识别与取数结果，不存消息内容、昵称、Key
static void WCAIPersistState(void) {
    @try {
        gWCAIStateTime = WCAINowStamp();
        NSDictionary *state = @{
            @"time": gWCAIStateTime,
            @"usernameMasked": WCAIMaskedID(gWCAICurrentUsername),
            @"chatType": gWCAICurrentUsername
                ? (gWCAICurrentIsGroup ? @"群聊" : @"私聊") : @"未知",
            @"titleLength": @(gWCAICurrentChatTitle.length),
            @"identifyReport": gWCAIIdentifyReport ?: @"(尚未识别)",
            @"contextDesc": gWCAIContextReturnDesc ?: @"(无)",
            @"fetchReport": gWCAIFetchReport
                ? [gWCAIFetchReport componentsJoinedByString:@"\n"] : @"(尚未取数)",
            @"version": kWCAIVersion,
        };
        [state writeToFile:WCAIStatePath() atomically:YES];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setObject:state forKey:@"WCAIDiagState"];
        [ud synchronize];
    } @catch (__unused id e) {}
}
static void WCAIRestoreState(void) {
    @try {
        NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:WCAIStatePath()];
        if (![state isKindOfClass:[NSDictionary class]] || !state.count)
            state = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"WCAIDiagState"];
        if (![state isKindOfClass:[NSDictionary class]] || !state.count) return;
        // 种子恢复：本次尚未识别/取数时，诊断直接展示上次状态（带时间标注）
        if ([state[@"identifyReport"] isKindOfClass:[NSString class]])
            gWCAIIdentifyReport = state[@"identifyReport"];
        if ([state[@"contextDesc"] isKindOfClass:[NSString class]])
            gWCAIContextReturnDesc = state[@"contextDesc"];
        if ([state[@"fetchReport"] isKindOfClass:[NSString class]] &&
            [state[@"fetchReport"] length] &&
            ![state[@"fetchReport"] isEqualToString:@"(尚未取数)"]) {
            gWCAIFetchReport = [[state[@"fetchReport"]
                componentsSeparatedByString:@"\n"] mutableCopy];
        }
        gWCAIStateTime = state[@"time"];
        gWCAIRestoredStateDesc = [NSString stringWithFormat:
            @"状态时间 %@（版本 %@）会话 %@ 类型=%@ 标题长度=%@",
            state[@"time"] ?: @"?", state[@"version"] ?: @"?",
            state[@"usernameMasked"] ?: @"(无)", state[@"chatType"] ?: @"未知",
            state[@"titleLength"] ?: @0];
        WCAILog(@"诊断状态已恢复: %@", gWCAIRestoredStateDesc);
    } @catch (__unused id e) {}
}
// 取数每路开始/结束都记一行并立即落盘，崩在某一路也能在诊断里看到停在哪
static void WCAIFetchNote(NSString *note) {
    @try {
        if (!gWCAIFetchReport) gWCAIFetchReport = [NSMutableArray array];
        [gWCAIFetchReport addObject:[NSString stringWithFormat:@"[%@] %@",
                                     WCAINowStamp(), note]];
        while (gWCAIFetchReport.count > 40) [gWCAIFetchReport removeObjectAtIndex:0];
        WCAIPersistState();
    } @catch (__unused id e) {}
}

static BOOL WCAIIsPlausibleUsername(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length < 3 || s.length > 128) return NO;
    if ([s hasSuffix:@"@chatroom"]) return YES;
    // 私聊 username：无空白、只含字母数字与 _-@.，避免把昵称/标题误认成 username
    static NSCharacterSet *bad = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [[NSCharacterSet characterSetWithCharactersInString:
                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-@."] invertedSet];
    });
    return [s rangeOfCharacterFromSet:bad].location == NSNotFound;
}
// 从联系人对象读 username（只读字符串 ivar 偏移，不走 getter/KVC）
static NSString *WCAIUsernameFromContact(id contact) {
    if (!contact) return nil;
    NSString *candidate = nil;
    @try {
        Class c = [contact class];
        for (int d = 0; c && d < 4; d++, c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(c, &n);
            for (unsigned int i = 0; i < n; i++) {
                const char *t = ivar_getTypeEncoding(ivs[i]);
                if (!t || t[0] != '@') continue;
                id v = nil;
                @try { v = object_getIvar(contact, ivs[i]); } @catch (__unused id e) {}
                if (![v isKindOfClass:[NSString class]]) continue;
                NSString *val = v;
                if ([val hasSuffix:@"@chatroom"]) { if (ivs) free(ivs); return val; }
                NSString *name = [[NSString stringWithUTF8String:ivar_getName(ivs[i]) ?: ""]
                                  lowercaseString];
                if (!candidate && WCAIIsPlausibleUsername(val) &&
                    ([name containsString:@"username"] || [name containsString:@"usrname"] ||
                     [name containsString:@"chatname"] || [name containsString:@"talker"]))
                    candidate = val;
            }
            if (ivs) free(ivs);
            if (c == [NSObject class]) break;
        }
    } @catch (__unused id e) {}
    return candidate;
}
// 对象图深扫：找 @chatroom / 联系人对象 / 会话 username。只读对象型 ivar 偏移，
// 跳过 UIKit 对象防全图乱走，深度与访问量双限。
static void WCAIScanForUsername(id obj, int depth, NSMutableSet *seen,
                                NSMutableDictionary *result) {
    if (!obj || depth < 0 || seen.count > 1000) return;
    if (result[@"groupUsername"]) return;
    @try {
        if ([obj isKindOfClass:[NSString class]]) {
            if ([(NSString *)obj hasSuffix:@"@chatroom"]) result[@"groupUsername"] = obj;
            return;
        }
        NSValue *key = [NSValue valueWithPointer:(__bridge void *)obj];
        if ([seen containsObject:key]) return;
        [seen addObject:key];
        if ([obj isKindOfClass:[NSArray class]] || [obj isKindOfClass:[NSSet class]]) {
            NSUInteger i = 0;
            for (id el in (id<NSFastEnumeration>)obj) {
                if (++i > 50) break;
                WCAIScanForUsername(el, depth - 1, seen, result);
                if (result[@"groupUsername"]) return;
            }
            return;
        }
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSUInteger i = 0;
            for (id k in (NSDictionary *)obj) {
                if (++i > 50) break;
                id v = ((NSDictionary *)obj)[k];
                if ([v isKindOfClass:[NSString class]] &&
                    [(NSString *)v hasSuffix:@"@chatroom"]) {
                    result[@"groupUsername"] = v;
                    return;
                }
                NSString *kl = [[k description] lowercaseString];
                if (!result[@"candidateUsername"] &&
                    [v isKindOfClass:[NSString class]] && WCAIIsPlausibleUsername(v) &&
                    ([kl containsString:@"username"] || [kl containsString:@"usrname"] ||
                     [kl containsString:@"chatname"] || [kl containsString:@"talker"]))
                    result[@"candidateUsername"] = v;
                WCAIScanForUsername(v, depth - 1, seen, result);
                if (result[@"groupUsername"]) return;
            }
            return;
        }
        NSString *clsName = NSStringFromClass([obj class]);
        if ([clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"CA"] ||
            [clsName hasPrefix:@"NS"] || [clsName hasPrefix:@"_"])
            return;
        // 联系人对象：直接读其 username ivar
        if ([clsName containsString:@"Contact"]) {
            NSString *u = WCAIUsernameFromContact(obj);
            if (u) {
                result[@"contactObject"] = obj;
                result[@"contactSource"] = clsName;
                if ([u hasSuffix:@"@chatroom"]) { result[@"groupUsername"] = u; return; }
                if (!result[@"candidateUsername"]) result[@"candidateUsername"] = u;
            }
        }
        Class c = [obj class];
        for (int d = 0; c && d < 4; d++, c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(c, &n);
            for (unsigned int i = 0; i < n; i++) {
                const char *t = ivar_getTypeEncoding(ivs[i]);
                if (!t || t[0] != '@') continue;
                NSString *name = [NSString stringWithUTF8String:ivar_getName(ivs[i]) ?: ""];
                NSString *low = [name lowercaseString];
                id v = nil;
                @try { v = object_getIvar(obj, ivs[i]); } @catch (__unused id e) {}
                if (!v) continue;
                if ([v isKindOfClass:[NSString class]]) {
                    NSString *val = v;
                    if ([val hasSuffix:@"@chatroom"]) {
                        result[@"groupUsername"] = val;
                        if (ivs) free(ivs);
                        return;
                    }
                    // 非联系人对象上的 username 候选只认会话语义明确的 ivar 名，
                    // 避免把自己的 username 误认成对方
                    if (!result[@"candidateUsername"] && WCAIIsPlausibleUsername(val) &&
                        (([low containsString:@"chat"] || [low containsString:@"talker"] ||
                          [low containsString:@"session"] || [low containsString:@"contact"]) &&
                         ([low containsString:@"username"] || [low containsString:@"usrname"] ||
                          [low containsString:@"name"])))
                        result[@"candidateUsername"] = val;
                    continue;
                }
                BOOL interesting = [low containsString:@"contact"] ||
                                   [low containsString:@"session"] ||
                                   [low containsString:@"chat"] ||
                                   [low containsString:@"talker"] ||
                                   [low containsString:@"logic"] ||
                                   [low containsString:@"controller"] ||
                                   [low containsString:@"delegate"] ||
                                   [low containsString:@"model"] ||
                                   [low containsString:@"info"] ||
                                   [low containsString:@"data"];
                if (interesting) {
                    WCAIScanForUsername(v, depth - 1, seen, result);
                    if (result[@"groupUsername"]) { if (ivs) free(ivs); return; }
                }
            }
            if (ivs) free(ivs);
            if (c == [NSObject class]) break;
        }
    } @catch (__unused id e) {}
}
// 签名核对：返回类型首字符 ∈ retAllowed，各参数首字符 ∈ 对应 allowed 串
static BOOL WCAISignatureOK(id obj, SEL sel, NSString *retAllowed,
                            NSArray<NSString *> *argAllowed) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return NO;
    @try {
        NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
        if (!sig) return NO;
        if (sig.numberOfArguments != 2 + argAllowed.count) return NO;
        const char *ret = sig.methodReturnType;
        if (!ret || ![retAllowed containsString:[NSString stringWithFormat:@"%c", ret[0]]])
            return NO;
        for (NSUInteger i = 0; i < argAllowed.count; i++) {
            const char *t = [sig getArgumentTypeAtIndex:2 + i];
            if (!t || ![argAllowed[i] containsString:[NSString stringWithFormat:@"%c", t[0]]])
                return NO;
        }
        return YES;
    } @catch (__unused id e) {}
    return NO;
}
// 三路识别当前会话；结果写全局并生成诊断报告（username 打码）
static NSDictionary *WCAIIdentifyChat(UIViewController *vc) {
    NSMutableArray<NSString *> *report = [NSMutableArray array];
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    NSString *username = nil;
    @try {
        // 路①：聊天页 VC 对象图深扫（联系人对象 / @chatroom 字符串）
        if (vc) {
            WCAIScanForUsername(vc, 4, [NSMutableSet set], found);
            NSString *u = found[@"groupUsername"] ?: found[@"candidateUsername"];
            [report addObject:[NSString stringWithFormat:@"路1深扫: %@%@",
                u ? WCAIMaskedID(u) : @"无",
                found[@"contactSource"]
                    ? [NSString stringWithFormat:@"（联系人 %@）", found[@"contactSource"]]
                    : @""]];
            if (u) username = u;
        } else {
            [report addObject:@"路1深扫: 无聊天页 VC"];
        }
        // 路②a：VC getChatContactForSpecialMsg（诊断确认存在，无参返回对象）
        if (!username && vc) {
            SEL sel = NSSelectorFromString(@"getChatContactForSpecialMsg");
            if (WCAISignatureOK(vc, sel, @"@", @[])) {
                WCAIBreadcrumb(@"识别路2 调用 getChatContactForSpecialMsg");
                id contact = WCAIMsg(vc, sel);
                WCAIBreadcrumb([NSString stringWithFormat:
                    @"识别路2 getChatContact 返回 %@",
                    contact ? NSStringFromClass([contact class]) : @"nil"]);
                NSString *u = WCAIUsernameFromContact(contact);
                if (!u && contact) {
                    NSMutableDictionary *r2 = [NSMutableDictionary dictionary];
                    WCAIScanForUsername(contact, 3, [NSMutableSet set], r2);
                    u = r2[@"groupUsername"] ?: r2[@"candidateUsername"];
                }
                [report addObject:[NSString stringWithFormat:@"路2联系人接口: %@（返回 %@）",
                    u ? WCAIMaskedID(u) : @"无",
                    contact ? NSStringFromClass([contact class]) : @"nil"]];
                if (u) {
                    username = u;
                    if (contact) {
                        found[@"contactObject"] = contact;
                        found[@"contactSource"] = @"getChatContactForSpecialMsg";
                    }
                }
            } else {
                [report addObject:@"路2联系人接口: 签名不符/不存在，未调用"];
            }
        }
        // 路②b：VC cmd_getCurrentChatInfoWithGroupMemberLimit:（q 参数返回对象）
        if (!username && vc) {
            SEL sel = NSSelectorFromString(@"cmd_getCurrentChatInfoWithGroupMemberLimit:");
            if (WCAISignatureOK(vc, sel, @"@", @[@"qQlLiI"])) {
                WCAIBreadcrumb(@"识别路2 调用 cmd_getCurrentChatInfoWithGroupMemberLimit:0");
                id info = nil;
                @try {
                    info = ((id (*)(id, SEL, long long))objc_msgSend)(vc, sel, 0LL);
                } @catch (__unused id e) {}
                WCAIBreadcrumb([NSString stringWithFormat:
                    @"识别路2 cmd_getCurrentChatInfo 返回 %@",
                    info ? NSStringFromClass([info class]) : @"nil"]);
                NSString *u = nil;
                if ([info isKindOfClass:[NSString class]] && WCAIIsPlausibleUsername(info))
                    u = info;
                if (!u && info) {
                    NSMutableDictionary *r3 = [NSMutableDictionary dictionary];
                    WCAIScanForUsername(info, 4, [NSMutableSet set], r3);
                    u = r3[@"groupUsername"] ?: r3[@"candidateUsername"];
                    if (r3[@"contactObject"]) {
                        found[@"contactObject"] = r3[@"contactObject"];
                        found[@"contactSource"] = @"cmd_getCurrentChatInfo";
                    }
                }
                NSString *desc = @"nil";
                if ([info isKindOfClass:[NSString class]])
                    desc = [NSString stringWithFormat:@"NSString len=%lu",
                            (unsigned long)[info length]];
                else if ([info isKindOfClass:[NSArray class]] ||
                         [info isKindOfClass:[NSDictionary class]])
                    desc = [NSString stringWithFormat:@"%@ count=%lu",
                            NSStringFromClass([info class]), (unsigned long)[info count]];
                else if (info)
                    desc = NSStringFromClass([info class]);
                [report addObject:[NSString stringWithFormat:@"路2会话信息接口: %@（返回 %@）",
                    u ? WCAIMaskedID(u) : @"无", desc]];
                if (u) username = u;
            } else {
                [report addObject:@"路2会话信息接口: 签名不符/不存在，未调用"];
            }
        }
        // 路③：常显按钮兜底（识别不到也显示，点时再判；私聊允许总结）
        [report addObject:[NSString stringWithFormat:@"路3常显按钮: %@",
            username ? @"已识别，按钮照常显示" : @"未识别，靠常显按钮+点时判断"]];
    } @catch (NSException *e) {
        [report addObject:[NSString stringWithFormat:@"识别异常: %@", e.reason ?: e.name]];
    }
    BOOL isGroup = [username hasSuffix:@"@chatroom"];
    gWCAICurrentUsername = username;
    gWCAICurrentChatroom = isGroup ? username : nil;
    gWCAICurrentIsGroup = isGroup;
    if (vc) {
        gWCAICurrentChatVC = vc;
        if (vc.title.length) gWCAICurrentChatTitle = vc.title;
    }
    if (found[@"contactObject"]) {
        gWCAILastContactObject = found[@"contactObject"];
        gWCAILastContactSource = found[@"contactSource"];
    }
    gWCAIIdentifyReport = [report componentsJoinedByString:@"\n"];
    WCAIPersistState();
    WCAILog(@"识别结果: %@ 类型=%@", WCAIMaskedID(username),
            username ? (isGroup ? @"群聊" : @"私聊") : @"未知");
    return @{@"username": username ?: @"", @"isGroup": @(isGroup)};
}
static NSString *WCAIChatroomOfVC(UIViewController *vc) {
    NSDictionary *r = WCAIIdentifyChat(vc);
    return [r[@"isGroup"] boolValue] ? r[@"username"] : nil;
}

#pragma mark - 结构诊断（只带结构，不带内容）

static NSString *WCAIMaskedID(NSString *s) {
    if (!s.length) return @"(无)";
    if (s.length <= 6) return @"***";
    return [NSString stringWithFormat:@"%@***%@",
            [s substringToIndex:3], [s substringFromIndex:s.length - 3]];
}
// 对象 ivar 结构 dump：名/类型/值类名/条数或长度
static NSString *WCAIDumpIvars(id obj, int maxDepth) {
    NSMutableString *out = [NSMutableString string];
    if (!obj) return @"(nil)\n";
    @try {
        Class c = [obj class];
        for (int d = 0; c && d < maxDepth; d++, c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(c, &n);
            [out appendFormat:@"[%@] ivar %u 个\n", NSStringFromClass(c), n];
            for (unsigned int i = 0; i < n; i++) {
                const char *t = ivar_getTypeEncoding(ivs[i]);
                NSString *name = [NSString stringWithUTF8String:ivar_getName(ivs[i]) ?: ""];
                NSString *type = [NSString stringWithUTF8String:t ?: "?"];
                NSString *valDesc = @"";
                if (t && t[0] == '@') {
                    id v = nil;
                    @try { v = object_getIvar(obj, ivs[i]); } @catch (__unused id e) {}
                    if (!v) valDesc = @"nil";
                    else if ([v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSSet class]])
                        valDesc = [NSString stringWithFormat:@"%@ count=%lu first=%@",
                                   NSStringFromClass([v class]), (unsigned long)[v count],
                                   [v count] ? NSStringFromClass([[v anyObject] class]) : @"-"];
                    else if ([v isKindOfClass:[NSDictionary class]])
                        valDesc = [NSString stringWithFormat:@"NSDictionary count=%lu",
                                   (unsigned long)[v count]];
                    else if ([v isKindOfClass:[NSString class]])
                        valDesc = [NSString stringWithFormat:@"NSString len=%lu%@",
                                   (unsigned long)[v length],
                                   [v hasSuffix:@"@chatroom"] ? @" @chatroom" : @""];
                    else
                        valDesc = NSStringFromClass([v class]);
                }
                [out appendFormat:@"  %@ %@ = %@\n", name, type, valDesc];
            }
            if (ivs) free(ivs);
            if (c == [NSObject class]) break;
        }
    } @catch (NSException *e) {
        [out appendFormat:@"(dump 异常 %@)\n", e.reason ?: e.name];
    }
    return out;
}
// 方法清单（带签名），只留名字含关键词的
static NSString *WCAIDumpMethods(Class cls, NSArray<NSString *> *keywords, NSUInteger cap) {
    NSMutableString *out = [NSMutableString string];
    if (!cls) return @"(类不存在)\n";
    @try {
        NSMutableSet *seen = [NSMutableSet set];
        Class c = cls;
        NSUInteger shown = 0;
        for (int d = 0; c && d < 3 && shown < cap; d++, c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Method *ms = class_copyMethodList(c, &n);
            for (unsigned int i = 0; i < n && shown < cap; i++) {
                NSString *name = NSStringFromSelector(method_getName(ms[i]));
                if ([seen containsObject:name]) continue;
                NSString *low = [name lowercaseString];
                BOOL hit = NO;
                for (NSString *kw in keywords) if ([low containsString:kw]) { hit = YES; break; }
                if (!hit) continue;
                [seen addObject:name];
                char *enc = method_copyReturnType(ms[i]);
                NSMutableString *args = [NSMutableString string];
                unsigned int ac = method_getNumberOfArguments(ms[i]);
                for (unsigned int a = 2; a < ac; a++) {
                    char *at = method_copyArgumentType(ms[i], a);
                    [args appendFormat:@"%s ", at ?: "?"];
                    if (at) free(at);
                }
                [out appendFormat:@"  - (%s)%@ args[%@]\n", enc ?: "?", name, args];
                if (enc) free(enc);
                shown++;
            }
            if (ms) free(ms);
            if (c == [NSObject class]) break;
        }
        if (!shown) [out appendString:@"  (无匹配方法)\n"];
    } @catch (NSException *e) {
        [out appendFormat:@"(方法 dump 异常 %@)\n", e.reason ?: e.name];
    }
    return out;
}

#pragma mark - 取数（只走已验证接口，禁止枚举调用未知方法）

// 实验路（默认禁用）：微信内置 cmd_getChatContextWithMsgCount:onlySelf:。
// v0.2.0 真机在后台线程调用后 3 秒微信重启；仅实验开关开启时作最后兜底、
// 且在主线程调用。
// 返回可能是文本/数组/字典，全部解析；诊断只记返回类型与长度/条数，不带内容。
static void WCAIParseContextObject(id obj, NSString *username, int depth,
                                   NSMutableSet *seen, NSMutableArray *msgs,
                                   NSMutableArray<NSString *> *textParts) {
    if (!obj || depth < 0 || seen.count > 2000) return;
    @try {
        if ([obj isKindOfClass:[NSString class]]) {
            if ([(NSString *)obj length]) [textParts addObject:obj];
            return;
        }
        NSValue *key = [NSValue valueWithPointer:(__bridge void *)obj];
        if ([seen containsObject:key]) return;
        [seen addObject:key];
        if (WCAIIsWrapLike(obj)) {
            NSDictionary *m = WCAIParseWrap(obj, username);
            if (m) [msgs addObject:m];
            return;
        }
        if ([obj isKindOfClass:[NSArray class]] || [obj isKindOfClass:[NSSet class]]) {
            NSUInteger i = 0;
            for (id el in (id<NSFastEnumeration>)obj) {
                if (++i > 500) break;
                WCAIParseContextObject(el, username, depth - 1, seen, msgs, textParts);
            }
            return;
        }
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = obj;
            NSString *content = nil, *sender = @"";
            long long t = 0;
            for (id k in d) {
                NSString *kl = [[k description] lowercaseString];
                id v = d[k];
                if (!content && [v isKindOfClass:[NSString class]] &&
                    ([kl isEqualToString:@"content"] || [kl isEqualToString:@"text"] ||
                     [kl isEqualToString:@"message"] || [kl isEqualToString:@"body"]))
                    content = v;
                else if (!sender.length && [v isKindOfClass:[NSString class]] &&
                         ([kl containsString:@"sender"] || [kl containsString:@"nickname"] ||
                          [kl isEqualToString:@"name"] || [kl isEqualToString:@"from"]))
                    sender = v;
                else if ([v isKindOfClass:[NSNumber class]] &&
                         ([kl containsString:@"time"] || [kl containsString:@"timestamp"]))
                    t = [v longLongValue];
            }
            if (content.length) {
                [msgs addObject:@{@"sender": sender ?: @"", @"content": content,
                                  @"time": @(t)}];
                return;
            }
            for (id k in d) {
                NSString *kl = [[k description] lowercaseString];
                if ([kl containsString:@"message"] || [kl containsString:@"context"] ||
                    [kl containsString:@"list"] || [kl containsString:@"history"] ||
                    [kl containsString:@"data"])
                    WCAIParseContextObject(d[k], username, depth - 1, seen, msgs, textParts);
            }
            return;
        }
        // 普通对象：只深入名字像消息/上下文/列表的 ivar
        NSString *clsName = NSStringFromClass([obj class]);
        if ([clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"NS"]) return;
        Class c = [obj class];
        for (int dd = 0; c && dd < 3; dd++, c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(c, &n);
            for (unsigned int i = 0; i < n; i++) {
                const char *tp = ivar_getTypeEncoding(ivs[i]);
                if (!tp || tp[0] != '@') continue;
                NSString *low = [[NSString stringWithUTF8String:ivar_getName(ivs[i]) ?: ""]
                                 lowercaseString];
                if (![low containsString:@"msg"] && ![low containsString:@"message"] &&
                    ![low containsString:@"context"] && ![low containsString:@"list"] &&
                    ![low containsString:@"content"] && ![low containsString:@"text"])
                    continue;
                id v = nil;
                @try { v = object_getIvar(obj, ivs[i]); } @catch (__unused id e) {}
                if (v) WCAIParseContextObject(v, username, depth - 1, seen, msgs, textParts);
            }
            if (ivs) free(ivs);
            if (c == [NSObject class]) break;
        }
    } @catch (__unused id e) {}
}
static NSDictionary *WCAIFetchViaChatContext(UIViewController *vc, NSString *username,
                                             NSInteger want) {
    // 硬门禁：实验开关关时绝不调用（v0.2.0 真机调用后闪退）
    if (![WCAIStore shared].experimentalContext) {
        gWCAIContextReturnDesc = @"实验开关关，未调用";
        WCAIPersistState();
        return @{@"msgs": @[], @"transcript": @""};
    }
    if (!vc) return @{@"msgs": @[], @"transcript": @""};
    SEL sel = NSSelectorFromString(@"cmd_getChatContextWithMsgCount:onlySelf:");
    if (!WCAISignatureOK(vc, sel, @"@", @[@"qQlLiI", @"Bc"])) {
        WCAILog(@"取数1: cmd_getChatContext 签名不符/不存在，未调用");
        gWCAIContextReturnDesc = @"签名不符/不存在，未调用";
        WCAIPersistState();
        return @{@"msgs": @[], @"transcript": @""};
    }
    WCAIBreadcrumb([NSString stringWithFormat:
        @"取数1 调用 cmd_getChatContextWithMsgCount:%ld onlySelf:NO", (long)want]);
    id result = nil;
    @try {
        result = ((id (*)(id, SEL, long long, BOOL))objc_msgSend)(
            vc, sel, (long long)want, NO);
    } @catch (NSException *e) {
        WCAILog(@"取数1: cmd_getChatContext 异常 %@", e.reason ?: e.name);
        gWCAIContextReturnDesc = @"调用异常";
        WCAIPersistState();
        return @{@"msgs": @[], @"transcript": @""};
    }
    NSString *desc = @"nil";
    if ([result isKindOfClass:[NSString class]])
        desc = [NSString stringWithFormat:@"NSString len=%lu",
                (unsigned long)[result length]];
    else if ([result isKindOfClass:[NSArray class]] ||
             [result isKindOfClass:[NSDictionary class]] ||
             [result isKindOfClass:[NSSet class]])
        desc = [NSString stringWithFormat:@"%@ count=%lu",
                NSStringFromClass([result class]), (unsigned long)[result count]];
    else if (result)
        desc = NSStringFromClass([result class]);
    gWCAIContextReturnDesc = desc;
    WCAIPersistState();
    WCAIBreadcrumb([NSString stringWithFormat:@"取数1 cmd_getChatContext 返回 %@", desc]);
    NSMutableArray *msgs = [NSMutableArray array];
    NSMutableArray<NSString *> *textParts = [NSMutableArray array];
    WCAIParseContextObject(result, username, 5, [NSMutableSet set], msgs, textParts);
    NSString *transcript = @"";
    if (!msgs.count && textParts.count) {
        transcript = [textParts componentsJoinedByString:@"\n"];
        if (transcript.length > 60000)
            transcript = [transcript substringFromIndex:transcript.length - 60000];
        if (transcript.length < 20) transcript = @"";
    }
    WCAILog(@"取数1: 返回 %@，解析消息 %lu 条，文本 %lu 字", desc,
            (unsigned long)msgs.count, (unsigned long)transcript.length);
    return @{@"msgs": msgs, @"transcript": transcript};
}
// CMessageMgr 最新 LocalID（诊断确认 GetLastMsgLocalID: 返回 I）
static unsigned int WCAILastMsgLocalID(id mgr, NSString *username) {
    SEL sel = NSSelectorFromString(@"GetLastMsgLocalID:");
    if (!WCAISignatureOK(mgr, sel, @"iIqQlL", @[@"@"])) return 0;
    WCAIBreadcrumb(@"取数 调用 GetLastMsgLocalID:");
    @try {
        NSMethodSignature *sig = [mgr methodSignatureForSelector:sel];
        const char *ret = sig.methodReturnType;
        if (ret[0] == 'q' || ret[0] == 'Q' || ret[0] == 'l' || ret[0] == 'L') {
            unsigned long long v = ((unsigned long long (*)(id, SEL, id))objc_msgSend)(
                mgr, sel, username);
            return v > 0xFFFFFFFFULL ? 0xFFFFFFFFU : (unsigned int)v;
        }
        return ((unsigned int (*)(id, SEL, id))objc_msgSend)(mgr, sel, username);
    } @catch (__unused id e) {}
    return 0;
}
static void WCAILogTimeRange(NSString *route, NSArray<NSDictionary *> *msgs) {
    if (!msgs.count) { WCAILog(@"%@: 0 条", route); return; }
    long long mn = LLONG_MAX, mx = 0;
    for (NSDictionary *m in msgs) {
        long long t = [m[@"time"] longLongValue];
        if (t > 0 && t < mn) mn = t;
        if (t > mx) mx = t;
    }
    WCAILog(@"%@: %lu 条，时间范围 %lld~%lld", route,
            (unsigned long)msgs.count, mn == LLONG_MAX ? 0 : mn, mx);
}
// 路 1：GetTextMsg:DescendinglyToID:Limit:（诊断确认 args[@ I i] 返回 @）
static NSArray *WCAIFetchViaTextDescending(NSString *username, NSInteger want) {
    id mgr = WCAIService(@"CMessageMgr");
    if (!mgr || !username.length) return @[];
    SEL sel = NSSelectorFromString(@"GetTextMsg:DescendinglyToID:Limit:");
    if (!WCAISignatureOK(mgr, sel, @"@", @[@"@", @"iIqQlL", @"iIqQlL"])) {
        WCAILog(@"取数1: GetTextMsg:DescendinglyToID:Limit: 签名不符/不存在，未调用");
        return @[];
    }
    unsigned int lastID = WCAILastMsgLocalID(mgr, username);
    NSMutableArray<NSNumber *> *attempts = [NSMutableArray array];
    if (lastID) [attempts addObject:@(lastID)];
    [attempts addObject:@0];
    for (NSNumber *toID in attempts) {
        WCAIBreadcrumb([NSString stringWithFormat:
            @"取数1 调用 GetTextMsg:DescendinglyToID:%u Limit:%ld",
            [toID unsignedIntValue], (long)want]);
        id result = nil;
        @try {
            result = ((id (*)(id, SEL, id, unsigned int, int))objc_msgSend)(
                mgr, sel, username, [toID unsignedIntValue], (int)want);
        } @catch (NSException *e) {
            WCAILog(@"取数1: 异常 %@", e.reason ?: e.name);
            continue;
        }
        WCAIBreadcrumb([NSString stringWithFormat:@"取数1 返回 %@ count=%lu",
            result ? NSStringFromClass([result class]) : @"nil",
            (unsigned long)([result respondsToSelector:@selector(count)]
                            ? [result count] : 0)]);
        if (![result isKindOfClass:[NSArray class]] || ![result count]) continue;
        NSMutableArray *msgs = [NSMutableArray array];
        for (id el in (NSArray *)result) {
            NSDictionary *m = WCAIParseWrap(el, username);
            if (m) [msgs addObject:m];
        }
        WCAILogTimeRange(@"取数1", msgs);
        if (msgs.count) return msgs;
    }
    return @[];
}
// 路 2：GetMsg:FromID:Limit:LeftCount:（诊断确认 args[@ I i ^I]，指针参数传地址）
static NSArray *WCAIFetchViaGetMsg(NSString *username, NSInteger want) {
    id mgr = WCAIService(@"CMessageMgr");
    if (!mgr || !username.length) return @[];
    SEL sel = NSSelectorFromString(@"GetMsg:FromID:Limit:LeftCount:");
    if (![mgr respondsToSelector:sel]) {
        WCAILog(@"取数2: GetMsg:FromID:Limit:LeftCount: 不存在");
        return @[];
    }
    @try {
        NSMethodSignature *sig = [mgr methodSignatureForSelector:sel];
        const char *ret = sig.methodReturnType;
        if (!sig || sig.numberOfArguments != 6 || !ret || ret[0] != '@') {
            WCAILog(@"取数2: 签名不符，未调用");
            return @[];
        }
        const char *a0 = [sig getArgumentTypeAtIndex:2];
        const char *a1 = [sig getArgumentTypeAtIndex:3];
        const char *a2 = [sig getArgumentTypeAtIndex:4];
        const char *a3 = [sig getArgumentTypeAtIndex:5];
        if (!a0 || a0[0] != '@' || !a1 || !strchr("iIqQlL", a1[0]) ||
            !a2 || !strchr("iIqQlL", a2[0]) || !a3 || a3[0] != '^') {
            WCAILog(@"取数2: 参数类型不符（%s %s %s %s），未调用",
                    a0 ?: "?", a1 ?: "?", a2 ?: "?", a3 ?: "?");
            return @[];
        }
    } @catch (__unused id e) { return @[]; }
    unsigned int lastID = WCAILastMsgLocalID(mgr, username);
    NSMutableArray<NSNumber *> *attempts = [NSMutableArray arrayWithObject:@(0xFFFFFFFFU)];
    if (lastID && lastID != 0xFFFFFFFFU) [attempts addObject:@(lastID)];
    [attempts addObject:@0];
    for (NSNumber *fromID in attempts) {
        int leftCount = 0;
        WCAIBreadcrumb([NSString stringWithFormat:
            @"取数2 调用 GetMsg:FromID:%u Limit:%ld LeftCount:&int",
            [fromID unsignedIntValue], (long)want]);
        id result = nil;
        @try {
            result = ((id (*)(id, SEL, id, unsigned int, int, int *))objc_msgSend)(
                mgr, sel, username, [fromID unsignedIntValue], (int)want, &leftCount);
        } @catch (NSException *e) {
            WCAILog(@"取数2: 异常 %@", e.reason ?: e.name);
            continue;
        }
        WCAIBreadcrumb([NSString stringWithFormat:@"取数2 返回 %@ count=%lu left=%d",
            result ? NSStringFromClass([result class]) : @"nil",
            (unsigned long)([result respondsToSelector:@selector(count)]
                            ? [result count] : 0), leftCount]);
        if (![result isKindOfClass:[NSArray class]] || ![result count]) continue;
        NSMutableArray *msgs = [NSMutableArray array];
        for (id el in (NSArray *)result) {
            NSDictionary *m = WCAIParseWrap(el, username);
            if (m) [msgs addObject:m];
        }
        WCAILogTimeRange(@"取数2", msgs);
        if (msgs.count) return msgs;
    }
    return @[];
}

// 汇总取数（v0.4.0 顺序）：①GetTextMsg 倒序 → ②GetMsg → ③本地缓存 →
// ④实验 cmd 上下文（默认禁用，最后兜底）。任一路取到 >0 条即停，不再
// 继续跑后续路（v0.3.0 贪多跑枚举/深扫闪退的教训）。统一主线程调用，
// N 钳制 ≤200。每路开始/结束记取数报告并落盘。
// 返回 {msgs:[...], transcript:实验路直出文本(可能为空), overrideCount:N}
static NSDictionary *WCAIFetchMessages(UIViewController *vc,
                                       NSString *username, NSInteger want) {
    if (want < 1) want = 100;
    if (want > 200) want = 200;
    NSMutableArray *all = [NSMutableArray array];
    NSString *override = @"";
    BOOL expOn = [WCAIStore shared].experimentalContext;
    gWCAIFetchReport = [NSMutableArray array];
    WCAIBreadcrumb([NSString stringWithFormat:
        @"取数开始 线程=%@ want=%ld 实验开关=%@",
        [NSThread isMainThread] ? @"主" : @"后台", (long)want, expOn ? @"开" : @"关"]);
    WCAIFetchNote([NSString stringWithFormat:@"取数开始 线程=%@ want=%ld 实验开关=%@",
                   [NSThread isMainThread] ? @"主" : @"后台", (long)want,
                   expOn ? @"开" : @"关"]);
    if (username.length) {
        WCAIFetchNote(@"路1 GetTextMsg:DescendinglyToID:Limit: 开始");
        @try { [all addObjectsFromArray:WCAIFetchViaTextDescending(username, want)]; }
        @catch (__unused id e) {}
        WCAIFetchNote([NSString stringWithFormat:@"路1 后累计 %lu 条",
                       (unsigned long)all.count]);
        if (!all.count) {
            WCAIFetchNote(@"路2 GetMsg:FromID:Limit:LeftCount: 开始");
            @try { [all addObjectsFromArray:WCAIFetchViaGetMsg(username, want)]; }
            @catch (__unused id e) {}
            WCAIFetchNote([NSString stringWithFormat:@"路2 后累计 %lu 条",
                           (unsigned long)all.count]);
        } else {
            WCAIFetchNote(@"路1 已取到，停，不再跑后续路");
        }
        if (!all.count) {
            WCAIFetchNote(@"路3 本地缓存 开始（前两路全空才用）");
            @try {
                NSArray *cached = WCAICacheLoad()[username];
                if ([cached isKindOfClass:[NSArray class]]) {
                    WCAILog(@"取数3: 本地缓存 %lu 条", (unsigned long)cached.count);
                    [all addObjectsFromArray:cached];
                }
            } @catch (__unused id e) {}
            WCAIFetchNote([NSString stringWithFormat:@"路3 后累计 %lu 条",
                           (unsigned long)all.count]);
        }
    } else {
        WCAIFetchNote(@"无 username，跳过历史接口与缓存");
    }
    // 实验路：默认禁用；开启且前面一条都没取到才调用，绝不抢先
    if (expOn && vc && !all.count) {
        WCAIFetchNote(@"路4 实验 cmd_getChatContext 开始（开关已开）");
        NSDictionary *ctx = WCAIFetchViaChatContext(vc, username, want);
        override = ctx[@"transcript"] ?: @"";
        [all addObjectsFromArray:ctx[@"msgs"] ?: @[]];
        WCAIFetchNote([NSString stringWithFormat:@"路4 后累计 %lu 条 文本%lu字",
                       (unsigned long)all.count, (unsigned long)override.length]);
    } else {
        WCAIFetchNote(expOn ? @"路4 实验接口未需要（前面已取到）"
                            : @"路4 实验接口禁用，未调用");
        if (!expOn) {
            gWCAIContextReturnDesc = @"实验开关关，未调用";
            WCAIPersistState();
        }
    }
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *uniq = [NSMutableArray array];
    for (NSDictionary *m in all) {
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        long long lid = [m[@"localID"] longLongValue];
        long long sid = [m[@"svrID"] longLongValue];
        NSString *key = lid ? [NSString stringWithFormat:@"L%lld", lid]
                        : sid ? [NSString stringWithFormat:@"S%lld", sid]
                        : [NSString stringWithFormat:@"%@|%@|%@",
                           m[@"time"] ?: @0, m[@"sender"] ?: @"",
                           m[@"content"] ?: @""];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [uniq addObject:m];
    }
    [uniq sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"time"] compare:b[@"time"]];
    }];
    if ((NSInteger)uniq.count > want)
        uniq = [[uniq subarrayWithRange:NSMakeRange(uniq.count - want, want)] mutableCopy];
    // 实验路直出文本只在一条消息都没解析到时才用，避免与消息路重复/错期
    if (uniq.count) override = @"";
    WCAIBreadcrumb([NSString stringWithFormat:@"取数完成 %lu 条",
                    (unsigned long)uniq.count]);
    WCAIFetchNote([NSString stringWithFormat:@"取数完成 合并去重 %lu 条（目标 %ld）",
                   (unsigned long)uniq.count, (long)want]);
    WCAILog(@"取数完成: 合并去重后 %lu 条（目标 %ld）",
            (unsigned long)uniq.count, (long)want);
    return @{@"msgs": uniq, @"transcript": override,
             @"overrideCount": override.length ? @(want) : @0};
}

#pragma mark - 诊断报告组装

static NSString *WCAIDiagnostics(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"WCAISummary 诊断 v%@\n", kWCAIVersion];
    [s appendFormat:@"系统 iOS %@\n", [UIDevice currentDevice].systemVersion];
    [s appendFormat:@"当前会话: %@ 类型=%@ 标题长度=%lu\n",
     WCAIMaskedID(gWCAICurrentUsername),
     gWCAICurrentUsername ? (gWCAICurrentIsGroup ? @"群聊" : @"私聊") : @"未知",
     (unsigned long)(gWCAICurrentChatTitle.length)];
    [s appendString:@"\n== 识别三路结果 ==\n"];
    [s appendFormat:@"%@\n", gWCAIIdentifyReport ?: @"(无)"];
    [s appendFormat:@"cmd_getChatContext 返回: %@\n", gWCAIContextReturnDesc ?: @"(无)"];
    [s appendString:@"\n== 取数各路结果（落盘，闪退重启可恢复）==\n"];
    [s appendFormat:@"状态时间: %@\n", gWCAIStateTime ?: @"(无)"];
    if (gWCAIRestoredStateDesc)
        [s appendFormat:@"启动恢复的上次状态: %@\n", gWCAIRestoredStateDesc];
    [s appendFormat:@"%@\n", gWCAIFetchReport.count
        ? [gWCAIFetchReport componentsJoinedByString:@"\n"] : @"(尚未取数)"];
    [s appendString:@"\n== 联系人对象结构 ==\n"];
    if (gWCAILastContactObject) {
        [s appendFormat:@"来源 %@ 类 %@\n", gWCAILastContactSource ?: @"?",
         NSStringFromClass([gWCAILastContactObject class])];
        [s appendString:WCAIDumpIvars(gWCAILastContactObject, 3)];
    } else {
        [s appendString:@"(未捕获联系人对象)\n"];
    }
    [s appendFormat:@"设置: enabled=%d model=%@ count=%ld key已填=%d 实验上下文接口=%d\n",
     [WCAIStore shared].enabled, [WCAIStore shared].model,
     (long)[WCAIStore shared].count, [WCAIStore shared].apiKey.length > 0,
     [WCAIStore shared].experimentalContext];
    [s appendString:@"\n== 聊天页 VC 结构 ==\n"];
    if (gWCAICurrentChatVC) {
        [s appendFormat:@"类 %@\n", NSStringFromClass([gWCAICurrentChatVC class])];
        [s appendString:WCAIDumpIvars(gWCAICurrentChatVC, 3)];
    } else {
        [s appendString:@"(尚未进入聊天页，先打开一个群聊再复制诊断)\n"];
    }
    [s appendString:@"\n== CMessageMgr 消息相关方法 ==\n"];
    [s appendString:WCAIDumpMethods(NSClassFromString(@"CMessageMgr"),
                                    @[@"msg", @"message"], 120)];
    [s appendString:@"\n== MMNewSessionMgr 会话相关方法 ==\n"];
    [s appendString:WCAIDumpMethods(NSClassFromString(@"MMNewSessionMgr"),
                                    @[@"session", @"msg", @"message"], 60)];
    [s appendString:@"\n== BaseMsgContentViewController 相关方法 ==\n"];
    [s appendString:WCAIDumpMethods(NSClassFromString(@"BaseMsgContentViewController"),
                                    @[@"msg", @"message", @"session", @"chat"], 80)];
    [s appendString:@"\n== 运行日志 ==\n"];
    [s appendString:[[NSUserDefaults standardUserDefaults] stringForKey:@"WCAIDiagLog"] ?: @"(空)"];
    [s appendString:@"\n== 面包屑尾部 ==\n"];
    [s appendString:WCAIBreadcrumbTail(30)];
    return s;
}

#pragma mark - DeepSeek API

static void WCAICallAPI(NSString *transcript, NSString *groupTitle, BOOL isGroup,
                        void (^done)(NSString *summary, NSString *error)) {
    WCAIStore *store = [WCAIStore shared];
    NSURL *url = [NSURL URLWithString:store.baseURL];
    if (!url || !store.apiKey.length) {
        done(nil, @"还没填 API Key，先去插件设置里填 DeepSeek 的 Key。");
        return;
    }
    NSString *prompt = [NSString stringWithFormat:
        @"下面是微信%@「%@」最近的聊天记录（格式：[时间] 昵称：内容）。请用中文总结，要求：\n"
        @"按下面结构用中文总结（小标题用 **加粗**，条目用 - 开头）：\n"
        @"**一句话概括**：这段时间主要在聊什么；\n"
        @"**重要事项/结论/待办**：逐条列出，只在关键结论或待办后标注提出人"
        @"（如「（张三提出）」），不要每条都标，同一人的多条合并；\n"
        @"**关键信息**：约定时间、金额、地点、版本等单独列出，没有就省略这一节；\n"
        @"**闲聊**：灌水内容一笔带过，不要逐条复述。\n"
        @"没有重要事项就直说，不要编造。\n\n聊天记录：\n%@",
        isGroup ? @"群聊" : @"私聊",
        groupTitle.length ? groupTitle : (isGroup ? @"群聊" : @"私聊"), transcript];
    NSDictionary *body = @{
        @"model": store.model.length ? store.model : @"deepseek-chat",
        @"messages": @[
            @{@"role": @"system", @"content": @"你是一个聊天总结助手，总结准确简洁，不编造记录里没有的内容。"},
            @{@"role": @"user", @"content": prompt},
        ],
        @"temperature": @0.3,
        @"stream": @NO,
    };
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 60;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", store.apiKey]
        forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    WCAIBreadcrumb(@"API 请求发出");
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            WCAIBreadcrumb(@"API 响应回来");
            if (err) {
                done(nil, [NSString stringWithFormat:@"网络错误：%@", err.localizedDescription]);
                return;
            }
            NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
            id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (code != 200) {
                NSString *msg = nil;
                if ([json isKindOfClass:[NSDictionary class]])
                    msg = json[@"error"][@"message"] ?: json[@"message"];
                done(nil, [NSString stringWithFormat:@"接口返回 %ld%@",
                           (long)code, msg.length ? [NSString stringWithFormat:@"：%@", msg] : @""]);
                return;
            }
            NSString *content = nil;
            @try {
                content = json[@"choices"][0][@"message"][@"content"];
            } @catch (__unused id e) {}
            if ([content isKindOfClass:[NSString class]] && content.length) done(content, nil);
            else done(nil, @"接口返回了空内容，稍后再试。");
        });
    }] resume];
}

#pragma mark - Markdown 渲染（**加粗** / #标题 / - 列表）

// 复制/转发用的纯文本：去掉 ** 与行首 #，保留 - 列表
static NSString *WCAIPlainTextFromMarkdown(NSString *md) {
    if (!md.length) return @"";
    @try {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *line in [md componentsSeparatedByString:@"\n"]) {
            NSString *l = line;
            NSRegularExpression *head = [NSRegularExpression
                regularExpressionWithPattern:@"^\\s*#{1,6}\\s+" options:0 error:nil];
            l = [head stringByReplacingMatchesInString:l options:0
                    range:NSMakeRange(0, l.length) withTemplate:@""];
            l = [l stringByReplacingOccurrencesOfString:@"**" withString:@""];
            l = [l stringByReplacingOccurrencesOfString:@"__" withString:@""];
            [lines addObject:l];
        }
        return [lines componentsJoinedByString:@"\n"];
    } @catch (__unused id e) { return md; }
}

// 展示用富文本：#标题黄色加粗放大，**加粗**白色加粗，- 列表原样保留
static NSAttributedString *WCAIAttributedFromMarkdown(NSString *md) {
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    if (!md.length) return out;
    @try {
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.lineSpacing = 5;
        ps.paragraphSpacing = 8;
        NSDictionary *base = @{
            NSFontAttributeName: [UIFont systemFontOfSize:15],
            NSForegroundColorAttributeName: WCAITextColor(),
            NSParagraphStyleAttributeName: ps,
        };
        NSDictionary *bold = @{
            NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: WCAITextColor(),
            NSParagraphStyleAttributeName: ps,
        };
        NSDictionary *heading = @{
            NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightBold],
            NSForegroundColorAttributeName: WCAIAccent(),
            NSParagraphStyleAttributeName: ps,
        };
        NSRegularExpression *boldRe = [NSRegularExpression
            regularExpressionWithPattern:@"\\*\\*(.+?)\\*\\*|__(.+?)__"
                                 options:0 error:nil];
        NSArray<NSString *> *lines = [md componentsSeparatedByString:@"\n"];
        for (NSUInteger li = 0; li < lines.count; li++) {
            NSString *line = lines[li];
            BOOL isHeading = NO;
            NSRegularExpression *headRe = [NSRegularExpression
                regularExpressionWithPattern:@"^\\s*#{1,6}\\s+(.*)$" options:0 error:nil];
            NSTextCheckingResult *hm = [headRe firstMatchInString:line options:0
                                            range:NSMakeRange(0, line.length)];
            if (hm && hm.numberOfRanges > 1) {
                line = [line substringWithRange:[hm rangeAtIndex:1]];
                isHeading = YES;
            }
            NSUInteger pos = 0;
            for (NSTextCheckingResult *m in
                 [boldRe matchesInString:line options:0
                                   range:NSMakeRange(0, line.length)]) {
                if (m.range.location > pos)
                    [out appendAttributedString:[[NSAttributedString alloc]
                        initWithString:[line substringWithRange:
                            NSMakeRange(pos, m.range.location - pos)]
                            attributes:isHeading ? heading : base]];
                NSRange inner = [m rangeAtIndex:1];
                if (inner.location == NSNotFound) inner = [m rangeAtIndex:2];
                if (inner.location != NSNotFound)
                    [out appendAttributedString:[[NSAttributedString alloc]
                        initWithString:[line substringWithRange:inner]
                            attributes:isHeading ? heading : bold]];
                pos = NSMaxRange(m.range);
            }
            if (pos < line.length)
                [out appendAttributedString:[[NSAttributedString alloc]
                    initWithString:[line substringFromIndex:pos]
                        attributes:isHeading ? heading : base]];
            if (li + 1 < lines.count)
                [out appendAttributedString:[[NSAttributedString alloc]
                    initWithString:@"\n" attributes:base]];
        }
    } @catch (__unused id e) {
        return [[NSAttributedString alloc] initWithString:md];
    }
    return out;
}

#pragma mark - 总结卡片页

@interface WCAISummaryViewController : UIViewController
@property (nonatomic, copy) NSString *groupTitle;
@property (nonatomic, assign) BOOL isGroup;
@property (nonatomic, assign) NSInteger msgCount;
@property (nonatomic, assign) NSInteger wantCount;
@property (nonatomic, strong) UIView *bgView;
@property (nonatomic, strong) WCAIStripedLabel *titleLabel;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIButton *dupBtn;
@property (nonatomic, strong) UIButton *shareBtn;
@property (nonatomic, copy) NSString *plainText;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *statusLabel;
- (void)refreshMeta;
- (void)showSummary:(NSString *)text;
- (void)showError:(NSString *)text;
@end
@implementation WCAISummaryViewController
- (void)refreshMeta {
    @try {
        NSString *kind = self.isGroup ? @"群聊" : @"私聊";
        NSString *name = self.groupTitle.length ? self.groupTitle : kind;
        self.metaLabel.text = (self.wantCount > 0 && self.msgCount < self.wantCount)
            ? [NSString stringWithFormat:@"%@「%@」· 实际 %ld 条文字消息"
               @"（本地不足设定 %ld 条）", kind, name,
               (long)self.msgCount, (long)self.wantCount]
            : [NSString stringWithFormat:@"%@「%@」· 最近 %ld 条文字消息",
               kind, name, (long)self.msgCount];
    } @catch (__unused id e) {}
}
- (void)viewDidLoad {
    [super viewDidLoad];
    @try {
        // 只建视图不摆位置：viewDidLoad 时 safeAreaInsets 为 0，
        // 布局统一在 viewDidLayoutSubviews 按真实安全区做（v0.4.0 教训）
        self.bgView = [[WCAIGlassView alloc] initWithFrame:self.view.bounds];
        self.bgView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:self.bgView];
        self.titleLabel = WCAIStripedTitle(@"AI 总结", 30);
        [self.view addSubview:self.titleLabel];
        self.closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [self.closeButton setTitle:@"关闭" forState:UIControlStateNormal];
        [self.closeButton setTitleColor:WCAIAccent() forState:UIControlStateNormal];
        self.closeButton.titleLabel.font =
            [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        self.closeButton.backgroundColor = WCAIPanelColor();
        self.closeButton.layer.cornerRadius = 22;
        self.closeButton.layer.borderWidth = 0.5;
        self.closeButton.layer.borderColor = WCAILineColor().CGColor;
        [self.closeButton addTarget:self action:@selector(onClose)
                   forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:self.closeButton];
        self.metaLabel = WCAILabel(@"", 13, UIFontWeightRegular, WCAISubColor());
        [self.view addSubview:self.metaLabel];
        [self refreshMeta];
        self.panelView = WCAIPanel(24);
        [self.view addSubview:self.panelView];
        self.textView = [[UITextView alloc] initWithFrame:CGRectZero];
        self.textView.backgroundColor = [UIColor clearColor];
        self.textView.textColor = WCAITextColor();
        self.textView.font = [UIFont systemFontOfSize:15];
        self.textView.editable = NO;
        self.textView.selectable = YES;
        [self.panelView addSubview:self.textView];
        self.spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        self.spinner.color = WCAIAccent();
        [self.view addSubview:self.spinner];
        [self.spinner startAnimating];
        self.statusLabel = WCAILabel(@"正在读取消息并生成总结…", 14,
                                     UIFontWeightRegular, WCAISubColor());
        self.statusLabel.textAlignment = NSTextAlignmentCenter;
        [self.view addSubview:self.statusLabel];
        self.dupBtn = [self bottomButton:@"复制总结" x:0 width:0];
        [self.dupBtn addTarget:self action:@selector(onCopy)
                  forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:self.dupBtn];
        self.shareBtn = [self bottomButton:@"转发" x:0 width:0];
        [self.shareBtn addTarget:self action:@selector(onShare)
                   forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:self.shareBtn];
        // 下拉关闭兜底（挂在整页与标题区，快速下滑触发）
        UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc]
            initWithTarget:self action:@selector(onClose)];
        swipe.direction = UISwipeGestureRecognizerDirectionDown;
        [self.view addGestureRecognizer:swipe];
    } @catch (__unused id e) {}
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    @try {
        CGRect b = self.view.bounds;
        CGFloat w = b.size.width, h = b.size.height;
        UIEdgeInsets sa = UIEdgeInsetsZero;
        if (@available(iOS 11.0, *)) sa = self.view.safeAreaInsets;
        CGFloat top = MAX(sa.top, 20) + 12;
        CGFloat left = MAX(sa.left, 16);
        CGFloat right = MAX(sa.right, 16);
        CGFloat contentW = w - left - right;
        self.bgView.frame = b;
        self.titleLabel.frame = CGRectMake(left + 4, top, contentW - 104, 40);
        // 关闭按钮 76x44 大点击区，完全在安全区内
        self.closeButton.frame = CGRectMake(w - right - 76, top - 2, 76, 44);
        self.metaLabel.frame = CGRectMake(left + 4, top + 46, contentW - 8, 20);
        CGFloat btnH = 50;
        CGFloat btnY = h - MAX(sa.bottom, 12) - btnH;
        CGFloat panelY = top + 78;
        CGFloat panelH = MAX(btnY - 14 - panelY, 120);
        self.panelView.frame = CGRectMake(left, panelY, contentW, panelH);
        self.textView.frame = CGRectInset(self.panelView.bounds, 14, 10);
        self.spinner.center = CGPointMake(w / 2, panelY + 70);
        self.statusLabel.frame = CGRectMake(left, panelY + 96, contentW, 22);
        CGFloat btnW = (contentW - 12) / 2;
        self.dupBtn.frame = CGRectMake(left, btnY, btnW, btnH);
        self.shareBtn.frame = CGRectMake(left + btnW + 12, btnY, btnW, btnH);
    } @catch (__unused id e) {}
}
- (UIButton *)bottomButton:(NSString *)title x:(CGFloat)x width:(CGFloat)width {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:WCAIAccent() forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    b.backgroundColor = WCAIPanelColor();
    b.layer.cornerRadius = 25;
    b.layer.borderWidth = 0.5;
    b.layer.borderColor = WCAILineColor().CGColor;
    return b;
}
- (void)showSummary:(NSString *)text {
    @try {
        [self.spinner stopAnimating];
        self.statusLabel.text = @"";
        self.plainText = WCAIPlainTextFromMarkdown(text);
        self.textView.attributedText = WCAIAttributedFromMarkdown(text);
    } @catch (__unused id e) { self.textView.text = text; }
}
- (void)showError:(NSString *)text {
    [self.spinner stopAnimating];
    self.statusLabel.text = @"";
    self.plainText = text;
    self.textView.text = text;
}
- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)onCopy {
    NSString *text = self.plainText.length ? self.plainText : self.textView.text;
    if (!text.length) return;
    [UIPasteboard generalPasteboard].string = text;
    self.statusLabel.text = @"已复制";
}
- (void)onShare {
    NSString *text = self.plainText.length ? self.plainText : self.textView.text;
    if (!text.length) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc]
        initWithActivityItems:@[text] applicationActivities:nil];
    [self presentViewController:vc animated:YES completion:nil];
}
@end

#pragma mark - 设置页

@interface WCAISettingsViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UITextField *keyField;
@property (nonatomic, strong) UITextField *modelField;
@property (nonatomic, strong) UITextField *urlField;
@property (nonatomic, strong) UISegmentedControl *countSeg;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISwitch *experimentalSwitch;
@property (nonatomic, strong) UIView *bgView;
@property (nonatomic, assign) BOOL didInitialOffset;
@end
@implementation WCAISettingsViewController
- (UITextField *)fieldWithText:(NSString *)text placeholder:(NSString *)ph secure:(BOOL)secure {
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectZero];
    tf.text = text;
    tf.placeholder = ph;
    tf.secureTextEntry = secure;
    tf.textColor = WCAITextColor();
    tf.tintColor = WCAIAccent();
    tf.font = [UIFont systemFontOfSize:14];
    tf.backgroundColor = WCAIPanelColor();
    tf.layer.cornerRadius = 14;
    tf.layer.borderWidth = 0.5;
    tf.layer.borderColor = WCAILineColor().CGColor;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.delegate = self;
    tf.returnKeyType = UIReturnKeyDone;
    return tf;
}
- (UIButton *)actionButton:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:WCAIAccent() forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.backgroundColor = WCAIPanelColor();
    b.layer.cornerRadius = 18;
    b.layer.borderWidth = 0.5;
    b.layer.borderColor = WCAILineColor().CGColor;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"群聊 AI 总结";
    @try {
        self.bgView = [[WCAIGlassView alloc] initWithFrame:self.view.bounds];
        self.bgView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:self.bgView];
        self.scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
        self.scroll.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // 安全区内边距自己在 viewDidLayoutSubviews 里算，不靠系统自动调整
        if (@available(iOS 11.0, *))
            self.scroll.contentInsetAdjustmentBehavior =
                UIScrollViewContentInsetAdjustmentNever;
        [self.view addSubview:self.scroll];
        CGFloat w = self.view.bounds.size.width;
        CGFloat y = 24;
        WCAIStripedLabel *title = WCAIStripedTitle(@"群聊 AI 总结", 28);
        title.frame = CGRectMake(20, y, w - 40, 38);
        [self.scroll addSubview:title];
        y += 46;
        UILabel *sub = WCAILabel(@"聊天页点导航栏「AI总结」或长按消息选「AI 总结」（群聊为主，私聊亦可）",
                                 13, UIFontWeightRegular, WCAISubColor());
        sub.numberOfLines = 0;
        sub.frame = CGRectMake(20, y, w - 40, 36);
        [self.scroll addSubview:sub];
        y += 48;
        WCAIStore *store = [WCAIStore shared];
        // 总开关
        UILabel *swLabel = WCAILabel(@"启用插件", 16, UIFontWeightSemibold, WCAITextColor());
        swLabel.frame = CGRectMake(20, y + 4, 160, 28);
        [self.scroll addSubview:swLabel];
        self.enabledSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(w - 76, y, 56, 32)];
        self.enabledSwitch.on = store.enabled;
        self.enabledSwitch.onTintColor = WCAIAccent();
        [self.enabledSwitch addTarget:self action:@selector(onToggle:)
                     forControlEvents:UIControlEventValueChanged];
        [self.scroll addSubview:self.enabledSwitch];
        y += 52;
        // API Key
        UILabel *kLabel = WCAILabel(@"DeepSeek API Key（只存本机）", 13,
                                    UIFontWeightSemibold, WCAISubColor());
        kLabel.frame = CGRectMake(20, y, w - 40, 20);
        [self.scroll addSubview:kLabel];
        y += 24;
        self.keyField = [self fieldWithText:store.apiKey placeholder:@"sk-..." secure:YES];
        self.keyField.frame = CGRectMake(20, y, w - 40, 44);
        [self.scroll addSubview:self.keyField];
        y += 60;
        UILabel *mLabel = WCAILabel(@"模型", 13, UIFontWeightSemibold, WCAISubColor());
        mLabel.frame = CGRectMake(20, y, w - 40, 20);
        [self.scroll addSubview:mLabel];
        y += 24;
        self.modelField = [self fieldWithText:store.model placeholder:@"deepseek-chat" secure:NO];
        self.modelField.frame = CGRectMake(20, y, w - 40, 44);
        [self.scroll addSubview:self.modelField];
        y += 60;
        UILabel *uLabel = WCAILabel(@"接口地址（OpenAI 兼容）", 13,
                                    UIFontWeightSemibold, WCAISubColor());
        uLabel.frame = CGRectMake(20, y, w - 40, 20);
        [self.scroll addSubview:uLabel];
        y += 24;
        self.urlField = [self fieldWithText:store.baseURL
                                placeholder:@"https://api.deepseek.com/chat/completions"
                                     secure:NO];
        self.urlField.frame = CGRectMake(20, y, w - 40, 44);
        [self.scroll addSubview:self.urlField];
        y += 60;
        UILabel *cLabel = WCAILabel(@"总结条数", 13, UIFontWeightSemibold, WCAISubColor());
        cLabel.frame = CGRectMake(20, y, w - 40, 20);
        [self.scroll addSubview:cLabel];
        y += 24;
        self.countSeg = [[UISegmentedControl alloc] initWithItems:@[@"50 条", @"100 条", @"200 条"]];
        self.countSeg.frame = CGRectMake(20, y, w - 40, 38);
        self.countSeg.selectedSegmentIndex =
            store.count == 50 ? 0 : (store.count == 200 ? 2 : 1);
        self.countSeg.selectedSegmentTintColor = WCAIAccent();
        [self.countSeg addTarget:self action:@selector(onCount:)
                forControlEvents:UIControlEventValueChanged];
        [self.scroll addSubview:self.countSeg];
        y += 58;
        // 实验开关：微信内置上下文接口（默认关，v0.2.0 真机调用后闪退）
        UILabel *expLabel = WCAILabel(@"实验：微信内置上下文接口", 15,
                                      UIFontWeightSemibold, WCAITextColor());
        expLabel.frame = CGRectMake(20, y + 4, w - 110, 28);
        [self.scroll addSubview:expLabel];
        self.experimentalSwitch = [[UISwitch alloc]
            initWithFrame:CGRectMake(w - 76, y, 56, 32)];
        self.experimentalSwitch.on = store.experimentalContext;
        self.experimentalSwitch.onTintColor = WCAIAccent();
        [self.experimentalSwitch addTarget:self
                                    action:@selector(onExperimentalToggle:)
                          forControlEvents:UIControlEventValueChanged];
        [self.scroll addSubview:self.experimentalSwitch];
        y += 40;
        UILabel *expSub = WCAILabel(@"默认关。上一版调用它曾闪退；开启后也只在常规取数不够时作最后兜底。",
                                    12, UIFontWeightRegular, WCAISubColor());
        expSub.numberOfLines = 0;
        expSub.frame = CGRectMake(20, y, w - 40, 32);
        [self.scroll addSubview:expSub];
        y += 44;
        UIButton *saveBtn = [self actionButton:@"保存设置" action:@selector(onSave)];
        saveBtn.frame = CGRectMake(20, y, w - 40, 48);
        [self.scroll addSubview:saveBtn];
        y += 64;
        UIButton *diagBtn = [self actionButton:@"复制诊断（不含消息内容）"
                                        action:@selector(onCopyDiag)];
        diagBtn.frame = CGRectMake(20, y, w - 40, 48);
        [self.scroll addSubview:diagBtn];
        y += 64;
        UIButton *clearBtn = [self actionButton:@"清空本地消息缓存"
                                         action:@selector(onClearCache)];
        clearBtn.frame = CGRectMake(20, y, w - 40, 48);
        [self.scroll addSubview:clearBtn];
        y += 72;
        UILabel *about = WCAILabel(
            [NSString stringWithFormat:@"关于\n作者 iFaNGMiNGi · 版本 %@\n"
             @"总结时最近消息会发送到你填的模型接口，Key 只存本机。\n"
             @"本地缓存只存本机聊天文字消息，用于历史接口取不到时兜底，可随时清空。",
             kWCAIVersion],
            13, UIFontWeightRegular, WCAISubColor());
        about.numberOfLines = 0;
        about.frame = CGRectMake(20, y, w - 40, 90);
        [self.scroll addSubview:about];
        y += 110;
        self.scroll.contentSize = CGSizeMake(w, y);
    } @catch (__unused id e) {}
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    @try {
        self.bgView.frame = self.view.bounds;
        self.scroll.frame = self.view.bounds;
        UIEdgeInsets sa = UIEdgeInsetsZero;
        if (@available(iOS 11.0, *)) sa = self.view.safeAreaInsets;
        // 顶部避开状态栏/导航栏，底部留白避开 Home 指示条
        UIEdgeInsets inset = UIEdgeInsetsMake(sa.top, sa.left,
                                              sa.bottom + 24, sa.right);
        self.scroll.contentInset = inset;
        self.scroll.scrollIndicatorInsets = inset;
        if (!self.didInitialOffset) {
            self.didInitialOffset = YES;
            self.scroll.contentOffset = CGPointMake(-inset.left, -inset.top);
        }
    } @catch (__unused id e) {}
}
- (void)onToggle:(UISwitch *)sw {
    [WCAIStore shared].enabled = sw.on;
    [[WCAIStore shared] save];
}
- (void)onExperimentalToggle:(UISwitch *)sw {
    [WCAIStore shared].experimentalContext = sw.on;
    [[WCAIStore shared] save];
    WCAIBreadcrumb(sw.on ? @"实验上下文接口开关: 开" : @"实验上下文接口开关: 关");
    WCAILog(@"实验上下文接口开关: %@", sw.on ? @"开" : @"关");
}
- (void)onCount:(UISegmentedControl *)seg {
    [WCAIStore shared].count = seg.selectedSegmentIndex == 0 ? 50
                             : seg.selectedSegmentIndex == 2 ? 200 : 100;
    [[WCAIStore shared] save];
}
- (void)onSave {
    WCAIStore *store = [WCAIStore shared];
    store.apiKey = [self.keyField.text stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    store.model = [self.modelField.text stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    store.baseURL = [self.urlField.text stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [store save];
    [self.view endEditing:YES];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"已保存"
        message:store.apiKey.length ? @"去群聊页点「AI总结」试试。"
                                    : @"还没填 Key，总结时会提示。"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}
- (void)onCopyDiag {
    WCAIBreadcrumb(@"复制诊断");
    [UIPasteboard generalPasteboard].string = WCAIDiagnostics();
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"诊断已复制"
        message:@"粘贴发给开发者即可，不含消息内容和 Key。"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}
- (void)onClearCache {
    [[NSFileManager defaultManager] removeItemAtPath:WCAICachePath() error:nil];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"已清空"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}
- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [tf resignFirstResponder];
    return YES;
}
@end

#pragma mark - 总结流程

@interface WCAIHandler : NSObject
+ (instancetype)shared;
- (void)wcais_onSummarize:(id)sender;
- (void)startSummaryFromVC:(UIViewController *)vc;
@end
@implementation WCAIHandler
+ (instancetype)shared {
    static WCAIHandler *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [WCAIHandler new]; });
    return s;
}
- (void)wcais_onSummarize:(id)sender {
    [self startSummaryFromVC:gWCAICurrentChatVC];
}
- (void)startSummaryFromVC:(UIViewController *)vc {
    @try {
        WCAIBreadcrumb(@"点击 AI 总结");
        if (![WCAIStore shared].enabled) return;
        UIViewController *presenter = vc ?: gWCAICurrentChatVC;
        if (!presenter) return;
        // 点时再识别（三路）；识别不到 username 也继续，上下文接口不依赖它
        NSDictionary *ident = WCAIIdentifyChat(presenter);
        NSString *chatroom = ident[@"username"];
        BOOL isGroup = [ident[@"isGroup"] boolValue];
        NSString *title = presenter.title.length ? presenter.title
                                                 : gWCAICurrentChatTitle;
        if (!title.length && chatroom.length)
            title = WCAIContactDisplayName(WCAIContactByUsername(chatroom));
        if (!title.length) title = isGroup ? @"群聊" : @"私聊";
        NSInteger want = [WCAIStore shared].count;
        WCAISummaryViewController *svc = [WCAISummaryViewController new];
        svc.groupTitle = title;
        svc.isGroup = isGroup;
        svc.msgCount = want;
        svc.wantCount = want;
        svc.modalPresentationStyle = UIModalPresentationFullScreen;
        [presenter presentViewController:svc animated:YES completion:nil];
        // 取数统一主线程：微信管理器按主线程设计，v0.2.0 后台调用内置
        // 上下文接口后闪退。先让总结页上屏，下一 runloop 再取数；
        // 条数 ≤200，历史查询阻塞可控。网络请求仍走异步回调。
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary *fetched = WCAIFetchMessages(presenter, chatroom, want);
            NSArray<NSDictionary *> *msgs = fetched[@"msgs"] ?: @[];
            NSString *override = fetched[@"transcript"] ?: @"";
            ^{
                svc.msgCount = msgs.count
                    ? (NSInteger)msgs.count
                    : [fetched[@"overrideCount"] integerValue];
                [svc refreshMeta];
                if (!msgs.count && !override.length) {
                    [svc showError:@"没读到这个聊天的文字消息。\n\n"
                     @"麻烦先打开这个聊天，再去插件设置里点「复制诊断」"
                     @"发给开发者，诊断里有识别与取数每一步的结果。\n\n"
                     @"另外插件会在本机缓存新收到的聊天消息，"
                     @"过段时间再总结也能用缓存兜底。"];
                    return;
                }
                NSMutableString *transcript = [NSMutableString string];
                if (!msgs.count && override.length)
                    [transcript appendString:override];
                NSDateFormatter *f = [NSDateFormatter new];
                f.dateFormat = @"MM-dd HH:mm";
                for (NSDictionary *m in msgs) {
                    long long t = [m[@"time"] longLongValue];
                    NSString *ts = t > 0
                        ? [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]] : @"--";
                    NSString *sender = m[@"sender"];
                    NSString *name = (!isGroup && [sender isEqualToString:chatroom])
                        ? title : WCAIDisplayNameForUsername(sender);
                    NSString *content = m[@"content"];
                    if (content.length > 500)
                        content = [[content substringToIndex:500]
                                   stringByAppendingString:@"…"];
                    [transcript appendFormat:@"[%@] %@：%@\n", ts, name, content];
                }
                if (![WCAIStore shared].apiKey.length) {
                    [svc showError:[NSString stringWithFormat:
                        @"已读到 %lu 条文字消息，取数成功。\n\n"
                        @"还差一步：去插件设置里填 DeepSeek API Key，"
                        @"填好再点总结就能出结果。",
                        (unsigned long)(msgs.count ? msgs.count
                                       : [fetched[@"overrideCount"] unsignedIntegerValue])]];
                    return;
                }
                WCAICallAPI(transcript, title, isGroup, ^(NSString *summary, NSString *error) {
                    if (summary) [svc showSummary:summary];
                    else [svc showError:error ?: @"总结失败，稍后再试。"];
                });
            }();
        });
    } @catch (NSException *e) {
        WCAILog(@"总结流程异常: %@", e.reason ?: e.name);
    }
}
@end

#pragma mark - 入口钩子

static void WCAISwizzle(Class cls, SEL orig, SEL repl) {
    if (!cls) return;
    Method m1 = class_getInstanceMethod(cls, orig);
    Method m2 = class_getInstanceMethod([NSObject class], repl);
    if (m1 && m2) {
        method_exchangeImplementations(m1, m2);
        WCAILog(@"Hook 成功: %@ %@", NSStringFromClass(cls), NSStringFromSelector(orig));
    } else {
        WCAILog(@"Hook 失败: %@ %@（m1=%p m2=%p）",
                NSStringFromClass(cls), NSStringFromSelector(orig), m1, m2);
    }
}

// 给聊天页导航栏加「AI总结」按钮（追加，不替换原生按钮；群聊私聊都显示）
static void WCAIInstallNavButton(UIViewController *vc) {
    @try {
        if (!vc.navigationItem) return;
        for (UIBarButtonItem *item in vc.navigationItem.rightBarButtonItems)
            if (item.tag == 0x414953) return; // 已装过
        UIBarButtonItem *btn = [[UIBarButtonItem alloc]
            initWithTitle:@"AI总结" style:UIBarButtonItemStylePlain
                   target:[WCAIHandler shared] action:@selector(wcais_onSummarize:)];
        btn.tag = 0x414953;
        btn.tintColor = WCAIAccent();
        NSMutableArray *items = [vc.navigationItem.rightBarButtonItems mutableCopy]
                                ?: [NSMutableArray array];
        [items addObject:btn];
        vc.navigationItem.rightBarButtonItems = items;
        WCAILog(@"导航栏按钮已装（rightBarButtonItems 现 %lu 个）",
                (unsigned long)items.count);
    } @catch (__unused id e) {}
}

@interface NSObject (WCAIHooks)
@end
@implementation NSObject (WCAIHooks)
// 聊天页出现：识别群聊、装导航按钮
- (void)wcais_viewDidAppear:(BOOL)animated {
    [self wcais_viewDidAppear:animated];
    @try {
        if (![WCAIStore shared].enabled) return;
        if (![self isKindOfClass:[UIViewController class]]) return;
        UIViewController *vc = (UIViewController *)self;
        gWCAICurrentChatVC = vc;
        NSDictionary *ident = WCAIIdentifyChat(vc);
        WCAILog(@"进入聊天页 %@ 类型=%@ 标题长度=%lu（按钮常显）",
                WCAIMaskedID(ident[@"username"]),
                [ident[@"username"] length]
                    ? ([ident[@"isGroup"] boolValue] ? @"群聊" : @"私聊") : @"未知",
                (unsigned long)vc.title.length);
        // 路③兜底：所有聊天页都装按钮，点时再判断群聊/私聊
        WCAIInstallNavButton(vc);
    } @catch (__unused id e) {}
}
// 长按菜单追加「AI 总结」（兜底入口，聊天页可见时加，不依赖预识别）
- (void)wcais_setMenuItems:(id)items {
    id pass = items;
    @try {
        if ([WCAIStore shared].enabled && gWCAICurrentChatVC &&
            gWCAICurrentChatVC.view.window &&
            [items isKindOfClass:[NSArray class]] && [items count]) {
            // 扁平结构才追加；行结构（元素是数组）不动，避免破坏菜单
            BOOL flat = YES;
            for (id el in (NSArray *)items)
                if ([el isKindOfClass:[NSArray class]]) { flat = NO; break; }
            if (flat) {
                Class itemCls = NSClassFromString(@"MMMenuItem");
                SEL s1 = NSSelectorFromString(@"initWithTitle:target:action:");
                if (itemCls && [itemCls instancesRespondToSelector:s1]) {
                    id item = ((id (*)(id, SEL, id, id, SEL))objc_msgSend)(
                        [itemCls alloc], s1, @"AI 总结",
                        [WCAIHandler shared], @selector(wcais_onSummarize:));
                    if (item) {
                        NSMutableArray *na = [items mutableCopy];
                        [na addObject:item];
                        pass = na;
                        WCAILog(@"长按菜单已追加 AI 总结（%lu 项）",
                                (unsigned long)na.count);
                    }
                }
            }
        }
    } @catch (__unused id e) { pass = items; }
    [self wcais_setMenuItems:pass];
}
// 新消息积累缓存（记录聊天文字消息，先记录再走原逻辑，绝不拦截）
- (void)wcais_AddMsg:(id)chatName MsgWrap:(id)wrap {
    @try {
        if ([chatName isKindOfClass:[NSString class]] && [chatName length] && wrap) {
            NSDictionary *m = WCAIParseWrap(wrap, chatName);
            if (m) WCAICacheAppend(chatName, m);
        }
    } @catch (__unused id e) {}
    [self wcais_AddMsg:chatName MsgWrap:wrap];
}
@end

static void WCAIInstallHooks(void) {
    @try {
        Class chatCls = NSClassFromString(@"BaseMsgContentViewController");
        WCAILog(@"BaseMsgContentViewController: %@", chatCls ? @"存在" : @"不存在");
        if (chatCls)
            WCAISwizzle(chatCls, @selector(viewDidAppear:), @selector(wcais_viewDidAppear:));
        Class menuCls = NSClassFromString(@"MMMenuController");
        WCAILog(@"MMMenuController: %@", menuCls ? @"存在" : @"不存在");
        if (menuCls) {
            // 与 WCGroupForward 同 hook 时靠 method_exchange 串链，各自追加各自菜单项
            WCAISwizzle(menuCls, NSSelectorFromString(@"setMenuItems:"),
                        @selector(wcais_setMenuItems:));
        }
        Class mgrCls = NSClassFromString(@"CMessageMgr");
        WCAILog(@"CMessageMgr: %@", mgrCls ? @"存在" : @"不存在");
        if (mgrCls && [mgrCls instancesRespondToSelector:
                       NSSelectorFromString(@"AddMsg:MsgWrap:")])
            WCAISwizzle(mgrCls, NSSelectorFromString(@"AddMsg:MsgWrap:"),
                        @selector(wcais_AddMsg:MsgWrap:));
        else
            WCAILog(@"CMessageMgr AddMsg:MsgWrap: 不存在，缓存积累不可用");
    } @catch (NSException *e) {
        WCAILog(@"Hook 安装异常: %@", e.reason ?: e.name);
    }
}

#pragma mark - 注册到插件收纳（WCPluginsMgr）

static void WCAIRegisterToPluginMgr(void) {
    @try {
        Class mgrCls = NSClassFromString(@"WCPluginsMgr");
        if (!mgrCls) return;
        id mgr = nil;
        for (NSString *name in @[@"sharedInstance", @"defaultCenter", @"sharedMgr"]) {
            SEL sel = NSSelectorFromString(name);
            if ([(id)mgrCls respondsToSelector:sel]) { mgr = WCAIMsg(mgrCls, sel); if (mgr) break; }
        }
        if (!mgr) return;
        NSString *title = @"群聊 AI 总结";
        NSString *ctrl = @"WCAISettingsViewController";
        SEL s1 = NSSelectorFromString(@"registerControllerWithTitle:version:controller:");
        if ([mgr respondsToSelector:s1]) {
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(mgr, s1, title, kWCAIVersion, ctrl);
            return;
        }
        SEL s2 = NSSelectorFromString(@"registerPluginWithTitle:version:controller:");
        if ([mgr respondsToSelector:s2]) {
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(mgr, s2, title, kWCAIVersion, ctrl);
            return;
        }
        SEL s3 = NSSelectorFromString(@"registerControllerWithTitle:version:controllerClass:");
        if ([mgr respondsToSelector:s3]) {
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                mgr, s3, title, kWCAIVersion, NSClassFromString(ctrl));
            return;
        }
    } @catch (__unused id e) {}
}

#pragma mark - 注入

__attribute__((constructor)) static void WCAIInit(void) {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            WCAIBreadcrumb([NSString stringWithFormat:@"WCAISummary v%@ 启动", kWCAIVersion]);
            WCAILog(@"WCAISummary v%@ 启动", kWCAIVersion);
            WCAIRestoreState();
            WCAIInstallHooks();
            WCAIRegisterToPluginMgr();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ WCAIRegisterToPluginMgr(); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ WCAIRegisterToPluginMgr(); });
        });
    }
}
