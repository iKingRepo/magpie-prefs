#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <unistd.h>

#define MAGPIE_ROOT   @"/var/mobile/Library/Magpie"
#define FLAG_FILE     @"/var/mobile/Library/Magpie/enabled"
#define RESTART_FILE  @"/var/mobile/Library/Magpie/restart"
#define PANEL_URL     @"http://127.0.0.1:3430/?k=magpieios2026key"
#define DEBUG_LOG     @"/var/mobile/Library/Magpie/logs/prefs-debug.log"

static void MPNote(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                      [NSDate date], s];
    [[NSFileManager defaultManager] createDirectoryAtPath:DEBUG_LOG.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:DEBUG_LOG];
    if (!fh) {
        [line writeToFile:DEBUG_LOG atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } else {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

@interface MagpieRootListController : PSListController
@end

@implementation MagpieRootListController

// iOS 15+ 的 PSListController 用 _specifiers ivar 作为表格数据源。
// 这里用 KVC 存取，避免在编译期伪造真实类的 ivar 布局。
- (NSArray *)specifiers {
    NSArray *cached = nil;
    @try { cached = [self valueForKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    if (cached.count == 0) {
        cached = [self loadSpecifiersFromPlistName:@"Root" target:self];
        @try { [self setValue:cached forKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    }
    MPNote(@"specifiers count=%lu", (unsigned long)cached.count);
    return cached;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    MPNote(@"viewDidLoad ok bundle=%@", [[NSBundle bundleForClass:[self class]] bundlePath]);
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"enabled"]) {
        BOOL on = [value boolValue];
        NSString *s = on ? @"1" : @"0";
        NSError *err = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:MAGPIE_ROOT
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        [s writeToFile:FLAG_FILE atomically:YES encoding:NSUTF8StringEncoding error:&err];
        if (err) {
            [[NSFileManager defaultManager] createFileAtPath:FLAG_FILE
                                                    contents:[s dataUsingEncoding:NSUTF8StringEncoding]
                                                  attributes:@{NSFilePosixPermissions: @0666}];
        }
        MPNote(@"toggle enabled=%@ err=%@", s, err);
    }
}

- (void)touchRestart {
    [[NSFileManager defaultManager] createFileAtPath:RESTART_FILE
                                            contents:[NSData data]
                                          attributes:nil];
}

- (void)openPanel:(PSSpecifier *)specifier {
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

- (void)restartService:(PSSpecifier *)specifier {
    [self touchRestart];
    MPNote(@"restart requested");
}

@end

// 兜底：确认 bundle 被 Preferences 进程真正载入过
__attribute__((constructor)) static void MagpiePrefsCtor(void) {
    MPNote(@"ctor loaded pid=%d", (int)getpid());
}
