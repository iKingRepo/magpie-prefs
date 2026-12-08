#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <time.h>
#import <unistd.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <string.h>

#define MAGPIE_ROOT   @"/var/mobile/Library/Magpie"
#define FLAG_FILE     @"/var/mobile/Library/Magpie/enabled"
#define RESTART_FILE  @"/var/mobile/Library/Magpie/restart"
#define STATUS_FILE   @"/var/mobile/Library/Magpie/status.json"
#define TZ_MARK_FILE  @"/var/mobile/Library/Magpie/etc/logs_local_since"
#define DAEMON_LOG    @"/var/mobile/Library/Magpie/logs/daemon.log"
#define PROXY_LOG     @"/var/mobile/Library/Magpie/logs/proxy.log"
#define PANEL_URL     @"http://127.0.0.1:3430/?k=magpieios2026key"
#define MAX_LINES     600

#pragma mark - 日志查看器

static NSRegularExpression *MPTimeRegex(void) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"^(\\d{4})[-/](\\d{2})[-/](\\d{2})[ T](\\d{2}):(\\d{2}):(\\d{2})"
                                                     options:0 error:nil];
    });
    return re;
}

@interface MPLogViewController : UIViewController
@property (nonatomic, copy) NSArray<NSString *> *logFiles;
@property (nonatomic, copy) NSArray<NSString *> *logTitles;
@property (nonatomic, assign) NSTimeInterval tzSwitchEpoch;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UISegmentedControl *segment;
@property (nonatomic, assign) BOOL errorsOnly;
@property (nonatomic, strong) NSTimer *autoTimer;
@property (nonatomic, copy) NSString *lastRenderedSignature;
@end

@implementation MPLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"运行日志";

    self.segment = [[UISegmentedControl alloc] initWithItems:self.logTitles];
    self.segment.selectedSegmentIndex = 0;
    [self.segment addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.segment;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"只看错误"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleErrors)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(close)];

    self.textView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.textView.editable = NO;
    self.textView.alwaysBounceVertical = YES;
    self.textView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.textView.textContainerInset = UIEdgeInsetsMake(10, 10, 24, 10);
    [self.view addSubview:self.textView];

    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectZero];
    tb.items = @[
        [[UIBarButtonItem alloc] initWithTitle:@"清空日志" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(clearLogs)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                      target:nil action:nil],
        [[UIBarButtonItem alloc] initWithTitle:@"复制全部" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyAll)],
    ];
    [self.view addSubview:tb];

    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    tb.translatesAutoresizingMaskIntoConstraints = NO;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.textView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.textView.bottomAnchor constraintEqualToAnchor:tb.topAnchor],
        [tb.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tb.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tb.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [tb.heightAnchor constraintEqualToConstant:44],
    ]];

    [self reloadTextAnimated:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startAutoRefresh];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.autoTimer invalidate];
    self.autoTimer = nil;
}

- (void)dealloc {
    [self.autoTimer invalidate];
}

- (void)startAutoRefresh {
    [self.autoTimer invalidate];
    __weak typeof(self) wself = self;
    self.autoTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        [wself reloadTextAnimated:NO];
    }];
}

- (void)segmentChanged {
    self.lastRenderedSignature = nil;
    self.textView.contentOffset = CGPointZero;
    [self reloadTextAnimated:NO];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)toggleErrors {
    self.errorsOnly = !self.errorsOnly;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:(self.errorsOnly ? @"显示全部" : @"只看错误")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleErrors)];
    self.lastRenderedSignature = nil;
    [self reloadTextAnimated:NO];
}

- (NSString *)selectedPath {
    NSInteger i = self.segment.selectedSegmentIndex;
    if (i < 0 || (NSUInteger)i >= self.logFiles.count) return nil;
    return self.logFiles[(NSUInteger)i];
}

#pragma mark 时间换算

- (NSString *)localizedTimestampOfLine:(NSString *)line range:(NSRange *)outRange {
    NSTextCheckingResult *m = [MPTimeRegex() firstMatchInString:line options:0
                                                          range:NSMakeRange(0, line.length)];
    if (!m || m.numberOfRanges < 7) return nil;
    struct tm tmv = {0};
    tmv.tm_year = (int)[[line substringWithRange:[m rangeAtIndex:1]] integerValue] - 1900;
    tmv.tm_mon  = (int)[[line substringWithRange:[m rangeAtIndex:2]] integerValue] - 1;
    tmv.tm_mday = (int)[[line substringWithRange:[m rangeAtIndex:3]] integerValue];
    tmv.tm_hour = (int)[[line substringWithRange:[m rangeAtIndex:4]] integerValue];
    tmv.tm_min  = (int)[[line substringWithRange:[m rangeAtIndex:5]] integerValue];
    tmv.tm_sec  = (int)[[line substringWithRange:[m rangeAtIndex:6]] integerValue];
    time_t epoch = timegm(&tmv);
    *outRange = [m rangeAtIndex:0];
    if (self.tzSwitchEpoch > 0 && epoch < (time_t)self.tzSwitchEpoch) {
        struct tm out;
        time_t shifted = epoch + 8 * 3600;
        gmtime_r(&shifted, &out);
        char buf[32];
        strftime(buf, sizeof(buf), "%m-%d %H:%M:%S", &out);
        return [NSString stringWithUTF8String:buf];
    }
    return nil;
}

- (BOOL)lineIsError:(NSString *)line {
    return [line containsString:@"ERROR"] || [line containsString:@"FATAL"] ||
           [line containsString:@"Traceback"] || [line containsString:@"Exception"] ||
           [line containsString:@"Error:"];
}

#pragma mark 渲染

- (NSAttributedString *)attributedLine:(NSString *)raw {
    UIFont *mono = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    UIFont *monoBold = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold];
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];

    NSRange tsRange = NSMakeRange(0, 0);
    NSString *ts = [self localizedTimestampOfLine:raw range:&tsRange];
    NSString *rest = raw;
    if (ts) {
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:
            [NSString stringWithFormat:@"%@  ", ts]
            attributes:@{NSFontAttributeName: mono,
                         NSForegroundColorAttributeName: [UIColor tertiaryLabelColor]}]];
        rest = [raw substringFromIndex:NSMaxRange(tsRange)];
        if ([rest hasPrefix:@" "]) rest = [rest substringFromIndex:1];
    }

    UIColor *color = [UIColor labelColor];
    UIFont *font = mono;
    if ([self lineIsError:raw]) {
        color = [UIColor systemRedColor];
    } else if ([raw containsString:@"WARN"] || [raw containsString:@"warning"]) {
        color = [UIColor systemOrangeColor];
    } else if ([raw hasPrefix:@"●"]) {
        color = [UIColor systemGreenColor];
        font = monoBold;
    } else if ([raw containsString:@"plugin:"]) {
        color = [UIColor systemPurpleColor];
    }

    [out appendAttributedString:[[NSAttributedString alloc] initWithString:rest
                                                               attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color
    }]];
    [out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                               attributes:@{NSFontAttributeName: mono}]];
    return out;
}

- (NSAttributedString *)renderSelectedLog {
    NSString *path = [self selectedPath];
    if (!path) return [[NSAttributedString alloc] initWithString:@"（无日志）"];

    self.tzSwitchEpoch = 0;
    NSString *mark = [NSString stringWithContentsOfFile:TZ_MARK_FILE
                                              encoding:NSUTF8StringEncoding error:NULL];
    if (mark.length) self.tzSwitchEpoch = (NSTimeInterval)[mark longLongValue];

    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    UIFont *mono = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];

    if (text.length == 0) {
        return [[NSAttributedString alloc] initWithString:@"（日志为空）"
            attributes:@{NSFontAttributeName: mono,
                         NSForegroundColorAttributeName: [UIColor secondaryLabelColor]}];
    }

    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSUInteger n = lines.count;
    NSUInteger from = n > MAX_LINES ? n - MAX_LINES : 0;

    NSMutableAttributedString *all = [[NSMutableAttributedString alloc] init];
    if (from > 0) {
        [all appendAttributedString:[[NSAttributedString alloc] initWithString:
            [NSString stringWithFormat:@"… 仅显示最近 %lu 行 …\n", (unsigned long)MAX_LINES]
            attributes:@{NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10 weight:0],
                         NSForegroundColorAttributeName: [UIColor tertiaryLabelColor]}]];
    }
    // 倒序：最新在最上面
    for (NSUInteger idx = n; idx > from; idx--) {
        NSString *line = lines[idx - 1];
        if (line.length == 0) continue;
        if (self.errorsOnly && ![self lineIsError:line]) continue;
        [all appendAttributedString:[self attributedLine:line]];
    }
    return all;
}

- (void)reloadTextAnimated:(BOOL)animated {
    NSString *path = [self selectedPath];
    if (!path) return;

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    NSUInteger size = [attrs fileSize];
    NSString *sig = [NSString stringWithFormat:@"%@|%lu|%d|%ld",
                     path, (unsigned long)size, self.errorsOnly,
                     (long)self.segment.selectedSegmentIndex];
    BOOL changed = ![sig isEqualToString:self.lastRenderedSignature ?: @""];
    if (!changed) return;
    self.lastRenderedSignature = sig;

    CGFloat oldOffset = self.textView.contentOffset.y;
    BOOL atTop = oldOffset < 8.0;              // 只有原本在顶部才跟随最新
    NSAttributedString *content = [self renderSelectedLog];
    self.textView.attributedText = content;
    [self.textView layoutIfNeeded];

    if (atTop || animated) {
        [self.textView setContentOffset:CGPointMake(0, 0) animated:NO];
    } else {
        CGFloat maxY = MAX(0, self.textView.contentSize.height - self.textView.bounds.size.height);
        [self.textView setContentOffset:CGPointMake(0, MIN(oldOffset, maxY)) animated:NO];
    }
}

#pragma mark 操作

- (void)copyAll {
    NSString *path = [self selectedPath];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (text.length == 0) {
        [self flash:@"日志为空"];
        return;
    }
    [UIPasteboard generalPasteboard].string = text;
    [self flash:[NSString stringWithFormat:@"已复制 %lu 字节", (unsigned long)text.length]];
}

- (void)flash:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:ac animated:YES completion:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [ac dismissViewControllerAnimated:YES completion:nil];
    });
}

- (void)clearLogs {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"清空日志"
                                                              message:@"将删除 daemon.log 与 proxy.log，不可恢复。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) wself = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive
                                          handler:^(__unused UIAlertAction *a) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:DAEMON_LOG error:NULL];
        [fm removeItemAtPath:PROXY_LOG error:NULL];
        wself.lastRenderedSignature = nil;
        [wself reloadTextAnimated:NO];
        [wself flash:@"日志已清空"];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

#pragma mark - 设置面板

@interface MagpieRootListController : PSListController
@property (nonatomic, copy) NSString *pendingPhase;
@property (nonatomic, assign) BOOL pendingRestart;
@property (nonatomic, assign) long restartBaselinePid;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) NSTimeInterval pendingSince;
@property (nonatomic, strong) NSTimer *heartbeatTimer;
@property (nonatomic, copy) NSString *lastServiceLine;
@property (nonatomic, copy) NSString *lastFooter;
@property (nonatomic, assign) int footerTick;
@property (nonatomic, assign) NSTimeInterval statusVisibleUntil;
@end

@implementation MagpieRootListController

#pragma mark 数据

- (NSString *)flagValue {
    NSString *s = [NSString stringWithContentsOfFile:FLAG_FILE encoding:NSUTF8StringEncoding error:NULL];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : @"1";
}

- (NSDictionary *)statusDict {
    NSData *d = [NSData dataWithContentsOfFile:STATUS_FILE];
    if (!d) return nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

- (NSString *)currentPhase {
    NSDictionary *st = [self statusDict];
    NSString *p = st[@"phase"];
    return p.length ? p : @"unknown";
}

- (BOOL)isRestarting {
    return self.pendingRestart || [[self currentPhase] isEqualToString:@"restarting"];
}

- (NSString *)phaseChinese:(NSString *)p {
    if ([p isEqualToString:@"running"])    return @"运行中···";
    if ([p isEqualToString:@"starting"])   return @"启动中···";
    if ([p isEqualToString:@"stopping"])   return @"停止中···";
    if ([p isEqualToString:@"stopped"])    return @"已停止";
    if ([p isEqualToString:@"restarting"]) return @"重启中···";
    return @"未知";
}

#pragma mark specifiers

- (NSArray *)specifiers {
    NSArray *cached = nil;
    @try { cached = [self valueForKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    if (cached.count == 0) {
        cached = [self loadSpecifiersFromPlistName:@"Root" target:self];
        @try { [self setValue:cached forKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    }
    [self syncRestartButton];
    return cached;
}

- (NSArray *)cachedSpecs {
    NSArray *a = nil;
    @try { a = [self valueForKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    return a ?: @[];
}

- (PSSpecifier *)specifierWithID:(NSString *)ident {
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *i = [sp propertyForKey:@"id"];
        if (i && [i isEqualToString:ident]) return sp;
    }
    return nil;
}

- (PSSpecifier *)specifierWithLabel:(NSString *)label {
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *l = [sp propertyForKey:@"label"];
        if (l && [l isEqualToString:label]) return sp;
    }
    return nil;
}

- (void)syncRestartButton {
    PSSpecifier *rst = [self specifierWithLabel:@"重启服务"];
    if (rst) [rst setProperty:@(![self isRestarting]) forKey:@"enabled"];
}

#pragma mark 状态行（单行 + SF 心跳图标）

- (NSString *)serviceLine {
    // 非操作期间（且已过展示期）只显示「服务」
    if (!self.pendingPhase && !self.pendingRestart) {
        if (self.statusVisibleUntil <= 0) return @"服务";
        if ([[NSDate date] timeIntervalSince1970] > self.statusVisibleUntil) return @"服务";
    }
    NSString *cn;
    if (self.pendingPhase) {
        cn = self.pendingPhase;
    } else {
        NSString *ph = [self currentPhase];
        cn = [self phaseChinese:ph];
        if ([ph isEqualToString:@"stopped"] || [ph isEqualToString:@"unknown"])
            return [NSString stringWithFormat:@"服务：%@", cn];
    }
    NSDictionary *st = [self statusDict];
    long pid   = [st[@"pid"] longValue];
    long ts    = [st[@"ts"] longValue];
    long since = [st[@"since"] longValue];
    long age   = ts > 0 ? (long)([[NSDate date] timeIntervalSince1970] - ts) : -1;

    NSMutableString *s = [NSMutableString stringWithFormat:@"服务：%@", cn];
    if (pid > 0) [s appendFormat:@"  PID: %ld", pid];

    // 阈值化心跳：正常静默，异常才报
    if (age > 30)      [s appendFormat:@"  · 心跳丢失 %ld秒", age];
    else if (age > 10) [s appendFormat:@"  · 心跳延迟 %ld秒", age];

    // 运行时长（变化慢，替代 N 秒前）
    if (since > 0) {
        long up = (long)([[NSDate date] timeIntervalSince1970] - since);
        if (up >= 0) {
            if (up >= 3600)   [s appendFormat:@"  · 已运行 %ld小时%ld分", up / 3600, (up % 3600) / 60];
            else if (up >= 60)[s appendFormat:@"  · 已运行 %ld分", up / 60];
            else              [s appendFormat:@"  · 已运行 %ld秒", up];
        }
    }
    return s;
}

- (UITableView *)findTableView:(UIView *)root {
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *v in root.subviews) {
        UITableView *t = [self findTableView:v];
        if (t) return t;
    }
    return nil;
}

- (UILabel *)firstLabelIn:(UIView *)root {
    if ([root isKindOfClass:[UILabel class]]) return (UILabel *)root;
    for (UIView *v in root.subviews) {
        UILabel *l = [self firstLabelIn:v];
        if (l) return l;
    }
    return nil;
}

- (void)refreshServiceGroup {
    PSSpecifier *sp = [self specifierWithID:@"serviceGroup"];
    if (!sp) return;
    NSString *line = [self serviceLine];
    if ([line isEqualToString:self.lastServiceLine ?: @""]) return;   // 文案未变不重绘
    [sp setProperty:line forKey:@"label"];

    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;

    BOOL painted = NO;
    for (NSInteger i = 0; i < [tv numberOfSections]; i++) {
        UIView *hv = [tv headerViewForSection:i];
        UILabel *l = hv ? [self firstLabelIn:hv] : nil;
        if (l && [l.text hasPrefix:@"服务"]) {
            l.text = line;
            l.numberOfLines = 1;
            l.lineBreakMode = NSLineBreakByClipping;
            CGFloat w = hv.bounds.size.width - 32.0;
            if (w > 0) l.frame = CGRectMake(16.0, l.frame.origin.y, w, l.frame.size.height);
            painted = YES;
            break;
        }
    }
    if (painted) self.lastServiceLine = line;      // 只有画上去才写缓存
    else [self reloadSpecifier:sp];
}

- (void)startHeartbeat {
    [self.heartbeatTimer invalidate];
    __weak typeof(self) wself = self;
    self.heartbeatTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        [wself refreshServiceGroup];
        if (++wself.footerTick % 5 == 0) [wself refreshAboutFooter];
    }];
}

- (id)panelText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3430"; }
- (id)gatewayText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3425"; }

#pragma mark 生命周期

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
    [self refreshServiceGroup];
    [self startPolling];
    [self startHeartbeat];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    [self.heartbeatTimer invalidate];
    self.heartbeatTimer = nil;
}

- (void)dealloc {
    [self.pollTimer invalidate];
    [self.heartbeatTimer invalidate];
}

#pragma mark 开关

- (id)magpieEnabled:(PSSpecifier *)__unused spec {
    return @([[self flagValue] isEqualToString:@"1"]);
}

- (void)setMagpieEnabled:(id)value specifier:(PSSpecifier *)__unused specifier {
    BOOL on = [value boolValue];
    NSString *s = on ? @"1" : @"0";
    NSError *err = nil;
    [s writeToFile:FLAG_FILE atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (err) {
        [[NSFileManager defaultManager] createFileAtPath:FLAG_FILE
                                                contents:[s dataUsingEncoding:NSUTF8StringEncoding]
                                              attributes:@{NSFilePosixPermissions: @0666}];
    }
    self.pendingPhase = on ? @"启动中···" : @"停止中···";
    self.statusVisibleUntil = [[NSDate date] timeIntervalSince1970] + 90;
    self.pendingRestart = NO;
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    self.lastServiceLine = nil;
    [self reloadSpecifiers];
    [self refreshServiceGroup];
    [self startPolling];
}

#pragma mark 重启

- (void)restartService:(PSSpecifier *)__unused spec {
    if ([self isRestarting]) return;
    NSDictionary *st = [self statusDict];
    self.restartBaselinePid = [st[@"pid"] longValue];
    [[NSFileManager defaultManager] createFileAtPath:RESTART_FILE contents:[NSData data] attributes:nil];
    self.pendingRestart = YES;
    self.pendingPhase = @"重启中···";
    self.statusVisibleUntil = [[NSDate date] timeIntervalSince1970] + 90;
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    self.lastServiceLine = nil;
    [self reloadSpecifiers];
    [self refreshServiceGroup];
    [self startPolling];
}

#pragma mark 轮询

- (void)startPolling {
    [self.pollTimer invalidate];
    __weak typeof(self) wself = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        [wself pollTick:t];
    }];
}

- (void)pollTick:(NSTimer *)timer {
    NSDictionary *st = [self statusDict];
    NSString *ph = st[@"phase"] ?: @"";
    long pid = [st[@"pid"] longValue];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    BOOL settled = NO;
    if (self.pendingRestart) {
        if ([ph isEqualToString:@"running"] && pid > 0 && pid != self.restartBaselinePid) settled = YES;
    } else if (self.pendingPhase) {
        BOOL wantOn = [[self flagValue] isEqualToString:@"1"];
        if (wantOn && [ph isEqualToString:@"running"]) settled = YES;
        if (!wantOn && [ph isEqualToString:@"stopped"]) settled = YES;
    } else {
        [timer invalidate];
        self.pollTimer = nil;
        return;
    }

    if (settled || now - self.pendingSince > 30) {
        self.pendingPhase = nil;
        self.pendingRestart = NO;
        self.statusVisibleUntil = now + 3;      // 稳定后再展示 3 秒
        [timer invalidate];
        self.pollTimer = nil;
    }
    [self reloadSpecifiers];
}

#pragma mark 其它操作

- (void)openPanel:(PSSpecifier *)__unused spec {
    NSURL *u = [NSURL URLWithString:PANEL_URL];
    UIApplication *app = [UIApplication sharedApplication];
    if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:u options:@{} completionHandler:nil];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [app openURL:u];
#pragma clang diagnostic pop
    }
}

- (void)copyPanel:(PSSpecifier *)__unused spec {
    [UIPasteboard generalPasteboard].string = @"http://127.0.0.1:3430";
    [self flashMessage:@"已复制面板地址"];
}

- (void)copyGateway:(PSSpecifier *)__unused spec {
    [UIPasteboard generalPasteboard].string = @"http://127.0.0.1:3425";
    [self flashMessage:@"已复制网关地址"];
}

- (void)copyPanelLink:(PSSpecifier *)__unused spec {
    NSString *link = [NSString stringWithFormat:@"http://127.0.0.1:3430/?k=%@", [self webKey]];
    [UIPasteboard generalPasteboard].string = link;
    [self flashMessage:@"已复制完整链接（含密码）"];
}

#pragma mark 底部信息

- (BOOL)portOpen:(int)port {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct timeval tv = {0, 120000};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL ok = (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0);
    close(fd);
    return ok;
}

- (NSString *)aboutFooter {
    NSDictionary *st = [self statusDict];
    NSString *ver = st[@"version"] ?: @"magpie 未知";
    ver = [ver stringByReplacingOccurrencesOfString:@"magpie " withString:@""];

    // 逐端口显示在线状态：3425 网关 / 3430 面板 / 3431 内部
    struct { int port; const char *name; } list[3] = {{3425, "网关"}, {3430, "面板"}, {3431, "内部"}};
    NSMutableString *ports = [NSMutableString string];
    int up = 0;
    for (int i = 0; i < 3; i++) {
        BOOL ok = [self portOpen:list[i].port];
        if (ok) up++;
        if (i) [ports appendString:@"   "];
        [ports appendFormat:@"%s %d %@", list[i].name, list[i].port, ok ? @"●" : @"○"];
    }

    return [NSString stringWithFormat:@"Magpie %@\n%@\n%d/3 在线", ver, ports, up];
}

- (void)refreshAboutFooter {
    PSSpecifier *sp = [self specifierWithID:@"aboutGroup"];
    if (!sp) return;
    NSString *f = [self aboutFooter];
    if ([f isEqualToString:self.lastFooter ?: @""]) return;
    self.lastFooter = f;
    [sp setProperty:f forKey:@"footerText"];
    [self reloadSpecifier:sp];
}

- (void)copyPassword:(PSSpecifier *)__unused spec {
    NSString *key = [self webKey];
    if (key.length == 0) {
        [self flashMessage:@"未找到面板密码"];
        return;
    }
    [UIPasteboard generalPasteboard].string = key;
    [self flashMessage:[NSString stringWithFormat:@"已复制：%@", key]];
}

- (NSString *)webKey {
    // 优先从看门狗脚本读取真实值
    NSString *script = [NSString stringWithContentsOfFile:
                        @"/var/mobile/Library/Magpie/etc/magpie-start"
                                                 encoding:NSUTF8StringEncoding error:NULL];
    if (script.length) {
        for (NSString *line in [script componentsSeparatedByString:@"\n"]) {
            NSString *t = [line stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceCharacterSet]];
            if ([t hasPrefix:@"export MAGPIE_WEB_KEY="]) {
                NSString *v = [t substringFromIndex:@"export MAGPIE_WEB_KEY=".length];
                v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (v.length) return v;
            }
        }
    }
    return @"magpieios2026key";
}

- (void)flashMessage:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:ac animated:YES completion:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [ac dismissViewControllerAnimated:YES completion:nil];
    });
}

- (void)showLogs:(PSSpecifier *)__unused spec {
    MPLogViewController *vc = [[MPLogViewController alloc] init];
    vc.logFiles = @[DAEMON_LOG, PROXY_LOG];
    vc.logTitles = @[@"接口", @"代理"];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

@end
