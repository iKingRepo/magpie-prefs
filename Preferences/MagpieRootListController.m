#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <unistd.h>

#define MAGPIE_ROOT   @"/var/mobile/Library/Magpie"
#define FLAG_FILE     @"/var/mobile/Library/Magpie/enabled"
#define RESTART_FILE  @"/var/mobile/Library/Magpie/restart"
#define STATUS_FILE   @"/var/mobile/Library/Magpie/status.json"
#define DAEMON_LOG    @"/var/mobile/Library/Magpie/logs/daemon.log"
#define PROXY_LOG     @"/var/mobile/Library/Magpie/logs/proxy.log"
#define PANEL_URL     @"http://127.0.0.1:3430/?k=magpieios2026key"

@interface MPLogViewController : UIViewController
@property (nonatomic, copy) NSString *logText;
@end

@implementation MPLogViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"运行日志";

    UITextView *tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO;
    tv.alwaysBounceVertical = YES;
    tv.font = [UIFont fontWithName:@"Menlo" size:10] ?: [UIFont systemFontOfSize:10];
    tv.text = self.logText.length ? self.logText : @"（日志为空）";
    [self.view addSubview:tv];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(close)];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface MagpieRootListController : PSListController
@end

@implementation MagpieRootListController

#pragma mark - 数据读取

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

- (long)heartbeatAge:(NSDictionary *)st {
    long ts = [st[@"ts"] longValue];
    if (ts <= 0) return -1;
    return (long)([[NSDate date] timeIntervalSince1970] - ts);
}

#pragma mark - specifiers

- (NSArray *)specifiers {
    NSArray *cached = nil;
    @try { cached = [self valueForKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    if (cached.count == 0) {
        cached = [self loadSpecifiersFromPlistName:@"Root" target:self];
        if (cached.count == 0) {
            cached = [self fallbackSpecifiers];
        }
        @try { [self setValue:cached forKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    }
    return cached;
}

- (NSArray *)fallbackSpecifiers {
    NSMutableArray *arr = [NSMutableArray array];
    PSSpecifier *g = [PSSpecifier preferenceSpecifierNamed:@"服务" target:self set:NULL get:NULL detail:Nil cell:0 edit:Nil];
    [arr addObject:g];
    PSSpecifier *sw = [PSSpecifier preferenceSpecifierNamed:@"启用 Magpie 网关" target:self set:@selector(setMagpieEnabled:specifier:) get:@selector(magpieEnabled:) detail:Nil cell:6 edit:Nil];
    [arr addObject:sw];
    return arr;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

#pragma mark - 开关

- (id)magpieEnabled:(PSSpecifier *)__unused spec {
    return @([[self flagValue] isEqualToString:@"1"]);
}

- (void)setMagpieEnabled:(id)value specifier:(PSSpecifier *)specifier {
    BOOL on = [value boolValue];
    NSString *s = on ? @"1" : @"0";
    NSError *err = nil;
    [s writeToFile:FLAG_FILE atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (err) {
        [[NSFileManager defaultManager] createFileAtPath:FLAG_FILE
                                                contents:[s dataUsingEncoding:NSUTF8StringEncoding]
                                              attributes:@{NSFilePosixPermissions: @0666}];
    }
    [super setPreferenceValue:value specifier:specifier];

    [self alertTitle:(on ? @"已开启" : @"已关闭")
             message:(on ? @"网关将在 3 秒内启动，状态行会自动刷新。"
                        : @"网关将在 3 秒内停止，状态行会自动刷新。")];
    [self refreshAfter:4.0];
}

#pragma mark - 状态行

- (id)statusText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self statusDict];
    if (!st) return @"未知（看门狗尚未上报）";
    BOOL enabled = [st[@"enabled"] isEqualToString:@"1"];
    long pid = [st[@"pid"] longValue];
    long age = [self heartbeatAge:st];
    NSString *hb = age < 0 ? @"心跳未知" : [NSString stringWithFormat:@"%ld 秒前心跳", age];

    if (!enabled) return [NSString stringWithFormat:@"已停止 · %@", hb];
    if (pid > 0)  return [NSString stringWithFormat:@"运行中 PID %ld · %@", pid, hb];
    return [NSString stringWithFormat:@"启动中… · %@", hb];
}

- (id)versionText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self statusDict];
    NSString *v = st[@"version"];
    return v.length ? v : @"未知";
}

- (id)gatewayText:(PSSpecifier *)__unused spec {
    return @"127.0.0.1:3425";
}

- (id)panelText:(PSSpecifier *)__unused spec {
    return @"127.0.0.1:3430";
}

#pragma mark - 操作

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

- (void)restartService:(PSSpecifier *)__unused spec {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createFileAtPath:RESTART_FILE contents:[NSData data] attributes:nil];
    BOOL ok = [fm fileExistsAtPath:RESTART_FILE];
    [self alertTitle:(ok ? @"已发送重启信号" : @"重启失败")
             message:(ok ? @"看门狗会在 3 秒内重启网关，状态行随后自动刷新。"
                        : @"无法写入 restart 文件，请检查目录权限。")];
    [self refreshAfter:5.0];
}

- (void)showLogs:(PSSpecifier *)__unused spec {
    NSMutableString *all = [NSMutableString string];
    for (NSString *p in @[DAEMON_LOG, PROXY_LOG]) {
        NSString *t = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        if (t.length == 0) continue;
        NSArray *lines = [t componentsSeparatedByString:@"\n"];
        NSUInteger n = lines.count;
        NSUInteger from = n > 200 ? n - 200 : 0;
        [all appendFormat:@"===== %@ =====\n", p.lastPathComponent];
        for (NSUInteger i = from; i < n; i++) {
            [all appendFormat:@"%@\n", lines[i]];
        }
    }
    MPLogViewController *vc = [[MPLogViewController alloc] init];
    vc.logText = all;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)clearLogs:(PSSpecifier *)__unused spec {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"清空日志"
                                                              message:@"将删除 daemon.log 与 proxy.log，不可恢复。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive
                                          handler:^(__unused UIAlertAction *a) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:DAEMON_LOG error:NULL];
        [fm removeItemAtPath:PROXY_LOG error:NULL];
        [weakSelf alertTitle:@"已清空" message:@"日志文件已删除，新日志会重新生成。"];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 工具

- (void)alertTitle:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)refreshAfter:(NSTimeInterval)sec {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf reloadSpecifiers];
    });
}

@end
