#import "NBRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

static NSString *const kDiagPath = @"/var/mobile/Library/Preferences/com.nowbarx.diag.txt";

static void NBPost(CFStringRef name) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, NULL, NULL, YES);
}

@implementation NBRootListController

// One controller class serves every page; the link cells pass the plist name in "plistName".
- (NSArray *)specifiers {
    if (!_specifiers) {
        NSString *name = [self.specifier propertyForKey:@"plistName"] ?: @"Root";
        _specifiers = [self loadSpecifiersFromPlistName:name target:self];
    }
    return _specifiers;
}

- (void)nb_alert:(NSString *)title message:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// Asks SpringBoard (where the tweak runs) to add a fresh snapshot, then opens the share sheet (AirDrop).
- (void)shareDiagnostics {
    NBPost(CFSTR("com.nowbarx.prefs/diag"));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:kDiagPath]) {
            [self nb_alert:@"Журнала нет" message:@"Включи «Вести журнал диагностики», сделай Respring и воспроизведи проблему на экране блокировки."];
            return;
        }
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"NowBarX-log.txt"];
        [fm removeItemAtPath:tmp error:nil];
        NSError *err = nil;
        [fm copyItemAtPath:kDiagPath toPath:tmp error:&err];
        NSURL *url = [NSURL fileURLWithPath:(err ? kDiagPath : tmp)];
        UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        avc.popoverPresentationController.sourceView = self.view;
        avc.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
        [self presentViewController:avc animated:YES completion:nil];
    });
}

- (void)clearDiagnostics {
    NBPost(CFSTR("com.nowbarx.prefs/diagclear"));
    [self nb_alert:@"Готово" message:@"Журнал очищен."];
}

@end
