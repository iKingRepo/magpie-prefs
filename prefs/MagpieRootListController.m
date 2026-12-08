#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// 探针：bundle 被 dlopen 时写 CFPreferences，便于确认加载
__attribute__((constructor)) static void magpie_prefs_ctor(void) {
    CFPreferencesSetAppValue(CFSTR("prefsLoaded"),
                             (__bridge CFPropertyListRef)@([[NSDate date] timeIntervalSince1970]),
                             CFSTR("com.yetone.magpie.prefs"));
    CFPreferencesAppSynchronize(CFSTR("com.yetone.magpie.prefs"));
}

#define FLAG_FILE    @"/var/mobile/Library/Magpie/enabled"
#define RESTART_FILE @"/var/mobile/Library/Magpie/restart"
#define PANEL_URL    @"http://127.0.0.1:3430/"

@interface MagpieRootListController : PSListController
@end

@implementation MagpieRootListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Magpie";
    self.view.backgroundColor = [UIColor redColor];
    CFPreferencesSetAppValue(CFSTR("didLoad"),
                             (__bridge CFPropertyListRef)@(YES),
                             CFSTR("com.yetone.magpie.prefs"));
    CFPreferencesSetAppValue(CFSTR("specClass"),
                             (__bridge CFPropertyListRef)NSStringFromClass([self class]),
                             CFSTR("com.yetone.magpie.prefs"));
    CFPreferencesAppSynchronize(CFSTR("com.yetone.magpie.prefs"));
}

- (NSArray *)specifiers {
    NSArray *s = [super specifiers];
    if (s.count == 0) {
        s = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    CFPreferencesSetAppValue(CFSTR("specCount"),
                             (__bridge CFPropertyListRef)@(s.count),
                             CFSTR("com.yetone.magpie.prefs"));
    CFPreferencesAppSynchronize(CFSTR("com.yetone.magpie.prefs"));
    return s;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];

    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"enabled"]) {
        NSString *s = [value boolValue] ? @"1" : @"0";
        NSError *err = nil;
        [s writeToFile:FLAG_FILE atomically:YES encoding:NSUTF8StringEncoding error:&err];
        if (err) {
            [[NSFileManager defaultManager] createFileAtPath:FLAG_FILE
                                                    contents:[s dataUsingEncoding:NSUTF8StringEncoding]
                                                  attributes:@{NSFilePosixPermissions: @0666}];
        }
    }
}

- (void)openPanel:(PSSpecifier *)specifier {
    NSURL *u = [NSURL URLWithString:PANEL_URL];
    UIApplication *app = [UIApplication sharedApplication];
    if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:u options:@{} completionHandler:nil];
    } else {
        [app openURL:u];
    }
}

- (void)restartService:(PSSpecifier *)specifier {
    [@"1" writeToFile:RESTART_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

@end
