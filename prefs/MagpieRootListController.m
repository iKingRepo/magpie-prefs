#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <signal.h>
#import <unistd.h>

// 探针：bundle 被 dlopen 时写标记，便于自动验证是否加载成功
__attribute__((constructor)) static void magpie_prefs_ctor(void) {
    CFPreferencesSetAppValue(CFSTR("prefsLoaded"), (__bridge CFPropertyListRef)@([[NSDate date] timeIntervalSince1970]), CFSTR("com.yetone.magpie.prefs"));
    CFPreferencesAppSynchronize(CFSTR("com.yetone.magpie.prefs"));
    NSString *p = @"/var/mobile/Library/Preferences/magpie_prefs_loaded.txt";
    NSString *s = [NSString stringWithFormat:@"loaded %.0f\n", [[NSDate date] timeIntervalSince1970]];
    [s writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

#define CELL_GROUP  0
#define CELL_BUTTON 2
#define CELL_SWITCH 7
#define CELL_STATIC 8

#define FLAG_FILE    @"/var/mobile/Library/Magpie/enabled"
#define RESTART_FILE @"/var/mobile/Library/Magpie/restart"
#define GW_JSON      @"/var/mobile/Library/Magpie/.config/magpie/gateway.json"
#define VERSION_FILE @"/var/mobile/Library/Magpie/VERSION"
#define PANEL_URL    @"http://127.0.0.1:3430/"

@interface MagpieRootListController : PSListController
@property (nonatomic, strong) NSArray *cachedSpecs;
@end

@implementation MagpieRootListController

- (id)init {
    self = [super init];
    if (self) {
        self.title = @"Magpie";
    }
    return self;
}

#pragma mark - 数据读取

- (BOOL)isEnabled {
    NSString *s = [NSString stringWithContentsOfFile:FLAG_FILE encoding:NSUTF8StringEncoding error:nil];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].intValue != 0;
}

- (NSString *)statusText {
    NSData *d = [NSData dataWithContentsOfFile:GW_JSON];
    if (!d) return @"状态：未运行";
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![j isKindOfClass:[NSDictionary class]]) return @"状态：未运行";
    NSNumber *pid = j[@"pid"];
    if (pid && kill(pid.intValue, 0) == 0) {
        return [NSString stringWithFormat:@"状态：运行中 (pid %@)", pid];
    }
    return @"状态：未运行";
}

- (NSString *)versionText {
    NSString *v = [NSString stringWithContentsOfFile:VERSION_FILE encoding:NSUTF8StringEncoding error:nil];
    v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return v.length ? [NSString stringWithFormat:@"版本：%@", v] : @"版本：未知";
}

- (NSString *)addrText {
    NSData *d = [NSData dataWithContentsOfFile:GW_JSON];
    if (d) {
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([j isKindOfClass:[NSDictionary class]] && j[@"addr"]) {
            return [NSString stringWithFormat:@"网关：%@", j[@"addr"]];
        }
    }
    return @"网关：127.0.0.1:3425";
}

#pragma mark - Specifiers

- (PSSpecifier *)group:(NSString *)name {
    return [PSSpecifier preferenceSpecifierNamed:name target:self set:NULL get:NULL detail:Nil cell:CELL_GROUP edit:Nil];
}

- (PSSpecifier *)row:(NSString *)text {
    return [PSSpecifier preferenceSpecifierNamed:text target:self set:NULL get:NULL detail:Nil cell:CELL_STATIC edit:Nil];
}

- (PSSpecifier *)button:(NSString *)text action:(SEL)sel {
    return [PSSpecifier preferenceSpecifierNamed:text target:self set:sel get:NULL detail:Nil cell:CELL_BUTTON edit:Nil];
}

- (NSArray *)specifiers {
    if (self.cachedSpecs) return self.cachedSpecs;

    NSMutableArray *a = [NSMutableArray array];

    [a addObject:[self group:@"服务"]];
    [a addObject:[PSSpecifier preferenceSpecifierNamed:@"启用 Magpie 网关"
                                               target:self
                                                  set:@selector(setEnabledValue:specifier:)
                                                  get:@selector(enabledValue:)
                                               detail:Nil
                                                 cell:CELL_SWITCH
                                                 edit:Nil]];
    [a addObject:[self row:[self statusText]]];
    [a addObject:[self row:[self versionText]]];
    [a addObject:[self row:[self addrText]]];
    [a addObject:[self row:@"面板：127.0.0.1:3430"]];

    [a addObject:[self group:@"操作"]];
    [a addObject:[self button:@"打开网页面板" action:@selector(openPanel)]];
    [a addObject:[self button:@"重启网关服务" action:@selector(restartService)]];

    [a addObject:[self group:@"说明"]];
    [a addObject:[self row:@"OpenAI 兼容接口：/v1/chat/completions"]];
    [a addObject:[self row:@"Anthropic 兼容接口：/v1/messages"]];
    [a addObject:[self row:@"供应商与账号在网页面板里配置"]];

    self.cachedSpecs = a;
    return a;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.cachedSpecs = nil;
    [self reloadSpecifiers];
}

#pragma mark - 开关

- (id)enabledValue:(PSSpecifier *)spec {
    return @([self isEnabled]);
}

- (void)setEnabledValue:(id)value specifier:(PSSpecifier *)spec {
    BOOL on = [value boolValue];
    NSString *s = on ? @"1" : @"0";
    NSError *err = nil;
    [s writeToFile:FLAG_FILE atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (err) {
        // 权限问题兜底：用 NSFileManager 属性写
        [[NSFileManager defaultManager] createFileAtPath:FLAG_FILE contents:[s dataUsingEncoding:NSUTF8StringEncoding] attributes:@{NSFilePosixPermissions: @0666}];
    }
    self.cachedSpecs = nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self reloadSpecifiers];
    });
}

#pragma mark - 按钮

- (void)openPanel {
    NSURL *u = [NSURL URLWithString:PANEL_URL];
    UIApplication *app = [UIApplication sharedApplication];
    if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:u options:@{} completionHandler:nil];
    } else {
        [app openURL:u];
    }
}

- (void)restartService {
    [@"1" writeToFile:RESTART_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.cachedSpecs = nil;
        [self reloadSpecifiers];
    });
}

@end
