#import "NBRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

static NSString *const kLogPath = @"/var/mobile/Library/Preferences/com.nowbarx.diag.txt";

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

- (void)shareDiagnostics {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kLogPath]) {
        [self nb_alert:@"Журнала нет" message:@"Воспроизведи проблему на экране блокировки и открой эту страницу снова."];
        return;
    }
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"NowBarX-log.txt"];
    [fm removeItemAtPath:tmp error:nil];
    NSError *err = nil;
    [fm copyItemAtPath:kLogPath toPath:tmp error:&err];
    NSURL *url = [NSURL fileURLWithPath:(err ? kLogPath : tmp)];
    UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    avc.popoverPresentationController.sourceView = self.view;
    avc.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:avc animated:YES completion:nil];
}

- (void)clearDiagnostics {
    [[NSFileManager defaultManager] removeItemAtPath:kLogPath error:nil];
    [self nb_alert:@"Готово" message:@"Журнал очищен."];
}

@end
