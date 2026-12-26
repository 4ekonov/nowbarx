#import "NBDiag.h"
#import "NBSettings.h"
#import <UIKit/UIKit.h>
#import <sys/utsname.h>

#define NB_VERSION @"0.11.2"

NSString *const NBDiagPath = @"/var/mobile/Library/Preferences/com.nowbarx.diag.txt";

static dispatch_queue_t gQ;
static NSMutableString *gBuf;
static BOOL gFlushScheduled;
static void (^gManual)(void);
static BOOL gDisabledByCrash;
static NSString *const kRiskyPath = @"/var/mobile/Library/Preferences/com.nowbarx.diag.risky";

static void NBDiagFlushLocked(void) {   // on gQ
    NSString *chunk;
    @synchronized (gBuf) {
        chunk = [gBuf copy];
        [gBuf setString:@""];
        gFlushScheduled = NO;
    }
    if (!chunk.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:NBDiagPath]) [fm createFileAtPath:NBDiagPath contents:nil attributes:nil];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:NBDiagPath];
    if (!h) return;
    [h seekToEndOfFile];
    [h writeData:[chunk dataUsingEncoding:NSUTF8StringEncoding]];
    unsigned long long size = h.offsetInFile;
    [h closeFile];
    if (size > 900 * 1024) {   // keep the newest part
        NSData *all = [NSData dataWithContentsOfFile:NBDiagPath];
        if (all.length > 450 * 1024) {
            NSData *tail = [all subdataWithRange:NSMakeRange(all.length - 450 * 1024, 450 * 1024)];
            [tail writeToFile:NBDiagPath atomically:YES];
        }
    }
}

static void NBDiagDarwin(CFNotificationCenterRef c, void *o, CFStringRef name, const void *obj, CFDictionaryRef ui) {
    NSString *n = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([n hasSuffix:@"/diagclear"]) {
            dispatch_async(gQ, ^{
                @synchronized (gBuf) { [gBuf setString:@""]; }
                [[NSFileManager defaultManager] removeItemAtPath:NBDiagPath error:nil];
                [[NSFileManager defaultManager] removeItemAtPath:kRiskyPath error:nil];
                gDisabledByCrash = NO;
            });
        } else {
            if (gManual) gManual();
            [NBDiag flush];
        }
    });
}

@implementation NBDiag

+ (BOOL)enabled { return !gDisabledByCrash && [NBSettings shared].diagEnabled; }

+ (void)beginRisky { [@"1" writeToFile:kRiskyPath atomically:NO encoding:NSUTF8StringEncoding error:nil]; }
+ (void)endRisky { [[NSFileManager defaultManager] removeItemAtPath:kRiskyPath error:nil]; }

+ (void)setManualHandler:(void (^)(void))handler { gManual = [handler copy]; }

+ (void)start {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:kRiskyPath]) gDisabledByCrash = YES;   // the last snapshot crashed
        gQ = dispatch_queue_create("nowbarx.diag", DISPATCH_QUEUE_SERIAL);
        gBuf = [NSMutableString string];
        CFNotificationCenterRef dc = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(dc, NULL, NBDiagDarwin, CFSTR("com.nowbarx.prefs/diag"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(dc, NULL, NBDiagDarwin, CFSTR("com.nowbarx.prefs/diagclear"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        [self writeHeader];
    });
}

+ (void)writeHeader {
    struct utsname u;
    uname(&u);
    NSMutableString *h = [NSMutableString string];
    [h appendFormat:@"\n######## NowBarX %@ started %@%@\n", NB_VERSION, [NSDate date], gDisabledByCrash ? @"  (snapshots OFF: the previous one crashed)" : @""];
    [h appendFormat:@"device=%s ios=%@ screen=%@ scale=%.0f\n", u.machine, [UIDevice currentDevice].systemVersion,
        NSStringFromCGSize([UIScreen mainScreen].bounds.size), [UIScreen mainScreen].scale];
    NSMutableArray *have = [NSMutableArray array], *missing = [NSMutableArray array];
    for (NSString *c in @[@"CSCoverSheetViewController", @"CSQuickActionsView", @"CSQuickActionsViewController", @"CSMediaControlsViewController",
                          @"MRUCoverSheetViewController", @"MRUNowPlayingView", @"CSAdjunctListView", @"CSAdjunctItemView",
                          @"CSMainPageContentViewController", @"CSPosterSwitcher", @"SBLockScreenManager", @"SBCoverSheetPresentationManager",
                          @"SBDashBoardViewController", @"PRSwitcherViewController", @"PREditingViewController", @"MTMaterialView"]) {
        [(NSClassFromString(c) ? have : missing) addObject:c];
    }
    [h appendFormat:@"classes present: %@\nclasses missing: %@\n", [have componentsJoinedByString:@", "], [missing componentsJoinedByString:@", "]];
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] persistentDomainForName:@"com.nowbarx.prefs"];
    [h appendFormat:@"settings: %@\n", d ?: @{}];
    @synchronized (gBuf) { [gBuf appendString:h]; }
    [self scheduleFlush];
}

+ (void)scheduleFlush {
    @synchronized (gBuf) {
        if (gFlushScheduled) return;
        gFlushScheduled = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), gQ, ^{ NBDiagFlushLocked(); });
}

+ (void)log:(NSString *)line {
    if (!gQ || ![self enabled] || !line.length) return;
    static NSDateFormatter *df;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; });
    NSString *stamp = [df stringFromDate:[NSDate date]];
    @synchronized (gBuf) { [gBuf appendFormat:@"%@ %@\n", stamp, line]; }
    [self scheduleFlush];
}

+ (void)flush {
    if (!gQ) return;
    dispatch_sync(gQ, ^{ NBDiagFlushLocked(); });
}

@end
