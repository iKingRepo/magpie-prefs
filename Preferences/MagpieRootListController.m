#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <time.h>
#import <unistd.h>

// RootHide 路径解析（依据 roothide/Developer interface.md）
//   jbroot() 把 jbroot-based path 转成 rootfs-based path，供系统 API 使用。
//   theos 编译 rootful/rootless 时该 API 自动变成空 stub，所以无根设备也安全。
//   不写这个的话，RootHide 下 /var/mobile/Library/Magpie 在 jbroot 与 rootfs
//   可能是两个不同目录，面板会读不到守护进程写的 status.json → 页面全空。
#if __has_include(<roothide.h>)
#include <roothide.h>
#define MP_ROOT  jbroot(@"/var/mobile/Library/Magpie")
#else
#define MP_ROOT  @"/var/mobile/Library/Magpie"
#endif

#define MAGPIE_ROOT   MP_ROOT
#define FLAG_FILE     [MP_ROOT stringByAppendingPathComponent:@"enabled"]
#define RESTART_FILE  [MP_ROOT stringByAppendingPathComponent:@"restart"]
#define STATUS_FILE   [MP_ROOT stringByAppendingPathComponent:@"status.json"]
#define TZ_MARK_FILE  [MP_ROOT stringByAppendingPathComponent:@"etc/logs_local_since"]
#define DAEMON_LOG    [MP_ROOT stringByAppendingPathComponent:@"logs/daemon.log"]
#define PROXY_LOG     [MP_ROOT stringByAppendingPathComponent:@"logs/proxy.log"]
// 面板地址只保留基址，key 运行时从 etc/magpie-start 的 export MAGPIE_WEB_KEY= 读取。
// 之前把 key 写死在宏里，导致用户改密码后「打开面板/复制面板」直接 401。
#define PANEL_BASE    @"http://127.0.0.1:3430/"
#define MAX_LINES     600
#define USAGE_FILE    [MP_ROOT stringByAppendingPathComponent:@".config/magpie/usage.jsonl"]
#define PROVIDERS_FILE [MP_ROOT stringByAppendingPathComponent:@".config/magpie/providers.json"]
#define CONF_DIR      [MP_ROOT stringByAppendingPathComponent:@".config/magpie"]
#define BACKUP_DIR    [MP_ROOT stringByAppendingPathComponent:@"backups"]
#define TOTAL_CACHE_FILE [MP_ROOT stringByAppendingPathComponent:@".prefs-total-cache.json"]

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
    NSAttributedString *content = [self renderSelectedLog];
    self.textView.attributedText = content;

    // 顶部对齐，保证切换后不空白
    [self.textView setContentOffset:CGPointMake(0, 0) animated:NO];
    if (animated && oldOffset > 0) {
        [self.textView setContentOffset:CGPointMake(0, MIN(oldOffset, self.textView.contentSize.height)) animated:NO];
    }
    [self.textView layoutIfNeeded];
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

#pragma mark - 统计明细弹窗

static NSString *MPFmtCount(long n) {
    NSNumberFormatter *f = [[NSNumberFormatter alloc] init];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    return [f stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", n];
}

static NSString *MPFmtTokens(long v) {
    if (v >= 1000000) return [NSString stringWithFormat:@"%.1fM", v / 1000000.0];
    if (v >= 1000)    return [NSString stringWithFormat:@"%.1fK", v / 1000.0];
    return [NSString stringWithFormat:@"%ld", v];
}

@interface MPStatCell : UITableViewCell
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@end

@implementation MPStatCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:style reuseIdentifier:rid];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _nameLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    _nameLabel.numberOfLines = 1;
    _nameLabel.adjustsFontSizeToFitWidth = YES;
    _nameLabel.minimumScaleFactor = 0.7;
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_nameLabel];

    _metaLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _metaLabel.font = [UIFont systemFontOfSize:12.0];
    _metaLabel.textColor = [UIColor secondaryLabelColor];
    _metaLabel.numberOfLines = 1;
    _metaLabel.adjustsFontSizeToFitWidth = YES;
    _metaLabel.minimumScaleFactor = 0.75;
    _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_metaLabel];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15.0 weight:UIFontWeightRegular];
    _valueLabel.textColor = [UIColor labelColor];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.numberOfLines = 1;
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_valueLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                 forAxis:UILayoutConstraintAxisHorizontal];
    [self.contentView addSubview:_valueLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
        [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10.0],
        [_metaLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
        [_metaLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2.0],
        [_metaLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10.0],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_nameLabel.trailingAnchor
                                                               constant:12.0],
    ]];
    return self;
}

@end

@interface MPStatsDetailViewController : UITableViewController
@property (nonatomic, copy) NSString *modeTitle;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;
@end

@implementation MPStatsDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.modeTitle ?: @"统计";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                  style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56.0;
    [self.tableView registerClass:[MPStatCell class] forCellReuseIdentifier:@"statCell"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(close)];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)__unused tv { return self.sections.count; }

- (NSString *)tableView:(UITableView *)__unused tv titleForHeaderInSection:(NSInteger)s {
    return self.sections[s][@"title"];
}

- (NSInteger)tableView:(UITableView *)__unused tv numberOfRowsInSection:(NSInteger)s {
    return [self.sections[s][@"rows"] count];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    MPStatCell *c = [tv dequeueReusableCellWithIdentifier:@"statCell" forIndexPath:ip];
    NSDictionary *r = self.sections[ip.section][@"rows"][ip.row];
    c.nameLabel.text = r[@"name"] ?: @"";
    c.valueLabel.text = r[@"value"] ?: @"";
    NSString *meta = r[@"meta"] ?: @"";
    if (meta.length) {
        NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:meta];
        [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:12.0]
                    range:NSMakeRange(0, meta.length)];
        [as addAttribute:NSForegroundColorAttributeName value:[UIColor secondaryLabelColor]
                    range:NSMakeRange(0, meta.length)];
        NSRange er = [meta rangeOfString:@"失败"];
        if (er.location != NSNotFound) {
            [as addAttribute:NSForegroundColorAttributeName value:[UIColor systemRedColor]
                        range:NSMakeRange(er.location, meta.length - er.location)];
        }
        c.metaLabel.attributedText = as;
    } else {
        c.metaLabel.text = @"";
    }
    return c;
}

@end

#pragma mark - 备份类型选择

@interface MPBackupTypeViewController : UITableViewController
@property (nonatomic, copy) void (^onScope)(NSString *scope);
@end

@implementation MPBackupTypeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择备份类型";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
}

- (NSInteger)tableView:(UITableView *)__unused tv numberOfRowsInSection:(NSInteger)__unused s { return 3; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"typeCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    NSArray *titles = @[@"主要备份", @"插件备份", @"全量备份"];
    NSArray *subs = @[
        @"配置、API key、插件登录凭据 · 约 90 KB",
        @"主要备份 + 插件代码（plugins-src + node_modules） · 约 3 MB",
        @"插件备份 + 图标、路由历史、用量日志 · 约 18 MB",
    ];
    c.textLabel.text = titles[ip.row];
    c.detailTextLabel.text = subs[ip.row];
    c.detailTextLabel.numberOfLines = 2;
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSArray *scopes = @[@"main", @"plugins", @"full"];
    NSString *scope = scopes[ip.row];
    __weak typeof(self) wself = self;
    [self dismissViewControllerAnimated:YES completion:^{
        if (wself.onScope) wself.onScope(scope);
    }];
}

@end

#pragma mark - 备份列表

@interface MPBackupListViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSString *> *paths;
@property (nonatomic, copy) NSString *modeTitle;
@property (nonatomic, copy) void (^onPick)(NSString *path);
@property (nonatomic, strong) NSFileManager *fm;
@end

@implementation MPBackupListViewController

+ (NSArray<NSString *> *)scanBackups {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:BACKUP_DIR error:NULL] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in names) {
        if (![n hasPrefix:@"backup-"] && ![n hasPrefix:@"pre-restore-"]) continue;
        if (![n hasSuffix:@".json"]) continue;
        [out addObject:[BACKUP_DIR stringByAppendingPathComponent:n]];
    }
    [out sortUsingSelector:@selector(compare:)];
    return [[out reverseObjectEnumerator] allObjects];      // 最新在前
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.fm = [NSFileManager defaultManager];
    self.paths = [[MPBackupListViewController scanBackups] mutableCopy] ?: [NSMutableArray array];
    self.title = [NSString stringWithFormat:@"%@（%lu）", self.modeTitle ?: @"备份",
                  (unsigned long)self.paths.count];
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)tableView:(UITableView *)__unused tv numberOfRowsInSection:(NSInteger)__unused s {
    return self.paths.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"backupCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    NSString *p = self.paths[ip.row];
    NSDictionary *attrs = [self.fm attributesOfItemAtPath:p error:NULL];
    NSDate *d = attrs[NSFileModificationDate] ?: [NSDate date];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm:ss";
    NSString *base = [p lastPathComponent];
    NSData *jd = [NSData dataWithContentsOfFile:p];
    id o = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL] : nil;
    NSString *scope = [o isKindOfClass:[NSDictionary class]] ? o[@"scope"] : nil;
    NSUInteger fc = [o isKindOfClass:[NSDictionary class]] ? [o[@"fileCount"] unsignedIntegerValue] : 0;

    NSString *tag;
    if ([base hasPrefix:@"pre-restore-"])      tag = @"恢复快照";
    else if ([scope isEqualToString:@"main"])  tag = @"主要备份";
    else if ([scope isEqualToString:@"plugins"]) tag = @"插件备份";
    else if ([scope isEqualToString:@"full"])  tag = @"全量备份";
    else                                        tag = @"主要备份";   // 老备份无 scope 字段

    UIColor *tagColor;
    if ([tag isEqualToString:@"主要备份"])        tagColor = [UIColor systemBlueColor];
    else if ([tag isEqualToString:@"插件备份"])  tagColor = [UIColor systemPurpleColor];
    else if ([tag isEqualToString:@"全量备份"])  tagColor = [UIColor systemOrangeColor];
    else                                        tagColor = [UIColor systemGrayColor];

    NSString *titleText = [NSString stringWithFormat:@"%@  %@", tag, [df stringFromDate:d]];
    NSMutableAttributedString *titleAS =
        [[NSMutableAttributedString alloc] initWithString:titleText];
    UIFont *baseFont = c.textLabel.font ?: [UIFont systemFontOfSize:17.0];
    [titleAS addAttribute:NSFontAttributeName value:baseFont
                     range:NSMakeRange(0, titleText.length)];
    [titleAS addAttribute:NSForegroundColorAttributeName value:tagColor
                     range:NSMakeRange(0, tag.length)];
    c.textLabel.attributedText = titleAS;

    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    NSString *human = size >= 1048576
        ? [NSString stringWithFormat:@"%.1f MB", size / 1048576.0]
        : [NSString stringWithFormat:@"%llu KB", size / 1024];
    c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个文件 · %@", (unsigned long)fc, human];
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *p = self.paths[ip.row];
    if (self.onPick) self.onPick(p);
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    __weak typeof(self) wself = self;
    UIContextualAction *del = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        NSString *p = wself.paths[ip.row];
        BOOL ok = [wself.fm removeItemAtPath:p error:NULL];
        if (ok) [wself.paths removeObjectAtIndex:ip.row];
        [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
        wself.title = [NSString stringWithFormat:@"%@（%lu）", wself.modeTitle ?: @"备份",
                       (unsigned long)wself.paths.count];
        done(ok);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}

@end

#pragma mark - 设置面板

@interface MagpieRootListController : PSListController
@property (nonatomic, copy) NSString *pendingPhase;
@property (nonatomic, assign) BOOL pendingRestart;
@property (nonatomic, assign) long restartBaselinePid;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) NSTimeInterval pendingSince;
@property (nonatomic, copy) NSString *lastServiceLine;
@property (nonatomic, assign) BOOL didInitialLoad;
@property (nonatomic, strong) NSTimer *heartbeatTimer;
@property (nonatomic, strong) NSDictionary *statsCache;
@property (nonatomic, assign) NSTimeInterval statsAt;
@property (nonatomic, assign) NSTimeInterval usageMtime;
@property (nonatomic, assign) unsigned long long usageSize;
@property (nonatomic, assign) BOOL statsReloading;
@property (nonatomic, assign) NSTimeInterval deadSince;
@property (nonatomic, assign) int healAttempts;
@property (nonatomic, assign) NSTimeInterval lastHealAt;
@property (nonatomic, assign) NSUInteger statsTick;
@property (nonatomic, assign) NSInteger refreshRetry;
@property (nonatomic, strong) NSMutableArray<NSString *> *restoreBakDirs;
@property (nonatomic, assign) BOOL restoreRollbackPending;
@property (nonatomic, assign) NSTimeInterval restoreDeadline;
@property (nonatomic, strong) NSDictionary *totalCache;
@property (nonatomic, assign) NSTimeInterval totalAt;
@property (nonatomic, assign) BOOL totalLoading;
@property (nonatomic, copy) NSString *latestVersion;
@property (nonatomic, assign) NSTimeInterval updateCheckedAt;
@property (nonatomic, assign) BOOL updateChecking;
@property (nonatomic, assign) BOOL updateNoNewFlash;
@property (nonatomic, assign) BOOL updateFailedFlash;
@property (nonatomic, copy) NSString *pluginVersionCache;
@end

@interface MagpieRootListController ()
@property (nonatomic, copy) NSString *cachedWebKey;
- (void)applyServiceLineToSpecifier;
- (CGFloat)fitFontSizeForText:(NSString *)txt base:(CGFloat)base maxWidth:(CGFloat)w;
- (void)appWillEnterForeground:(NSNotification *)n;
- (void)appDidBecomeActive:(NSNotification *)n;
- (NSDictionary *)usageStats;
- (NSDictionary *)parseTodayStats;
- (void)checkUsageFileChanged;
- (id)requestText:(PSSpecifier *)spec;
- (id)totalText:(PSSpecifier *)spec;
- (id)versionText:(PSSpecifier *)spec;
- (NSString *)localVersion;
- (NSString *)pluginVersionText:(PSSpecifier *)spec;
- (void)refreshVersionRow;
- (void)styleVersionButton:(UIButton *)b;
- (void)showUpdateHint;
- (void)checkUpdateTapped:(UIButton *)b;
- (void)checkUpdate:(PSSpecifier *)spec;
- (NSString *)humanCount:(long)n;
- (NSDictionary *)computeTotalStats;
- (id)usageText:(PSSpecifier *)spec;
- (id)providersText:(PSSpecifier *)spec;
- (void)copyPanel:(PSSpecifier *)spec;
- (void)copyGateway:(PSSpecifier *)spec;
- (NSString *)webKey;
- (NSString *)panelURLString;
- (void)showUsageDetail;
- (void)showProviderDetail;
- (void)showTotalDetail;
- (void)autoHealTick;
- (void)statsHitTapped:(UIButton *)sender;
- (void)presentSheet:(UIViewController *)vc rows:(NSInteger)rows;
- (void)backupNow:(PSSpecifier *)spec;
- (void)restoreBackup:(PSSpecifier *)spec;
- (void)exportBackup:(PSSpecifier *)spec;
- (void)writeFlag:(NSString *)v;
- (NSArray<NSString *> *)backupCritical;
- (NSArray<NSString *> *)backupBlacklistForScope:(NSString *)scope;
- (void)performBackupWithScope:(NSString *)scope;
- (void)addFileAtPath:(NSString *)full key:(NSString *)key to:(NSMutableDictionary *)files;
- (NSArray<NSString *> *)backupPaths;
- (void)trimBackups;
- (void)performRestore:(NSString *)path;
- (void)waitStoppedThenRestore:(NSDictionary *)files tries:(int)n;
- (void)applyBackupFiles:(NSDictionary *)files;
- (NSString *)destPathForKey:(NSString *)key;
- (void)finishRestoreSuccess;
- (void)rollbackRestore;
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
    [self applyServiceLineToSpecifier];   // 表头一出生就是完整文案，避免先显示 plist 里的「服务」
    [self syncRestartButton];
    return cached;
}

// 只更新 specifier 的 label，不碰视图
- (void)applyServiceLineToSpecifier {
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *i = [sp propertyForKey:@"id"];
        if (i && [i isEqualToString:@"serviceGroup"]) {
            [sp setProperty:[self serviceLine] forKey:@"label"];
            return;
        }
    }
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
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    BOOL on = ![self isRestarting];
    for (UITableViewCell *c in tv.visibleCells) {
        UIButton *b = (UIButton *)[c.contentView viewWithTag:9001];
        if (b) b.enabled = on;
    }
}

#pragma mark 状态行（单行 + SF 心跳图标）

- (NSString *)serviceLine {
    // 过渡态：只显示意图态 + 旧 PID（便于确认重启是否换进程），
    // 不拼心跳/运行时长——这些来自旧 status.json，会误导。
    if (self.pendingPhase) {
        NSDictionary *pst = [self statusDict];
        long ppid = [pst[@"pid"] longValue];
        NSMutableString *ps = [NSMutableString stringWithFormat:@"服务：%@", self.pendingPhase];
        if (ppid > 0) [ps appendFormat:@"  PID: %ld", ppid];
        return ps;
    }

    NSString *ph = [self currentPhase];
    NSString *cn = [self phaseChinese:ph];
    if ([ph isEqualToString:@"stopped"] || [ph isEqualToString:@"unknown"]) {
        // 开关已开但 status.json 还是旧的 stopped：说明守护进程正在拉起（装机/外部重启）
        if ([[self flagValue] isEqualToString:@"1"]) {
            NSDictionary *sst = [self statusDict];
            long sts = [sst[@"ts"] longValue];
            long sage = sts > 0 ? (long)([[NSDate date] timeIntervalSince1970] - sts) : -1;
            if (sage < 0 || sage <= 8) return @"服务：启动中···";
            return @"服务：未运行（开关已开）";
        }
        return [NSString stringWithFormat:@"服务：%@", cn];
    }

    NSDictionary *st = [self statusDict];
    long pid   = [st[@"pid"] longValue];
    long since = [st[@"since"] longValue];

    NSMutableString *s = [NSMutableString stringWithFormat:@"服务：%@", cn];
    if (pid > 0) [s appendFormat:@"  PID: %ld", pid];

    // 运行时长：到哪一级才显示哪一级（秒 → 分秒 → 时分秒 → 天时分）
    if (since > 0) {
        long up = (long)([[NSDate date] timeIntervalSince1970] - since);
        long d = up / 86400, h = (up % 86400) / 3600;
        long m = (up % 3600) / 60, sec = up % 60;
        if (d > 0)      [s appendFormat:@"  · 已运行 %ld天%ld小时%ld分", d, h, m];
        else if (h > 0) [s appendFormat:@"  · 已运行 %ld小时%ld分%ld秒", h, m, sec];
        else if (m > 0) [s appendFormat:@"  · 已运行 %ld分%ld秒", m, sec];
        else            [s appendFormat:@"  · 已运行 %ld秒", sec];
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

- (void)applyServiceAttributed:(UILabel *)l line:(NSString *)line {
    NSString *full = [@"● " stringByAppendingString:line];
    UIFont *base = l.font ?: [UIFont systemFontOfSize:13.0];
    // 行内自适应：超出可用宽度按比例缩字号，最小 10pt，绝不截断
    CGFloat avail = l.superview.bounds.size.width - 32.0;
    CGFloat need = [full sizeWithAttributes:@{NSFontAttributeName: base}].width;
    UIFont *font = base;
    if (avail > 0 && need > avail) {
        CGFloat fs = MAX(10.0, floor(base.pointSize * avail / need * 10.0) / 10.0);
        font = [UIFont systemFontOfSize:fs];
    }
    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:full];
    [as addAttribute:NSFontAttributeName value:font range:NSMakeRange(0, full.length)];
    [as addAttribute:NSForegroundColorAttributeName value:[self serviceDotColor]
                range:NSMakeRange(0, 1)];
    if (full.length > 2) {
        [as addAttribute:NSForegroundColorAttributeName
                    value:[UIColor secondaryLabelColor]
                    range:NSMakeRange(2, full.length - 2)];
    }
    l.attributedText = as;
}

// 行内自适应：宽度不够就按比例缩小字号，最小 11pt，绝不截断
- (CGFloat)fitFontSizeForText:(NSString *)txt base:(CGFloat)base maxWidth:(CGFloat)w {
    if (txt.length == 0 || w <= 0) return base;
    UIFont *f = [UIFont monospacedDigitSystemFontOfSize:base weight:UIFontWeightRegular];
    CGFloat need = [txt sizeWithAttributes:@{NSFontAttributeName: f}].width;
    if (need <= w) return base;
    CGFloat size = floor(base * w / need * 10.0) / 10.0;   // 精确到 0.1pt，避免抖动
    return MAX(11.0, size);
}

- (void)dyeStatsCell:(UITableViewCell *)cell ident:(NSString *)ident {
    UIFont *mono = [UIFont monospacedDigitSystemFontOfSize:15.0 weight:UIFontWeightRegular];
    NSString *txt = nil;
    UIColor *color = [UIColor labelColor];
    NSRange accent = NSMakeRange(NSNotFound, 0);

    if ([ident isEqualToString:@"reqRow"]) {
        txt = [self requestText:nil];
        NSRange r = [txt rangeOfString:@"失败"];
        if (r.location != NSNotFound) {
            accent = NSMakeRange(r.location, txt.length - r.location);
        } else {
            color = [UIColor systemGreenColor];
        }
    } else if ([ident isEqualToString:@"usageRow"]) {
        txt = [self usageText:nil];
    } else if ([ident isEqualToString:@"totalRow"]) {
        txt = [self totalText:nil];
        color = [UIColor secondaryLabelColor];
    } else if ([ident isEqualToString:@"providerRow"]) {
        txt = [self providersText:nil];
        NSDictionary *st = [self usageStats];
        NSInteger cnt = [st[@"providerCount"] integerValue];
        NSDictionary *prov = st[@"providers"];
        NSInteger active = 0;
        for (NSString *k in prov) {
            if ([prov[k][@"req"] longValue] > 0) active++;
        }
        color = (cnt > 0 && active >= cnt) ? [UIColor systemGreenColor]
                                           : [UIColor systemOrangeColor];
        if (cnt == 0) color = [UIColor secondaryLabelColor];
    }
    if (!txt) return;

    // 可用宽度：cell 宽 - 左边标签 - 右边内边距，留呼吸空间
    CGFloat avail = cell.contentView.bounds.size.width - 120.0;
    if (avail > 0) {
        CGFloat fs = [self fitFontSizeForText:txt base:15.0 maxWidth:avail];
        if (fs < 14.9) mono = [UIFont monospacedDigitSystemFontOfSize:fs
                                                              weight:UIFontWeightRegular];
    }

    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:txt];
    [as addAttribute:NSFontAttributeName value:mono range:NSMakeRange(0, txt.length)];
    [as addAttribute:NSForegroundColorAttributeName value:color range:NSMakeRange(0, txt.length)];
    if (accent.location != NSNotFound) {
        [as addAttribute:NSForegroundColorAttributeName
                    value:[UIColor systemRedColor] range:accent];
    }
    UILabel *dl = cell.detailTextLabel;
    if (![dl.attributedText isEqualToAttributedString:as]) {
        dl.attributedText = as;
        // 文本长度变化后必须让 label 重算宽度，
        // 否则 PSStaticTextCell 沿用首次布局的宽度，长文本被截断成 "1,732..."
        [dl invalidateIntrinsicContentSize];
        [cell setNeedsLayout];
        [cell layoutIfNeeded];
        // 布局过程可能把 attributedText 重置成纯文本，这里再补一次，保证最终状态确定
        if (![dl.attributedText isEqualToAttributedString:as]) dl.attributedText = as;
    }
}

- (void)applyStatsColors {
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    for (UITableViewCell *c in tv.visibleCells) {
        NSIndexPath *ip = [tv indexPathForCell:c];
        if (!ip) continue;
        PSSpecifier *sp = [self specifierAtIndexPath:ip];
        NSString *ident = [sp propertyForKey:@"id"];
        if ([ident isEqualToString:@"reqRow"] || [ident isEqualToString:@"usageRow"]
            || [ident isEqualToString:@"totalRow"] || [ident isEqualToString:@"providerRow"]) {
            [self dyeStatsCell:c ident:ident];
        }
    }
}

- (NSString *)dataAgeText {
    if (self.statsAt <= 0) return @"等待解析";
    long age = (long)([[NSDate date] timeIntervalSince1970] - self.statsAt);
    if (age < 2)  return @"刚刚";
    if (age < 60) return [NSString stringWithFormat:@"%ld 秒前", age];
    if (age < 3600) return [NSString stringWithFormat:@"%ld 分前", age / 60];
    return [NSString stringWithFormat:@"%ld 小时前", age / 3600];
}

- (void)clearStatsClockInView:(UIView *)view {
    // header view 会被不同 section 复用，复用前必须把我们的时钟 label 摘掉
    UILabel *r = (UILabel *)[view viewWithTag:9005];
    if (r) [r removeFromSuperview];
}

- (void)applyStatsHeaderToView:(UIView *)view {
    UILabel *left = [self firstLabelIn:view];
    if (!left) return;
    left.text = @"统计";
    left.textColor = [UIColor labelColor];
    if (!left.font) left.font = [UIFont systemFontOfSize:13.0];
    left.numberOfLines = 1;
    left.lineBreakMode = NSLineBreakByClipping;
    left.adjustsFontSizeToFitWidth = YES;
    left.minimumScaleFactor = 0.8;

    // 右侧单独一个 label，右对齐显示更新时间
    UILabel *right = (UILabel *)[view viewWithTag:9005];
    if (!right) {
        right = [[UILabel alloc] initWithFrame:CGRectZero];
        right.tag = 9005;
        right.textAlignment = NSTextAlignmentRight;
        right.textColor = [UIColor secondaryLabelColor];
        right.backgroundColor = [UIColor clearColor];
        right.numberOfLines = 1;
        [view addSubview:right];
    }
    NSString *age = [self dataAgeText];
    NSString *newText = [NSString stringWithFormat:@"更新于 %@", age];
    if (![right.text isEqualToString:newText]) right.text = newText;   // 相同就不重绘，减少闪动
    right.font = left.font;
    right.lineBreakMode = NSLineBreakByClipping;
    right.adjustsFontSizeToFitWidth = YES;
    right.minimumScaleFactor = 0.8;
    // 与下方 cell 内容区右边界对齐：卡片 16pt 外边距 + 16pt 内边距 = 32pt
    CGFloat inset = 32.0;
    CGFloat w = view.bounds.size.width - inset * 2.0;
    CGFloat h = left.frame.size.height > 0 ? left.frame.size.height : 18.0;
    if (w > 0) right.frame = CGRectMake(inset, left.frame.origin.y, w, h);
    [view bringSubviewToFront:right];
}

- (void)refreshStatsHeader {
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    NSInteger sec = [self statsSectionIndex];
    if ([tv numberOfSections] <= sec) return;
    UIView *hv = [tv headerViewForSection:sec];
    if (!hv) return;
    [self applyStatsHeaderToView:hv];
}

- (UIColor *)serviceDotColor {
    if (self.pendingPhase) return [UIColor systemOrangeColor];
    NSString *ph = [self currentPhase];
    if ([ph isEqualToString:@"running"])  return [UIColor systemGreenColor];
    if ([ph isEqualToString:@"stopped"])  return [UIColor systemRedColor];
    return [UIColor systemOrangeColor];
}

- (NSInteger)statsSectionIndex {
    NSInteger idx = 0;
    for (PSSpecifier *sp in [self cachedSpecs]) {
        if (![[sp propertyForKey:@"cell"] isEqualToString:@"PSGroupCell"]) continue;
        if ([[sp propertyForKey:@"label"] isEqualToString:@"统计"]) return idx;
        idx++;
    }
    return 1;
}

- (NSInteger)serviceSectionIndex {
    NSInteger idx = 0;
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *i = [sp propertyForKey:@"id"];
        if (i && [i isEqualToString:@"serviceGroup"]) return idx;
        if ([[sp propertyForKey:@"cell"] isEqualToString:@"PSGroupCell"]) idx++;
    }
    return 0;
}

- (void)refreshServiceGroup {
    NSString *line = [self serviceLine];
    [self applyServiceLineToSpecifier];

    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;

    NSInteger sec = [self serviceSectionIndex];
    UIView *hv = [tv numberOfSections] > sec ? [tv headerViewForSection:sec] : nil;
    UILabel *l = hv ? [self firstLabelIn:hv] : nil;
    if (!l) {
        // header 尚未布局：下一轮 runloop 再试一次（最多一次，避免死循环）
        if (self.refreshRetry < 1) {
            self.refreshRetry++;
            __weak typeof(self) wself = self;
            dispatch_async(dispatch_get_main_queue(), ^{ [wself refreshServiceGroup]; });
        }
        self.lastServiceLine = nil;
        return;
    }
    self.refreshRetry = 0;
    [self applyServiceAttributed:l line:line];
    l.numberOfLines = 1;
    l.lineBreakMode = NSLineBreakByClipping;
    CGFloat w = hv.bounds.size.width - 32.0;
    if (w > 0) l.frame = CGRectMake(16.0, l.frame.origin.y, w, l.frame.size.height);
    l.adjustsFontSizeToFitWidth = YES;      // 兜底：仍然超出就再压一点
    l.minimumScaleFactor = 0.75;
    self.lastServiceLine = line;
}

- (void)startHeartbeat {
    [self.heartbeatTimer invalidate];
    __weak typeof(self) wself = self;
    // 必须挂 NSRunLoopCommonModes：默认模式在滚动/触摸（UITrackingRunLoopMode）时会被挂起
    NSTimer *t = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        [wself refreshServiceGroup];
        [wself autoHealTick];
        wself.statsTick++;
        if (wself.statsTick % 2 == 0) {            // 0.5s × 2 = 1s
            [wself refreshStatsHeader];
        }
        if (wself.statsTick % 10 == 0) {           // 0.5s × 10 = 5s
            [wself checkUsageFileChanged];
            [wself applyStatsColors];              // 兜底：颜色被重置时补回来
        }
        if (wself.statsTick % 30 == 0) {           // 0.5s × 30 = 15s
            // 不 reload：reloadSpecifier 会重建 cell，PSStaticTextCell 把 textColor 重置为灰
            // 原地重绘即可，dyeStatsCell 内部会重新取数并上色
            [wself applyStatsColors];
        }
    }];
    self.heartbeatTimer = t;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
}

#pragma mark 统计

// 读 usage.jsonl，只统计今天；20 秒缓存，避免每秒心跳反复解析大文件
- (NSDictionary *)parseTodayStats {
    long req = 0, inTok = 0, outTok = 0, err = 0;
    NSMutableDictionary *perProvider = [NSMutableDictionary dictionary];
    NSMutableDictionary *perModel = [NSMutableDictionary dictionary];

    NSString *raw = [NSString stringWithContentsOfFile:USAGE_FILE encoding:NSUTF8StringEncoding error:NULL];
    if (raw.length) {
        NSISO8601DateFormatter *f = [[NSISO8601DateFormatter alloc] init];
        f.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        NSCalendar *cal = [NSCalendar currentCalendar];

        // 只看最后 4000 行，今天的记录都在尾部
        NSArray<NSString *> *lines = [raw componentsSeparatedByString:@"\n"];
        NSUInteger start = lines.count > 4000 ? lines.count - 4000 : 0;
        for (NSUInteger i = start; i < lines.count; i++) {
            NSString *ln = lines[i];
            if (ln.length < 10) continue;
            NSData *d = [ln dataUsingEncoding:NSUTF8StringEncoding];
            id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
            if (![o isKindOfClass:[NSDictionary class]]) continue;
            NSString *ts = o[@"t"];
            if (![ts isKindOfClass:[NSString class]]) continue;
            NSDate *date = [f dateFromString:ts];
            if (!date || ![cal isDateInToday:date]) continue;

            req++;
            inTok  += [o[@"in"] longValue];
            outTok += [o[@"out"] longValue];
            long st = [o[@"status"] longValue];
            BOOL bad = (st != 0 && st != 200);
            if (bad) err++;

            NSString *pv = o[@"provider"] ?: @"?";
            NSMutableDictionary *p = perProvider[pv];
            if (!p) { p = [NSMutableDictionary dictionary]; perProvider[pv] = p; }
            p[@"req"] = @([p[@"req"] longValue] + 1);
            if (bad) p[@"err"] = @([p[@"err"] longValue] + 1);

            NSString *md = o[@"model"] ?: @"?";
            NSMutableDictionary *m = perModel[md];
            if (!m) { m = [NSMutableDictionary dictionary]; perModel[md] = m; }
            m[@"req"] = @([m[@"req"] longValue] + 1);
            m[@"in"]  = @([m[@"in"]  longValue] + [o[@"in"] longValue]);
            m[@"out"] = @([m[@"out"] longValue] + [o[@"out"] longValue]);
            if (bad) m[@"err"] = @([m[@"err"] longValue] + 1);
        }
    }

    NSInteger providerCount = 0;
    NSData *pd = [NSData dataWithContentsOfFile:PROVIDERS_FILE];
    if (pd) {
        id po = [NSJSONSerialization JSONObjectWithData:pd options:0 error:NULL];
        if ([po isKindOfClass:[NSDictionary class]] && [po[@"providers"] isKindOfClass:[NSArray class]])
            providerCount = [po[@"providers"] count];
    }
    // 读不到配置（权限被重置等）时，用今日出现过的供应商数量兜底，避免显示 0 个
    if (providerCount == 0 && perProvider.count > 0) providerCount = perProvider.count;

    return @{ @"req": @(req), @"in": @(inTok), @"out": @(outTok), @"err": @(err),
              @"providers": perProvider, @"models": perModel,
              @"providerCount": @(providerCount) };
}

- (NSDictionary *)usageStats {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (self.statsCache && now - self.statsAt < 20) return self.statsCache;
    NSDictionary *st = [self parseTodayStats];
    self.statsCache = st;
    self.statsAt = now;
    return st;
}

- (void)checkUsageFileChanged {
    NSDictionary *attrs = [[NSFileManager defaultManager]
                           attributesOfItemAtPath:USAGE_FILE error:NULL];
    if (!attrs) return;
    NSTimeInterval mt = [attrs[NSFileModificationDate] timeIntervalSince1970];
    unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
    if (mt == self.usageMtime && sz == self.usageSize) return;   // 文件没变，数据就是旧的
    self.usageMtime = mt;
    self.usageSize = sz;
    if (self.statsReloading) return;
    self.statsReloading = YES;

    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *st = [wself parseTodayStats];
        dispatch_async(dispatch_get_main_queue(), ^{
            wself.statsCache = st;
            wself.statsAt = [[NSDate date] timeIntervalSince1970];   // 真实解析完成时刻
            wself.statsReloading = NO;
            [wself applyStatsColors];          // 原地重绘，不重建 cell
            [wself refreshStatsHeader];
        });
    });
}

- (NSString *)humanTokens:(long)v {
    if (v >= 1000000) return [NSString stringWithFormat:@"%.1fM", v / 1000000.0];
    if (v >= 1000)    return [NSString stringWithFormat:@"%.1fK", v / 1000.0];
    return [NSString stringWithFormat:@"%ld", v];
}

- (id)requestText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self usageStats];
    long req = [st[@"req"] longValue], err = [st[@"err"] longValue];
    if (req == 0) return @"今日暂无请求";
    if (err > 0) return [NSString stringWithFormat:@"%ld 次 · 失败 %ld 次", req, err];
    return [NSString stringWithFormat:@"%ld 次 · 全部成功", req];
}

- (NSString *)humanCount:(long)n {
    NSNumberFormatter *f = [[NSNumberFormatter alloc] init];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    return [f stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", n];
}

- (NSDictionary *)computeTotalStats {
    NSString *raw = [NSString stringWithContentsOfFile:USAGE_FILE
                                               encoding:NSUTF8StringEncoding error:NULL];
    if (!raw.length) return @{@"req": @0, @"in": @0, @"out": @0, @"err": @0,
                              @"cache": @0, @"models": @{}, @"providers": @{}};
    long req = 0, inT = 0, outT = 0, err = 0, cacheRead = 0;
    NSMutableDictionary *perModel = [NSMutableDictionary dictionary];
    NSMutableDictionary *perProvider = [NSMutableDictionary dictionary];
    NSArray<NSString *> *lines = [raw componentsSeparatedByString:@"\n"];
    for (NSString *ln in lines) {
        if (ln.length < 10) continue;
        NSData *d = [ln dataUsingEncoding:NSUTF8StringEncoding];
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if (![o isKindOfClass:[NSDictionary class]]) continue;
        if (![o[@"t"] isKindOfClass:[NSString class]]) continue;
        req++;
        long i0 = [o[@"in"] longValue], o0 = [o[@"out"] longValue];
        inT  += i0;
        outT += o0;
        cacheRead += [o[@"cache_read"] longValue];
        long sc = [o[@"status"] longValue];
        BOOL bad = (sc != 0 && sc != 200);
        if (bad) err++;

        NSString *md = o[@"model"] ?: @"?";
        NSMutableDictionary *m = perModel[md];
        if (!m) { m = [NSMutableDictionary dictionary]; perModel[md] = m; }
        m[@"req"] = @([m[@"req"] longValue] + 1);
        m[@"in"]  = @([m[@"in"]  longValue] + i0);
        m[@"out"] = @([m[@"out"] longValue] + o0);
        if (bad) m[@"err"] = @([m[@"err"] longValue] + 1);

        NSString *pv = o[@"provider"] ?: @"?";
        NSMutableDictionary *pp = perProvider[pv];
        if (!pp) { pp = [NSMutableDictionary dictionary]; perProvider[pv] = pp; }
        pp[@"req"] = @([pp[@"req"] longValue] + 1);
        pp[@"in"]  = @([pp[@"in"]  longValue] + i0);
        pp[@"out"] = @([pp[@"out"] longValue] + o0);
        if (bad) pp[@"err"] = @([pp[@"err"] longValue] + 1);
    }
    return @{@"req": @(req), @"in": @(inT), @"out": @(outT), @"err": @(err),
             @"cache": @(cacheRead), @"models": perModel, @"providers": perProvider};
}

- (NSString *)pluginVersionText:(PSSpecifier *)__unused spec {
    // 这是 MagpiePrefs 设置插件自身的版本，不是 Node 插件
    NSBundle *b = [NSBundle bundleForClass:[self class]];
    NSString *v = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![v isKindOfClass:[NSString class]] || !v.length)
        v = [b objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"1.0";
    return v;
}

- (void)styleVersionButton:(UIButton *)b {
    NSString *title; UIColor *tint; BOOL on = YES;
    if (self.updateChecking) {
        title = @"检查中···"; tint = [UIColor secondaryLabelColor]; on = NO;
    } else if (self.updateFailedFlash) {
        title = @"检查失败"; tint = [UIColor systemRedColor];
    } else if (self.updateNoNewFlash) {
        title = @"无新版本"; tint = [UIColor systemGreenColor];
    } else if (self.latestVersion.length &&
               ![[self localVersion] isEqualToString:self.latestVersion]) {
        title = @"有新版本"; tint = [UIColor systemOrangeColor];
    } else {
        title = @"检查更新"; tint = [UIColor systemBlueColor];
    }
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:tint forState:UIControlStateNormal];
    b.enabled = on;
    b.alpha = on ? 1.0 : 0.45;
    [b sizeToFit];
}

- (void)refreshVersionRow {
    // 不重建 cell：accessoryView 在 reload 后容易不刷新，直接改按钮对象
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    NSString *verText = [self versionText:nil];
    for (UITableViewCell *c in tv.visibleCells) {
        UIButton *b = (UIButton *)c.accessoryView;
        if (![b isKindOfClass:[UIButton class]] || b.tag != 9004) continue;
        [self styleVersionButton:b];
        c.detailTextLabel.text = verText;
    }
}

- (void)showUpdateHint {
    NSString *local = [self localVersion];
    NSString *body = [NSString stringWithFormat:
        @"当前 %@，上游最新 %@。\n\n上游只发 macOS 版，iOS 需要重新移植（改 LC_BUILD_VERSION 平台号 + dylib 路径），不能直接替换。",
        local, self.latestVersion ?: @"未知"];
    if (self.presentedViewController != nil) {
        [self flashMessage:[NSString stringWithFormat:@"发现新版本 %@", self.latestVersion]];
        return;
    }
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"发现新版本 %@", self.latestVersion ?: @""]
                         message:body
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"查看更新说明" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *__unused a) {
        NSURL *ru = [NSURL URLWithString:@"https://github.com/yetone/magpie/releases"];
        [[UIApplication sharedApplication] openURL:ru options:@{} completionHandler:nil];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)checkUpdateTapped:(UIButton *)__unused b {
    if (self.updateChecking) return;
    NSString *local = [self localVersion];
    if (self.latestVersion.length && ![self.latestVersion isEqualToString:local]) {
        [self showUpdateHint];
        return;
    }
    [self checkUpdate:nil];
}

- (NSString *)localVersion {
    NSString *v = [self statusDict][@"version"];      // "magpie 0.1.5868"
    if (!v.length) return @"unknown";
    NSArray<NSString *> *parts = [v componentsSeparatedByString:@" "];
    return parts.count > 1 ? parts.lastObject : v;
}

- (id)versionText:(PSSpecifier *)__unused spec {
    NSString *local = [self localVersion];
    if (self.latestVersion.length &&
        ![self.latestVersion isEqualToString:local]) {
        return [NSString stringWithFormat:@"%@ → %@", local, self.latestVersion];
    }
    return local;
}

- (void)checkUpdate:(PSSpecifier *)__unused spec {
    if (self.updateChecking) return;
    self.updateChecking = YES;
    self.updateNoNewFlash = NO;
    self.updateFailedFlash = NO;
    [self refreshVersionRow];

    NSURL *u = [NSURL URLWithString:@"https://api.github.com/repos/yetone/magpie/releases/latest"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.timeoutInterval = 12.0;
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"MagpiePrefs" forHTTPHeaderField:@"User-Agent"];

    __weak typeof(self) wself = self;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *__unused resp, NSError *__unused err) {
        NSString *tag = nil;
        if (data) {
            id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([o isKindOfClass:[NSDictionary class]]) tag = o[@"tag_name"];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            wself.updateChecking = NO;
            if (![tag isKindOfClass:[NSString class]] || !tag.length) {
                wself.updateFailedFlash = YES;
                [wself refreshVersionRow];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    wself.updateFailedFlash = NO;
                    [wself refreshVersionRow];
                });
                return;
            }
            NSString *clean = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
            wself.latestVersion = clean;
            wself.updateCheckedAt = [[NSDate date] timeIntervalSince1970];
            [wself refreshVersionRow];   // 原地改按钮，reloadSpecifier 对 accessoryView 无效

            NSString *local = [wself localVersion];
            if ([clean isEqualToString:local]) {
                wself.updateNoNewFlash = YES;
                [wself refreshVersionRow];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    wself.updateNoNewFlash = NO;
                    [wself refreshVersionRow];
                });
                return;
            }
            NSString *body = [NSString stringWithFormat:
                @"当前 %@，上游最新 %@。\n\n上游只发 macOS 版，iOS 需要重新移植：改 LC_BUILD_VERSION 平台号 + dylib 路径，不能直接替换。",
                local, clean];
            if (wself.presentedViewController != nil) {
                [wself flashMessage:[NSString stringWithFormat:@"发现新版本 %@", clean]];
                return;
            }
            UIAlertController *ac = [UIAlertController
                alertControllerWithTitle:[NSString stringWithFormat:@"发现新版本 %@", clean]
                                 message:body
                          preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"查看更新说明"
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *__unused a) {
                NSURL *ru = [NSURL URLWithString:@"https://github.com/yetone/magpie/releases"];
                UIApplication *app = [UIApplication sharedApplication];
                [app openURL:ru options:@{} completionHandler:nil];
            }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                   style:UIAlertActionStyleCancel handler:nil]];
            [wself presentViewController:ac animated:YES completion:nil];
        });
    }];
    [task resume];
}

- (id)totalText:(PSSpecifier *)__unused spec {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL stale = (self.totalCache == nil || now - self.totalAt > 300.0);
    if (stale && !self.totalLoading) {
        self.totalLoading = YES;
        __weak typeof(self) wself = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSDictionary *st = [wself computeTotalStats];
            dispatch_async(dispatch_get_main_queue(), ^{
                wself.totalCache = st;
                wself.totalAt = [[NSDate date] timeIntervalSince1970];
                wself.totalLoading = NO;
                [st writeToFile:TOTAL_CACHE_FILE atomically:YES];
                [wself applyStatsColors];      // 原地重绘，保持 secondaryLabelColor
                dispatch_async(dispatch_get_main_queue(), ^{
                    [wself applyStatsColors];  // 下一轮 runloop 再补一次，覆盖刚上屏的 cell
                });
            });
        });
    }
    NSDictionary *c = self.totalCache;
    if (!c) return @"统计中···";
    long req = [c[@"req"] longValue];
    if (req == 0) return @"暂无记录";
    return [NSString stringWithFormat:@"%@ 次 · %@ / %@",
            [self humanCount:req],
            [self humanTokens:[c[@"in"] longValue]],
            [self humanTokens:[c[@"out"] longValue]]];
}

- (id)usageText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self usageStats];
    long req = [st[@"req"] longValue];
    long inT = [st[@"in"] longValue], outT = [st[@"out"] longValue];
    if (req == 0) return @"今日暂无用量";
    return [NSString stringWithFormat:@"输入 %@ · 输出 %@",
            [self humanTokens:inT], [self humanTokens:outT]];
}

- (id)providersText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self usageStats];
    NSInteger cnt = [st[@"providerCount"] integerValue];
    NSDictionary *prov = st[@"providers"];
    NSInteger active = 0;
    for (NSString *k in prov) {
        if ([prov[k][@"req"] longValue] > 0) active++;
    }
    if (cnt == 0) return @"尚未配置";
    return [NSString stringWithFormat:@"%ld 个 · 活跃 %ld", (long)cnt, (long)active];
}

- (void)showUsageDetail {
    NSDictionary *st = [self usageStats];
    NSDictionary *models = st[@"models"] ?: @{};
    NSMutableArray *rows = [NSMutableArray array];

    // 汇总行
    long req = [st[@"req"] longValue], err = [st[@"err"] longValue];
    NSString *reqText = err > 0
        ? [NSString stringWithFormat:@"%ld 次 · 失败 %ld 次", req, err]
        : [NSString stringWithFormat:@"%ld 次 · 全部成功", req];
    [rows addObject:@{@"name": @"今日汇总",
                      @"meta": @"请求总数与失败次数",
                      @"value": reqText}];
    [rows addObject:@{@"name": @"输入 / 输出",
                      @"meta": @"今日 token 用量",
                      @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                 MPFmtTokens([st[@"in"] longValue]),
                                 MPFmtTokens([st[@"out"] longValue])]}];

    NSArray *keys = [models.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [models[b][@"req"] compare:models[a][@"req"]];
    }];
    NSMutableArray *mrows = [NSMutableArray array];
    for (NSString *k in keys) {
        NSDictionary *m = models[k];
        long e = [m[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%ld 次%@", [m[@"req"] longValue],
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @""];
        [mrows addObject:@{@"name": k, @"meta": meta,
                           @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                      MPFmtTokens([m[@"in"] longValue]),
                                      MPFmtTokens([m[@"out"] longValue])]}];
    }
    if (mrows.count == 0) mrows = [@[@{@"name": @"今日暂无请求", @"meta": @"", @"value": @""}] mutableCopy];

    MPStatsDetailViewController *vc = [[MPStatsDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    vc.modeTitle = @"今日用量";
    vc.sections = @[@{@"title": @"概览", @"rows": rows},
                    @{@"title": @"按模型", @"rows": mrows}];
    [self presentSheet:vc rows:(NSInteger)(rows.count + mrows.count + 2)];
}

- (void)showProviderDetail {
    NSDictionary *st = [self usageStats];
    NSDictionary *prov = st[@"providers"] ?: @{};
    NSArray *keys = [prov.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [prov[b][@"req"] compare:prov[a][@"req"]];
    }];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *k in keys) {
        NSDictionary *p = prov[k];
        long e = [p[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%ld 次%@", [p[@"req"] longValue],
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @" · 全部成功"];
        [rows addObject:@{@"name": k, @"meta": meta,
                          @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                     MPFmtTokens([p[@"in"] longValue]),
                                     MPFmtTokens([p[@"out"] longValue])]}];
    }
    if (rows.count == 0) rows = [@[@{@"name": @"今日暂无请求", @"meta": @"", @"value": @""}] mutableCopy];

    MPStatsDetailViewController *vc = [[MPStatsDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    vc.modeTitle = [NSString stringWithFormat:@"今日供应商（%lu）", (unsigned long)keys.count];
    vc.sections = @[@{@"title": @"按请求数排序", @"rows": rows}];
    [self presentSheet:vc rows:(NSInteger)(rows.count + 1)];
}

#pragma mark 备份

- (NSArray<NSString *> *)backupCritical {
    return @[@"providers.json", @"plugin-auth.json", @"logins.json", @"plugins.json",
             @"plugins.yml", @"settings.json", @"gateway.json", @"cli-identity.json",
             @"install-id", @"trae-session-salt"];
}

- (NSArray<NSString *> *)backupBlacklistForScope:(NSString *)scope {
    if ([scope isEqualToString:@"main"])
        return @[@"icons", @"routing", @"library", @"auto-backups",
                 @"plugin-providers.json", @"plugin-icons.json", @"usage.jsonl", @"served.json"];
    if ([scope isEqualToString:@"plugins"])
        return @[@"icons", @"routing", @"auto-backups",
                 @"plugin-providers.json", @"plugin-icons.json", @"usage.jsonl", @"served.json"];
    return @[@"served.json"];                            // full
}

- (void)presentSheet:(UIViewController *)vc rows:(NSInteger)rows {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sh = nav.sheetPresentationController;
        if (@available(iOS 16.0, *)) {
            UISheetPresentationControllerDetent *d =
                [UISheetPresentationControllerDetent customDetentWithIdentifier:@"content"
                    resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                        CGFloat content = 44.0 + 56.0 * (CGFloat)rows + 34.0;
                        CGFloat half    = ctx.maximumDetentValue * 0.5;
                        CGFloat h       = MAX(content, half);   // 内容不足半屏也展开半屏
                        return MIN(h, ctx.maximumDetentValue);  // 内容超屏则到上限
                    }];
            // 带上 large：用户可以手动上拉到全屏
            sh.detents = @[d, UISheetPresentationControllerDetent.largeDetent];
        } else {
            sh.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                           UISheetPresentationControllerDetent.largeDetent];
        }
        sh.prefersGrabberVisible = YES;
        sh.preferredCornerRadius = 16.0;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)backupNow:(PSSpecifier *)__unused spec {
    MPBackupTypeViewController *vc = [[MPBackupTypeViewController alloc] init];
    __weak typeof(self) wself = self;
    __weak typeof(vc) wvc = vc;
    vc.onScope = ^(NSString *scope) {
        __strong typeof(wvc) svc = wvc;
        (void)svc;
        [wself performBackupWithScope:scope];
    };
    [wself presentSheet:vc rows:3];
}

- (void)addFileAtPath:(NSString *)full key:(NSString *)key to:(NSMutableDictionary *)files {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) return;
    NSData *d = [NSData dataWithContentsOfFile:full];
    if (!d.length) return;
    files[key] = [d base64EncodedStringWithOptions:0];
}

- (void)performBackupWithScope:(NSString *)scope {
    UIAlertController *busy = [UIAlertController alertControllerWithTitle:@"正在备份"
                                                                 message:@"请稍候…"
                                                          preferredStyle:UIAlertControllerStyleAlert];
    // 若上一个转场还没结束，稍后再弹，避免 "presentation in progress" 卡死
    if (self.presentedViewController != nil) {
        __weak typeof(self) wself2 = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [wself2 performBackupWithScope:scope]; });
        return;
    }
    [self presentViewController:busy animated:YES completion:nil];

    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        NSArray *block = [wself backupBlacklistForScope:scope];
        BOOL isMain = [scope isEqualToString:@"main"];

        // 1) 配置目录
        if (isMain) {
            for (NSString *n in [fm contentsOfDirectoryAtPath:CONF_DIR error:NULL] ?: @[]) {
                if ([block containsObject:n]) continue;
                if ([n hasSuffix:@".lock"] || [n hasSuffix:@".tmp"]) continue;
                [wself addFileAtPath:[CONF_DIR stringByAppendingPathComponent:n] key:n to:files];
            }
        } else {
            NSDirectoryEnumerator *en = [fm enumeratorAtPath:CONF_DIR];
            for (NSString *rel in en) {
                NSString *top = [[rel componentsSeparatedByString:@"/"] firstObject];
                if ([block containsObject:top]) { [en skipDescendants]; continue; }
                NSString *base = [rel lastPathComponent];
                if ([base hasSuffix:@".lock"] || [base hasSuffix:@".tmp"]) continue;
                NSString *key = [@".config/magpie" stringByAppendingPathComponent:rel];
                [wself addFileAtPath:[CONF_DIR stringByAppendingPathComponent:rel] key:key to:files];
            }
        }

        // 2) 插件代码
        if (!isMain) {
            for (NSString *dir in @[@"plugins-src", @"node_modules"]) {
                NSString *abs = [MAGPIE_ROOT stringByAppendingPathComponent:dir];
                NSDirectoryEnumerator *en = [fm enumeratorAtPath:abs];
                for (NSString *rel in en) {
                    NSString *key = [dir stringByAppendingPathComponent:rel];
                    [wself addFileAtPath:[abs stringByAppendingPathComponent:rel] key:key to:files];
                }
            }
        }

        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"yyyyMMdd-HHmmss";
        NSString *stamp = [df stringFromDate:[NSDate date]];
        NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
        NSDictionary *payload = @{ @"scope": scope,
                                   @"created": [iso stringFromDate:[NSDate date]] ?: @"",
                                   @"fileCount": @(files.count),
                                   @"files": files };
        NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];

        [fm createDirectoryAtPath:BACKUP_DIR withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755} error:NULL];
        NSString *path = [BACKUP_DIR stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"backup-%@-%@.json", scope, stamp]];
        BOOL ok = json && [json writeToFile:path atomically:YES];
        NSUInteger count = files.count;

        NSMutableArray *missing = [NSMutableArray array];
        if (ok && isMain) {
            for (NSString *k in [wself backupCritical]) {
                if (!files[k]) [missing addObject:k];
            }
        }
        if (ok) [wself trimBackups];

        dispatch_async(dispatch_get_main_queue(), ^{
            [busy dismissViewControllerAnimated:YES completion:^{
                if (!ok) {
                    [wself flashMessage:@"备份失败，检查存储空间"];
                } else if (missing.count) {
                    [wself flashMessage:[NSString stringWithFormat:
                        @"已备份 %lu 个文件，但缺 %lu 个关键项", (unsigned long)count,
                        (unsigned long)missing.count]];
                } else {
                    [wself flashMessage:[NSString stringWithFormat:
                        @"已备份 %lu 个文件", (unsigned long)count]];
                }
            }];
        });
    });
}

- (NSArray<NSString *> *)backupPaths {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:BACKUP_DIR error:NULL] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in names) {
        if (![n hasPrefix:@"backup-"] || ![n hasSuffix:@".json"]) continue;
        [out addObject:[BACKUP_DIR stringByAppendingPathComponent:n]];
    }
    [out sortUsingSelector:@selector(compare:)];
    return [[out reverseObjectEnumerator] allObjects];   // 最新在前
}

- (void)trimBackups {
    NSArray *paths = [self backupPaths];
    if (paths.count <= 8) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSUInteger i = 8; i < paths.count; i++) [fm removeItemAtPath:paths[i] error:NULL];
}

- (void)restoreBackup:(PSSpecifier *)__unused spec {
    NSArray *paths = [MPBackupListViewController scanBackups];
    if (paths.count == 0) { [self flashMessage:@"还没有备份"]; return; }

    MPBackupListViewController *vc = [[MPBackupListViewController alloc] init];
    vc.modeTitle = @"选择要恢复的备份";
    __weak typeof(self) wself = self;
    __weak typeof(vc) wvc = vc;
    vc.onPick = ^(NSString *path) {
        __strong typeof(wvc) svc = wvc;
        if (!svc) return;

        NSData *jd = [NSData dataWithContentsOfFile:path];
        id jo = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL] : nil;
        NSString *scope = [jo isKindOfClass:[NSDictionary class]] ? jo[@"scope"] : @"main";

        NSString *msg;
        if ([scope isEqualToString:@"plugins"]) {
            msg = @"会替换供应商、登录凭据，并整体替换插件代码（plugins-src、node_modules）。恢复后插件宿主会重启，启动失败将自动回滚。";
        } else if ([scope isEqualToString:@"full"]) {
            msg = @"会替换供应商、登录凭据、插件代码、图标、路由历史和用量日志。用量日志会被整份覆盖，建议先导出。启动失败将自动回滚插件目录。";
        } else {
            msg = @"会覆盖当前供应商/登录凭据/插件配置，恢复过程自动停服再启动。";
        }

        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"确认恢复？"
                             message:msg
                      preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"恢复" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
            [wself dismissViewControllerAnimated:YES completion:^{
                [wself performRestore:path];
            }];
        }]];
        [svc presentViewController:ac animated:YES completion:nil];
    };
    [self presentSheet:vc rows:(NSInteger)[MPBackupListViewController scanBackups].count];
}

- (void)exportBackup:(PSSpecifier *)__unused spec {
    NSArray *paths = [MPBackupListViewController scanBackups];
    if (paths.count == 0) { [self flashMessage:@"还没有备份"]; return; }

    MPBackupListViewController *vc = [[MPBackupListViewController alloc] init];
    vc.modeTitle = @"选择要导出的备份";
    __weak typeof(vc) wvc = vc;
    vc.onPick = ^(NSString *path) {
        __strong typeof(wvc) svc = wvc;
        if (!svc) return;
        UIActivityViewController *av = [[UIActivityViewController alloc]
            initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
        av.popoverPresentationController.sourceView = svc.view;
        av.popoverPresentationController.sourceRect = CGRectMake(svc.view.bounds.size.width / 2,
                                                                  svc.view.bounds.size.height / 2, 1, 1);
        [svc presentViewController:av animated:YES completion:nil];
    };
    [self presentSheet:vc rows:(NSInteger)[MPBackupListViewController scanBackups].count];
}

- (void)performRestore:(NSString *)path {
    NSData *d = [NSData dataWithContentsOfFile:path];
    id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
    NSDictionary *files = [o isKindOfClass:[NSDictionary class]] ? o[@"files"] : nil;
    if (![files isKindOfClass:[NSDictionary class]] || files.count == 0) {
        [self flashMessage:@"备份文件无效"];
        return;
    }
    BOOL hasProviders = files[@"providers.json"] || files[@".config/magpie/providers.json"];
    BOOL hasPlugins   = files[@"plugins.json"]   || files[@".config/magpie/plugins.json"];
    if (!hasProviders && !hasPlugins) {
        [self flashMessage:@"这份备份缺少 providers/plugins，恢复会把配置清空，已拒绝"];
        return;
    }
    self.pendingPhase = @"恢复中···";
    self.lastServiceLine = nil;
    [self refreshServiceGroup];
    [self writeFlag:@"0"];                              // 先停服
    [self waitStoppedThenRestore:files tries:0];
}

- (void)waitStoppedThenRestore:(NSDictionary *)files tries:(int)n {
    NSString *ph = [self currentPhase];
    if ([ph isEqualToString:@"stopped"] || n >= 24) {
        [self applyBackupFiles:files];
        return;
    }
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [wself waitStoppedThenRestore:files tries:n + 1];
    });
}

- (NSString *)destPathForKey:(NSString *)key {
    if ([key hasPrefix:@".config/magpie/"])
        return [CONF_DIR stringByAppendingPathComponent:[key substringFromIndex:15]];
    if ([key hasPrefix:@"plugins-src/"] || [key hasPrefix:@"node_modules/"])
        return [MAGPIE_ROOT stringByAppendingPathComponent:key];
    return [CONF_DIR stringByAppendingPathComponent:key];      // 旧档裸文件名
}

- (void)finishRestoreSuccess {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in self.restoreBakDirs) {
        NSString *bak = [[MAGPIE_ROOT stringByAppendingPathComponent:dir]
                         stringByAppendingString:@".restore-bak"];
        [fm removeItemAtPath:bak error:NULL];
    }
    self.restoreBakDirs = nil;
    self.restoreRollbackPending = NO;
    [self flashMessage:@"插件代码已替换，旧版本已清理"];
}

- (void)rollbackRestore {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in self.restoreBakDirs) {
        NSString *full = [MAGPIE_ROOT stringByAppendingPathComponent:dir];
        NSString *bak  = [full stringByAppendingString:@".restore-bak"];
        [fm removeItemAtPath:full error:NULL];
        [fm moveItemAtPath:bak toPath:full error:NULL];
    }
    self.restoreBakDirs = nil;
    self.restoreRollbackPending = NO;
    [self writeFlag:@"0"];
    [self flashMessage:@"恢复后启动失败，插件目录已回滚，服务保持停止"];
}

- (void)applyBackupFiles:(NSDictionary *)files {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 含插件/全量档：先把旧目录改名留底，失败可回滚
    BOOL hasPlugin = NO;
    for (NSString *k in files) {
        if ([k hasPrefix:@"plugins-src/"] || [k hasPrefix:@"node_modules/"]) { hasPlugin = YES; break; }
    }
    if (hasPlugin) {
        self.restoreBakDirs = [NSMutableArray array];
        for (NSString *dir in @[@"node_modules", @"plugins-src"]) {
            NSString *full = [MAGPIE_ROOT stringByAppendingPathComponent:dir];
            NSString *bak  = [full stringByAppendingString:@".restore-bak"];
            [fm removeItemAtPath:bak error:NULL];
            if ([fm fileExistsAtPath:full]) {
                if ([fm moveItemAtPath:full toPath:bak error:NULL])
                    [self.restoreBakDirs addObject:dir];
            }
        }
    }

    NSUInteger ok = 0, fail = 0;
    for (NSString *n in files) {
        NSString *b64 = files[n];
        if (![b64 isKindOfClass:[NSString class]]) continue;
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
        if (!d) continue;
        NSString *full = [self destPathForKey:n];
        NSString *parent = [full stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:parent withIntermediateDirectories:YES
                         attributes:nil error:NULL];
        if ([d writeToFile:full atomically:YES]) {
            [fm setAttributes:@{NSFilePosixPermissions: @0640}
                 ofItemAtPath:full error:NULL];
            ok++;
        } else {
            fail++;
        }
    }

    [self writeFlag:@"1"];
    self.pendingPhase = @"启动中···";
    self.lastServiceLine = nil;
    self.restoreRollbackPending = hasPlugin;
    self.restoreDeadline = [[NSDate date] timeIntervalSince1970] + 90.0;
    [self refreshServiceGroup];
    [self startPolling];
    if (hasPlugin) {
        [self flashMessage:[NSString stringWithFormat:@"已恢复 %lu 个文件（%lu 个失败），正在启动插件宿主",
                            (unsigned long)ok, (unsigned long)fail]];
    } else {
        [self flashMessage:[NSString stringWithFormat:@"已恢复 %lu 个文件，正在启动",
                            (unsigned long)ok]];
    }
}

- (void)writeFlag:(NSString *)v {
    [v writeToFile:FLAG_FILE atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}


- (void)copyPanel:(PSSpecifier *)__unused spec {
    NSString *u = [self panelURLString];
    [UIPasteboard generalPasteboard].string = u;
    [self flashMessage:[NSString stringWithFormat:@"已复制：%@", u]];
}

- (void)copyGateway:(PSSpecifier *)__unused spec {
    NSString *u = @"http://127.0.0.1:3425/v1";
    [UIPasteboard generalPasteboard].string = u;
    [self flashMessage:[NSString stringWithFormat:@"已复制：%@", u]];
}

// 服务自愈：enabled=1 但连续 30 秒不在 running，自动拉起；5 分钟最多 2 次，连败 3 次停手
- (void)autoHealTick {
    if (![[self flagValue] isEqualToString:@"1"]) { self.deadSince = 0; return; }
    if ([self isRestarting] || self.pendingRestart) return;

    NSString *ph = [self currentPhase];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    if ([ph isEqualToString:@"running"]) {
        self.deadSince = 0;
        // 稳定运行超过 5 分钟就重置失败计数
        NSDictionary *st = [self statusDict];
        long since = [st[@"since"] longValue];
        if (since > 0 && now - since > 300) self.healAttempts = 0;
        return;
    }

    if (self.deadSince == 0) { self.deadSince = now; return; }
    if (now - self.deadSince < 30) return;           // 未满 30 秒不动
    if (self.healAttempts >= 3) return;              // 连败 3 次停手
    if (now - self.lastHealAt < 300 && self.healAttempts >= 2) return;  // 5 分钟内最多 2 次

    self.healAttempts++;
    self.lastHealAt = now;
    [self restartService:nil];
}

- (id)panelText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3430"; }
- (id)engineText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3431"; }
- (id)gatewayText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3425"; }

#pragma mark 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appWillEnterForeground:)
               name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification object:nil];
}

// 回到前台：系统会重建 section header，必须赶在重绘前写入完整文案
- (void)appWillEnterForeground:(NSNotification *)__unused n {
    [self applyServiceLineToSpecifier];
    [self refreshServiceGroup];
}

- (void)appDidBecomeActive:(NSNotification *)__unused n {
    [self applyServiceLineToSpecifier];
    [self refreshServiceGroup];
    [self syncSwitchState];
    if (!self.heartbeatTimer) [self startHeartbeat];   // 后台可能把定时器挂起
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    // 布局中 header 可能刚创建、文本还是 plist 里的「服务」。
    // 排到本轮 runloop 结束再刷一次，那时 header 已就位，且尚未上屏，肉眼看不到中间态。
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [wself refreshServiceGroup];
        [wself refreshStatsHeader];
    });
}

// 重启按钮注入到「服务」行右侧；统计行可点击看明细
- (void)tableView:(UITableView *)__unused tv willDisplayCell:(UITableViewCell *)cell
 forRowAtIndexPath:(NSIndexPath *)ip {
    PSSpecifier *sp = [self specifierAtIndexPath:ip];
    NSString *ident = [sp propertyForKey:@"id"];

    // B7 通用兜底：右侧文字一律不截断，宽度不够就缩字号（网关/端口/版本/备份等所有行）
    UILabel *dtl = cell.detailTextLabel;
    if (dtl) {
        dtl.lineBreakMode = NSLineBreakByClipping;
        dtl.adjustsFontSizeToFitWidth = YES;
        dtl.minimumScaleFactor = 0.7;
        dtl.numberOfLines = 1;
    }

    if ([ident isEqualToString:@"restartRow"]) {
        UIButton *b = (UIButton *)[cell.contentView viewWithTag:9001];
        if (!b) {
            b = [UIButton buttonWithType:UIButtonTypeSystem];
            [b setTitle:@"重启" forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            b.tag = 9001;
            b.translatesAutoresizingMaskIntoConstraints = NO;
            b.backgroundColor = [UIColor secondarySystemFillColor];
            b.layer.cornerRadius = 15.5;
            [b addTarget:self action:@selector(restartService:) forControlEvents:UIControlEventTouchUpInside];
            [cell.contentView addSubview:b];
            // 与「启动」开关完全同宽同高（51x31），右边缘对齐同一基线
            [NSLayoutConstraint activateConstraints:@[
                [b.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-16.0],
                [b.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
                [b.widthAnchor constraintEqualToConstant:51.0],
                [b.heightAnchor constraintEqualToConstant:31.0],
            ]];
        }
        b.enabled = ![self isRestarting];
        b.alpha = b.enabled ? 1.0 : 0.45;
    }
    if ([ident isEqualToString:@"magpieVerRow"]) {
        UIButton *b = (UIButton *)cell.accessoryView;
        if (![b isKindOfClass:[UIButton class]] || b.tag != 9004) {
            b = [UIButton buttonWithType:UIButtonTypeCustom];
            b.tag = 9004;
            b.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
            b.contentEdgeInsets = UIEdgeInsetsMake(4.0, 11.0, 4.0, 11.0);
            b.layer.cornerRadius = 13.0;
            b.layer.masksToBounds = YES;
            b.backgroundColor = [UIColor secondarySystemFillColor];
            [b addTarget:self action:@selector(checkUpdateTapped:)
         forControlEvents:UIControlEventTouchUpInside];
            cell.accessoryView = b;
        }
        [self styleVersionButton:b];
    }
    if ([ident isEqualToString:@"pluginVerRow"]) {
        cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:15.0
                                                                     weight:UIFontWeightRegular];
    }
    if ([ident isEqualToString:@"reqRow"] || [ident isEqualToString:@"usageRow"]
        || [ident isEqualToString:@"totalRow"] || [ident isEqualToString:@"providerRow"]) {
        [self dyeStatsCell:cell ident:ident];
        cell.userInteractionEnabled = YES;
        cell.contentView.userInteractionEnabled = YES;
        UIButton *hit = (UIButton *)[cell.contentView viewWithTag:9002];
        if (!hit) {
            hit = [UIButton buttonWithType:UIButtonTypeCustom];
            hit.tag = 9002;
            hit.backgroundColor = [UIColor clearColor];
            [hit addTarget:self action:@selector(statsHitTapped:) forControlEvents:UIControlEventTouchUpInside];
            [cell.contentView addSubview:hit];
        }
        hit.accessibilityLabel = ident;
        hit.frame = cell.contentView.bounds;
        hit.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView bringSubviewToFront:hit];
    }
}

- (void)showTotalDetail {
    NSDictionary *c = self.totalCache;
    if (!c || !c[@"models"] || !c[@"providers"]) {
        self.totalAt = 0;                 // 强制下次重算（旧格式缓存无分组字段）
        [self applyStatsColors];
        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"累计统计"
                             message:@"正在统计全量记录，稍后再点一次"
                      preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }

    long req = [c[@"req"] longValue], err = [c[@"err"] longValue];
    long inT = [c[@"in"] longValue], outT = [c[@"out"] longValue];
    long cacheRead = [c[@"cache"] longValue];

    NSMutableArray *ov = [NSMutableArray array];
    [ov addObject:@{@"name": @"总请求", @"meta": @"全部历史记录",
                    @"value": [NSString stringWithFormat:@"%@ 次", MPFmtCount(req)]}];
    [ov addObject:@{@"name": @"成功 / 失败",
                    @"meta": err ? @"存在失败请求" : @"全部成功",
                    @"value": err ? [NSString stringWithFormat:@"%@ / %@ 次",
                                     MPFmtCount(req - err), MPFmtCount(err)]
                                  : [NSString stringWithFormat:@"%@ / 0 次", MPFmtCount(req)]}];
    [ov addObject:@{@"name": @"输入 token", @"meta": @"累计输入用量",
                    @"value": MPFmtTokens(inT)}];
    [ov addObject:@{@"name": @"输出 token", @"meta": @"累计输出用量",
                    @"value": MPFmtTokens(outT)}];
    [ov addObject:@{@"name": @"缓存命中", @"meta": @"cache_read 累计",
                    @"value": MPFmtTokens(cacheRead)}];

    NSDictionary *models = c[@"models"];
    NSArray *mk = [models.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [models[b][@"req"] compare:models[a][@"req"]];
    }];
    NSMutableArray *mrows = [NSMutableArray array];
    for (NSString *k in mk) {
        NSDictionary *m = models[k];
        long e = [m[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%@ 次%@", MPFmtCount([m[@"req"] longValue]),
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @""];
        [mrows addObject:@{@"name": k, @"meta": meta,
                           @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                      MPFmtTokens([m[@"in"] longValue]),
                                      MPFmtTokens([m[@"out"] longValue])]}];
    }
    if (mrows.count == 0) mrows = [@[@{@"name": @"暂无记录", @"meta": @"", @"value": @""}] mutableCopy];

    NSDictionary *prov = c[@"providers"];
    NSArray *pk = [prov.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [prov[b][@"req"] compare:prov[a][@"req"]];
    }];
    NSMutableArray *prows = [NSMutableArray array];
    for (NSString *k in pk) {
        NSDictionary *pv = prov[k];
        long e = [pv[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%@ 次%@", MPFmtCount([pv[@"req"] longValue]),
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @" · 全部成功"];
        [prows addObject:@{@"name": k, @"meta": meta,
                           @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                      MPFmtTokens([pv[@"in"] longValue]),
                                      MPFmtTokens([pv[@"out"] longValue])]}];
    }
    if (prows.count == 0) prows = [@[@{@"name": @"暂无记录", @"meta": @"", @"value": @""}] mutableCopy];

    MPStatsDetailViewController *vc = [[MPStatsDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    vc.modeTitle = @"累计统计";
    vc.sections = @[@{@"title": @"总览",   @"rows": ov},
                    @{@"title": [NSString stringWithFormat:@"按模型（%lu）", (unsigned long)mk.count],
                      @"rows": mrows},
                    @{@"title": [NSString stringWithFormat:@"按供应商（%lu）", (unsigned long)pk.count],
                      @"rows": prows}];
    [self presentSheet:vc rows:(NSInteger)(ov.count + mrows.count + prows.count + 3)];
}

- (void)statsHitTapped:(UIButton *)sender {
    NSString *ident = sender.accessibilityLabel;
    if ([ident isEqualToString:@"usageRow"] || [ident isEqualToString:@"reqRow"])
        [self showUsageDetail];
    else if ([ident isEqualToString:@"providerRow"]) [self showProviderDetail];
    else if ([ident isEqualToString:@"totalRow"]) [self showTotalDetail];
}



// header 即将上屏：这是唯一能保证「一出生就是正确文案」的时机
- (void)tableView:(UITableView *)__unused tv willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    if (section == [self serviceSectionIndex]) {
        [self clearStatsClockInView:view];
        UILabel *l = [self firstLabelIn:view];
        if (!l) return;
        [self applyServiceAttributed:l line:[self serviceLine]];
        l.numberOfLines = 1;
        l.lineBreakMode = NSLineBreakByClipping;
        CGFloat w = view.bounds.size.width - 32.0;
        if (w > 0) l.frame = CGRectMake(16.0, l.frame.origin.y, w, l.frame.size.height);
        return;
    }
    if (section == [self statsSectionIndex]) {
        [self applyStatsHeaderToView:view];
        return;
    }
    [self clearStatsClockInView:view];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.didInitialLoad) {
        self.didInitialLoad = YES;
        // 先用上次落盘的累计统计占位，避免首帧只显示「统计中···」导致宽度跳变
        if (!self.totalCache) {
            NSData *d = [NSData dataWithContentsOfFile:TOTAL_CACHE_FILE];
            if (d) {
                id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
                // 旧格式缓存没有 models/providers 分组字段，忽略它，触发一次重算
                if ([o isKindOfClass:[NSDictionary class]] && o[@"models"] && o[@"providers"]) {
                    self.totalCache = o;
                    self.totalAt = [[NSDate date] timeIntervalSince1970];
                }
            }
        }
        [self reloadSpecifiers];
    }
    self.lastServiceLine = nil;
    [self refreshServiceGroup];
    [self syncSwitchState];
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
    [[NSNotificationCenter defaultCenter] removeObserver:self];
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
    self.pendingRestart = NO;
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    self.lastServiceLine = nil;
    [self refreshServiceGroup];      // 只刷表头，避免整表重建导致开关闪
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
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    self.lastServiceLine = nil;
    [self refreshServiceGroup];
    [self startPolling];
}

#pragma mark 轮询

- (void)startPolling {
    [self.pollTimer invalidate];
    __weak typeof(self) wself = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        [wself pollTick:timer];
    }];
    self.pollTimer = t;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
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

    // 插件档恢复：等 running 判定成功，超时则回滚
    if (self.restoreRollbackPending) {
        if ([ph isEqualToString:@"running"]) {
            [self finishRestoreSuccess];
        } else if (now > self.restoreDeadline) {
            [self rollbackRestore];
            [timer invalidate];
            self.pollTimer = nil;
            self.pendingPhase = nil;
            return;
        }
    }

    if (settled || now - self.pendingSince > 30) {
        self.pendingPhase = nil;
        self.pendingRestart = NO;
        self.lastServiceLine = nil;
        [timer invalidate];
        self.pollTimer = nil;
    }
    [self refreshServiceGroup];      // 只刷表头，避免整表重建闪烁
    [self syncSwitchState];          // 开关状态跟随 enabled 真实值
    [self syncRestartButton];
}

- (void)syncSwitchState {
    BOOL want = [[self flagValue] isEqualToString:@"1"];
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    for (UITableViewCell *c in tv.visibleCells) {
        UISwitch *sw = [self findSwitch:c];
        if (!sw) continue;
        if (sw.on != want) [sw setOn:want animated:NO];
        break;
    }
}

- (UISwitch *)findSwitch:(UIView *)root {
    if ([root isKindOfClass:[UISwitch class]]) return (UISwitch *)root;
    for (UIView *v in root.subviews) {
        UISwitch *s = [self findSwitch:v];
        if (s) return s;
    }
    return nil;
}

#pragma mark 其它操作

- (void)openPanel:(PSSpecifier *)__unused spec {
    NSURL *u = [NSURL URLWithString:[self panelURLString]];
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
    // 从看门狗脚本读取真实值：export MAGPIE_WEB_KEY=xxx
    // 结果缓存到 ivar，避免每次点按钮都读一遍文件。
    if (self.cachedWebKey) return self.cachedWebKey;

    NSString *script = [NSString stringWithContentsOfFile:
                        [MP_ROOT stringByAppendingPathComponent:@"etc/magpie-start"]
                                                 encoding:NSUTF8StringEncoding error:NULL];
    NSString *key = nil;
    if (script.length) {
        for (NSString *line in [script componentsSeparatedByString:@"\n"]) {
            NSString *t = [line stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (![t hasPrefix:@"export MAGPIE_WEB_KEY="]) continue;
            NSString *v = [t substringFromIndex:@"export MAGPIE_WEB_KEY=".length];
            v = [v stringByTrimmingCharactersInSet:
                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            // 剥掉 shell 引号，兼容 export MAGPIE_WEB_KEY="abc" / 'abc'
            if (v.length >= 2) {
                unichar a = [v characterAtIndex:0];
                unichar b = [v characterAtIndex:v.length - 1];
                if ((a == '"' && b == '"') || (a == '\'' && b == '\'')) {
                    v = [v substringWithRange:NSMakeRange(1, v.length - 2)];
                }
            }
            // 去掉行内注释
            NSRange hash = [v rangeOfString:@" #"];
            if (hash.location != NSNotFound) {
                v = [[v substringToIndex:hash.location]
                     stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceCharacterSet]];
            }
            if (v.length) { key = v; break; }
        }
    }
    // 兜底：脚本缺失或格式变了也不至于拼出空 key
    if (key.length == 0) key = @"magpieios2026key";

    self.cachedWebKey = key;
    return key;
}

// 拼出带 key 的完整面板地址
- (NSString *)panelURLString {
    NSString *k = [self webKey];
    // key 允许含特殊字符，做一次 URL 编码
    NSString *esc = [k stringByAddingPercentEncodingWithAllowedCharacters:
                     [NSCharacterSet URLQueryAllowedCharacterSet]];
    return [NSString stringWithFormat:@"%@?k=%@", PANEL_BASE, esc ?: k];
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
