#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <time.h>
#import <unistd.h>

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
@end

@implementation MPLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"运行日志";

    self.segment = [[UISegmentedControl alloc] initWithItems:self.logTitles];
    self.segment.selectedSegmentIndex = 0;
    [self.segment addTarget:self action:@selector(reloadText) forControlEvents:UIControlEventValueChanged];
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
    self.textView.textContainerInset = UIEdgeInsetsMake(10, 10, 20, 10);
    [self.view addSubview:self.textView];

    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectZero];
    tb.items = @[
        [[UIBarButtonItem alloc] initWithTitle:@"清空日志" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(clearLogs)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                      target:nil action:nil],
        [[UIBarButtonItem alloc] initWithTitle:@"复制全部" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyAll)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                      target:nil action:nil],
        [[UIBarButtonItem alloc] initWithTitle:@"刷新" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(reloadText)],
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

    [self reloadText];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)toggleErrors {
    self.errorsOnly = !self.errorsOnly;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:(self.errorsOnly ? @"显示全部" : @"只看错误")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleErrors)];
    [self reloadText];
}

- (NSString *)selectedPath {
    NSInteger i = self.segment.selectedSegmentIndex;
    if (i < 0 || (NSUInteger)i >= self.logFiles.count) return nil;
    return self.logFiles[(NSUInteger)i];
}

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

- (void)reloadText {
    NSString *path = [self selectedPath];
    if (!path) return;

    self.tzSwitchEpoch = 0;
    NSString *mark = [NSString stringWithContentsOfFile:TZ_MARK_FILE
                                              encoding:NSUTF8StringEncoding error:NULL];
    if (mark.length) self.tzSwitchEpoch = (NSTimeInterval)[mark longLongValue];

    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSMutableAttributedString *all = [[NSMutableAttributedString alloc] init];

    if (text.length == 0) {
        [all appendAttributedString:[[NSAttributedString alloc] initWithString:@"（日志为空）"
            attributes:@{NSFontAttributeName: [UIFont monospacedSystemFontOfSize:11 weight:0],
                         NSForegroundColorAttributeName: [UIColor secondaryLabelColor]}]];
    } else {
        NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
        NSUInteger n = lines.count;
        NSUInteger from = n > MAX_LINES ? n - MAX_LINES : 0;
        if (from > 0) {
            [all appendAttributedString:[[NSAttributedString alloc] initWithString:
                [NSString stringWithFormat:@"… 仅显示最近 %lu 行 …\n", (unsigned long)MAX_LINES]
                attributes:@{NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10 weight:0],
                             NSForegroundColorAttributeName: [UIColor tertiaryLabelColor]}]];
        }
        for (NSUInteger i = from; i < n; i++) {
            NSString *line = lines[i];
            if (line.length == 0) continue;
            if (self.errorsOnly && ![self lineIsError:line]) continue;
            [all appendAttributedString:[self attributedLine:line]];
        }
    }

    self.textView.attributedText = all;
    if (all.length > 0) {
        [self.textView scrollRangeToVisible:NSMakeRange(all.length - 1, 1)];
    }
}

- (void)copyAll {
    NSString *path = [self selectedPath];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    [UIPasteboard generalPasteboard].string = text ?: @"";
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
        [wself reloadText];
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
@property (nonatomic, strong) UIImageView *heartView;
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
    if ([p isEqualToString:@"running"])    return @"运行中";
    if ([p isEqualToString:@"starting"])   return @"启动中…";
    if ([p isEqualToString:@"stopping"])   return @"停止中…";
    if ([p isEqualToString:@"stopped"])    return @"已停止";
    if ([p isEqualToString:@"restarting"]) return @"重启中…";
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
    [self decorateStatusRow];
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

- (UITableView *)findTableView:(UIView *)root {
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *v in root.subviews) {
        UITableView *t = [self findTableView:v];
        if (t) return t;
    }
    return nil;
}

- (void)syncRestartButton {
    PSSpecifier *rst = [self specifierWithLabel:@"重启服务"];
    if (rst) [rst setProperty:@(![self isRestarting]) forKey:@"enabled"];
}

#pragma mark 状态行（单行 + SF 心跳图标）

- (void)decorateStatusRow {
    if (!self.heartView) {
        self.heartView = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 18, 18)];
        self.heartView.contentMode = UIViewContentModeScaleAspectFit;
        self.heartView.tintColor = [UIColor secondaryLabelColor];
    }
    UIImage *img = [UIImage systemImageNamed:@"heart.fill"];
    if (!img) {
        img = [UIImage systemImageNamed:@"heart"];
    }
    self.heartView.image = img;
    [self.heartView sizeToFit];

    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    NSArray<UITableViewCell *> *visible = tv.visibleCells;
    for (UITableViewCell *cell in visible) {
        UILabel *label = nil;
        for (UIView *v in cell.contentView.subviews) {
            if ([v isKindOfClass:[UILabel class]]) { label = (UILabel *)v; break; }
        }
        if (!label || ![label.text isEqualToString:@"状态"]) continue;
        cell.accessoryView = self.heartView;
    }
}

- (id)statusText:(PSSpecifier *)__unused spec {
    if (self.pendingPhase) return self.pendingPhase;

    NSString *ph = [self currentPhase];
    NSString *cn = [self phaseChinese:ph];

    if ([ph isEqualToString:@"stopped"] || [ph isEqualToString:@"unknown"]) return cn;

    NSDictionary *st = [self statusDict];
    long pid = [st[@"pid"] longValue];
    long ts = [st[@"ts"] longValue];
    long age = ts > 0 ? (long)([[NSDate date] timeIntervalSince1970] - ts) : -1;

    NSMutableString *s = [NSMutableString stringWithString:cn];
    if (pid > 0) [s appendFormat:@"  PID %ld", pid];
    if (age >= 0) [s appendFormat:@"  %ld 秒前", age];

    UIColor *c = [UIColor labelColor];
    if ([ph isEqualToString:@"running"]) {
        c = age > 5 ? [UIColor systemOrangeColor] : [UIColor systemGreenColor];
    } else if ([ph isEqualToString:@"stopped"]) {
        c = [UIColor secondaryLabelColor];
    } else {
        c = [UIColor systemOrangeColor];
    }
    self.heartView.tintColor = c;
    return s;
}

- (id)panelText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3430"; }
- (id)gatewayText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3425"; }

#pragma mark 生命周期

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
    [self startPolling];
}

- (void)reloadSpecifiers {
    [super reloadSpecifiers];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self decorateStatusRow];
        [self syncRestartButton];
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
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
    self.pendingPhase = on ? @"启动中…" : @"停止中…";
    self.pendingRestart = NO;
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    [self reloadSpecifiers];
    [self startPolling];
}

#pragma mark 重启

- (void)restartService:(PSSpecifier *)__unused spec {
    if ([self isRestarting]) return;
    NSDictionary *st = [self statusDict];
    self.restartBaselinePid = [st[@"pid"] longValue];
    [[NSFileManager defaultManager] createFileAtPath:RESTART_FILE contents:[NSData data] attributes:nil];
    self.pendingRestart = YES;
    self.pendingPhase = @"重启中…";
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    [self reloadSpecifiers];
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

- (void)showLogs:(PSSpecifier *)__unused spec {
    MPLogViewController *vc = [[MPLogViewController alloc] init];
    vc.logFiles = @[DAEMON_LOG, PROXY_LOG];
    vc.logTitles = @[@"接口", @"代理"];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

@end
