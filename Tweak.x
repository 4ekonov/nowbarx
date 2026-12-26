#import <notify.h>
#import <UIKit/UIKit.h>
#import "NBBarView.h"
#import "NBDataSource.h"
#import "NBSettings.h"
#import <objc/message.h>

@interface CSCoverSheetViewController : UIViewController
@end

@interface CSQuickActionsView : UIView
@end

@interface CSMediaControlsViewController : UIViewController
@end

@interface MRUCoverSheetViewController : UIViewController
@end

static NBBarView *gBar;
static __weak UIView *gHost;
static __weak UIView *gQuick;   // the stock flashlight / camera buttons container
static NSHashTable<UIView *> *gHiddenMedia;
static NSHashTable<UIView *> *gHiddenHint;

static BOOL NBShouldHideBar(void);

static void NBLogLine(NSString *line);

static BOOL gParked;           // the phone was unlocked and the lock screen is gone: the bar stays away until the next lock
static BOOL gCoverVisible;     // the cover sheet is on screen
static BOOL gSessionLocked;    // it appeared while the phone was locked (= the real lock screen, not a curtain)

static BOOL NBRawLocked(void) {
    Class c = NSClassFromString(@"SBLockScreenManager");
    SEL sh = NSSelectorFromString(@"sharedInstance"), s = NSSelectorFromString(@"isUILocked");
    if (!c || ![(id)c respondsToSelector:sh]) return YES;
    id m = ((id (*)(id, SEL))objc_msgSend)((id)c, sh);
    if (!m || ![m respondsToSelector:s]) return YES;
    return ((BOOL (*)(id, SEL))objc_msgSend)(m, s);
}

// With Face ID the phone counts as unlocked while the lock screen is still shown, so "locked" is decided once,
// when the cover sheet appears, and kept until it goes away. A curtain pulled over the home screen or an app
// appears while the phone is already unlocked, so the bar stays away for that whole session.
static CGFloat NBEffectiveAlpha(UIView *v);
static BOOL gRealLock;
static BOOL gLeaving;    // willDisappear seen, didDisappear not yet (the unlock animation is still running)   // this cover-sheet session is a genuine lock screen (stock flashlight/camera buttons were shown)

// The notification curtain pulled over the home screen has no flashlight / camera buttons, the real lock screen has:
// that is what tells them apart (events and isUILocked fire in both). Once the cover sheet is gone, nothing
// brings the bar back until the next session shows the stock buttons again.
static BOOL NBIsLocked(void) {
    if (!gCoverVisible || gParked) return NO;   // after an unlock only a screen-off (screen off) brings the bar back
    UIView *q = gQuick;
    if (!gRealLock && q && q.window && NBEffectiveAlpha(q) >= 0.95) {
        gRealLock = YES;
        gParked = NO;
        gSessionLocked = YES;
        NBLogLine(@"EVENT real lock screen confirmed");
    }
    if (!gRealLock) return NO;
    UIView *h = gHost;
    if (!h || !h.window || h.window.hidden) return NO;
    for (UIView *x = h; x; x = x.superview) {
        if (x.hidden || x.alpha < 0.01) return NO;
    }
    return YES;
}
static void NBUpdateStock(void);
static void NBLogState(CGFloat p);
static void NBLogLine(NSString *line);

static __weak UIViewController *gCover;

static void NBEnsureBar(UIViewController *vc) {
    UIView *host = vc.view;
    if (!host) return;
    gHost = host;
    gCover = vc;
    if (!gBar) {
        gBar = [[NBBarView alloc] initWithFrame:host.bounds];
        gBar.suppressProbe = ^BOOL{ return NBShouldHideBar(); };
        gBar.lockedProbe = ^BOOL{ return NBIsLocked(); };
        gBar.progressProbe = ^CGFloat{ NBLogState(0); return 0; };   // only logs; the bar rides with the lock screen
        gBar.tickHook = ^{ NBUpdateStock(); };   // the system brings hidden views back from time to time
    }
    if (gBar.superview != host) {
        gBar.frame = host.bounds;
        [host addSubview:gBar];
    } else {
        [host bringSubviewToFront:gBar];
    }
}

#pragma mark - Hiding stock lock screen elements

// The classes differ between iOS 15, 16 and 17, so they are found by name.
static BOOL NBIsStockMedia(UIView *v) {
    NSString *n = NSStringFromClass([v class]);
    return [n containsString:@"MediaControl"] || [n containsString:@"NowPlaying"] || [n hasPrefix:@"MRU"];
}

static BOOL NBIsUnlockHint(UIView *v) {
    NSString *n = NSStringFromClass([v class]);
    return [n containsString:@"TeachableMoments"] || [n containsString:@"CallToAction"];
}

static void NBHideView(UIView *v, NSHashTable<UIView *> *set) {
    if (v.alpha != 0) v.alpha = 0;
    v.hidden = YES;
    v.userInteractionEnabled = NO;
    [set addObject:v];
}

// Hides the player and the container chain around it (its background panel lives in a parent view),
// but stops before anything that spans most of the screen or holds notifications.
static void NBHideMediaWithBackground(UIView *media, UIView *host) {
    NBHideView(media, gHiddenMedia);
    CGFloat hostArea = host.bounds.size.width * host.bounds.size.height;
    UIView *a = media.superview;
    int guard = 0;
    while (a && a != host && guard++ < 8) {
        NSString *n = NSStringFromClass([a class]);
        CGFloat area = a.bounds.size.width * a.bounds.size.height;
        if (area > hostArea * 0.55 || [n containsString:@"Notification"] || [n containsString:@"CoverSheet"] || [n containsString:@"ScrollView"]) break;
        NBHideView(a, gHiddenMedia);
        a = a.superview;
    }
}

// The class names of the "Press Home to unlock" hint differ between iOS versions, so it is also found by its text.
static NSString *NBViewText(UIView *v) {
    if ([v isKindOfClass:[UILabel class]]) return ((UILabel *)v).text;
    if ([v respondsToSelector:NSSelectorFromString(@"string")]) {
        id s = ((id (*)(id, SEL))objc_msgSend)(v, NSSelectorFromString(@"string"));
        if ([s isKindOfClass:[NSString class]]) return s;
    }
    return nil;
}

static BOOL NBIsHintText(NSString *t) {
    if (!t.length || t.length > 90) return NO;
    NSString *l = t.lowercaseString;
    NSArray *needles = @[@"разблокир", @"«домой»", @"кнопку домой", @"чтобы открыть", @"press home", @"to unlock", @"to open", @"touch id", @"face id"];
    for (NSString *n in needles) if ([l containsString:n]) return YES;
    return NO;
}

// The player is also found by what it shows: a label with the current track's title or artist. Then the whole
// panel around it (the highest ancestor that is still smaller than ~a third of the screen) is hidden.
static BOOL NBMatchesTrack(UIView *v) {
    NBItem *it = [[NBDataSource shared] mediaItem];
    if (!it.title.length) return NO;
    if (![v isKindOfClass:[UILabel class]]) return NO;
    NSString *t = ((UILabel *)v).text;
    if (!t.length || t.length > 160) return NO;
    if ([t isEqualToString:it.title]) return YES;
    if (it.subtitle.length > 2 && [t isEqualToString:it.subtitle]) return YES;
    return it.title.length > 4 && t.length <= it.title.length + 12 && [t containsString:it.title];
}

static void NBHidePlayerAround(UIView *label, UIView *host) {
    UIView *best = label;
    int guard = 0;
    for (UIView *a = label.superview; a && a != host && guard++ < 14; a = a.superview) {
        NSString *n = NSStringFromClass([a class]);
        if ([n containsString:@"Notification"] || [n containsString:@"CoverSheet"] || [n containsString:@"ScrollView"] || [n containsString:@"MainPage"]) break;
        if (a.bounds.size.height > host.bounds.size.height * 0.35 || a.bounds.size.width > host.bounds.size.width * 1.02) break;
        best = a;
    }
    NBHideView(best, gHiddenMedia);
}

// iOS 16: the player is a platter with custom content inside the notification list (no MRU / MediaControls views).
static void NBHidePlatterAround(UIView *custom, UIView *host) {
    UIView *target = nil;
    for (UIView *a = custom.superview; a && a != host; a = a.superview) {
        NSString *n = NSStringFromClass([a class]);
        if ([n containsString:@"NotificationListView"] || [n containsString:@"CoverSheet"]) break;
        if ([n containsString:@"PLPlatterView"] || [n containsString:@"NotificationListCell"]) target = a;
    }
    if (!target) target = custom;
    if (!target.hidden) NBLogLine([NSString stringWithFormat:@"PLAYER hidden: %@ (custom content %@)", NSStringFromClass([target class]), NSStringFromClass([custom class])]);
    NBHideView(target, gHiddenMedia);
}

static void NBScan(UIView *root, UIView *host, BOOL media, BOOL hint, int depth) {
    if (depth > 14) return;
    for (UIView *v in [root.subviews copy]) {
        if (v == gBar) continue;
        NSString *cn = NSStringFromClass([v class]);
        if (media && [cn isEqualToString:@"PLPlatterCustomContentView"]) {
            NBHidePlatterAround(v, host);
            continue;
        }
        if (media && NBIsStockMedia(v)) {
            NBHideMediaWithBackground(v, host);
            continue;
        }
        if (media && NBMatchesTrack(v)) {
            NBHidePlayerAround(v, host);
            continue;
        }
        if (hint && NBIsUnlockHint(v)) {
            NBHideView(v, gHiddenHint);
            continue;
        }
        BOOL hintHere = hint && ![cn containsString:@"Notification"];   // never touch notification text
        if (hintHere && ([cn containsString:@"Label"] || [cn containsString:@"Legibility"]) && NBIsHintText(NBViewText(v))) {
            NBHideView(v, gHiddenHint);
            continue;
        }
        NBScan(v, host, media, hintHere, depth + 1);
    }
}

static void NBRestore(NSHashTable<UIView *> *set) {
    for (UIView *v in set.allObjects) {
        v.alpha = 1;
        v.hidden = NO;
        v.userInteractionEnabled = YES;
    }
    [set removeAllObjects];
}

static void NBUpdateStock(void) {
    UIView *host = gHost;
    if (!host) return;
    NBSettings *st = [NBSettings shared];
    BOOL hideMedia = st.enabled && st.hideStockPlayer && [[NBDataSource shared] hasMedia];
    BOOL hideHint = st.enabled && st.hideUnlockHint;
    if (!hideMedia && gHiddenMedia.count) NBRestore(gHiddenMedia);
    if (!hideHint && gHiddenHint.count) NBRestore(gHiddenHint);
    if (hideMedia || hideHint) {
        NBScan(host, host, hideMedia, hideHint, 0);
        UIWindow *w = host.window;
        if (w && hideMedia && !gHiddenMedia.count) NBScan(w, host, YES, NO, 0);   // the player may sit beside the host view
        if (hideMedia && !gHiddenMedia.count) {   // ... or in a window of its own next to the cover sheet
            for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                if (![sc isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *ow in ((UIWindowScene *)sc).windows) {
                    if (ow == w || ow.hidden) continue;
                    NSString *wn = NSStringFromClass([ow class]);
                    if ([wn containsString:@"CoverSheet"] || [wn containsString:@"Dashboard"] || [wn containsString:@"LockScreen"] || [wn containsString:@"Poster"] || ow.windowLevel == w.windowLevel) {
                        NBScan(ow, host, YES, NO, 0);
                    }
                }
            }
        }
    }
}

#pragma mark - Debug: dump view tree

static void NBMaybeDump(void) {}


#pragma mark - Menus, search, notification history, passcode, keyboard

// Idea: the lock screen has a main page. Whatever pulls the screen away from it (search / "Today" page,
// camera page, notification history, keyboard, passcode) means the capsule must get out of the way.
// So instead of guessing class names, the scroll positions are compared with where they were at rest.

static BOOL gKeyboardUp;
static BOOL gPasscodeCached;
static NSHashTable<UIScrollView *> *gPageScrolls;    // horizontally paged scroll views (lock screen pages)
static NSHashTable<UIScrollView *> *gNotifScrolls;   // notification lists
static NSHashTable<UIView *> *gNotifCells;           // notification cards (anything that can cover the capsule)
static NSMapTable<UIScrollView *, NSValue *> *gBase; // resting content offset
static CFAbsoluteTime gLastScan;
static CFAbsoluteTime gBaselineUntil;                // right after the lock screen appears: learn the resting offsets
static NSString *gReason;

static CGFloat NBEffectiveAlpha(UIView *v) {
    CGFloat a = 1;
    for (UIView *x = v; x; x = x.superview) {
        if (x.hidden) return 0;
        a *= x.alpha;
    }
    return a;
}

static CGFloat NBCoverage(UIView *v, UIView *host) {
    if (v.hidden || !v.window || NBEffectiveAlpha(v) < 0.3) return 0;
    CGRect r = [host convertRect:v.bounds fromView:v];
    CGRect i = CGRectIntersection(r, host.bounds);
    if (CGRectIsNull(i)) return 0;
    CGFloat area = host.bounds.size.width * host.bounds.size.height;
    return area > 0 ? (i.size.width * i.size.height) / area : 0;
}

static void NBCollect(UIView *root, UIView *host, int depth, BOOL *passcode) {
    if (depth > 16) return;
    for (UIView *v in root.subviews) {
        if (v == gBar) continue;
        NSString *n = NSStringFromClass([v class]);
        if ([n containsString:@"Passcode"] && NBCoverage(v, host) > 0.25) *passcode = YES;
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            CGFloat w = sv.bounds.size.width;
            if (w >= host.bounds.size.width * 0.6 && sv.contentSize.width >= w * 1.6) [gPageScrolls addObject:sv];
            if ([n containsString:@"Notification"]) [gNotifScrolls addObject:sv];
        } else if ([n containsString:@"NotificationListCell"] || [n containsString:@"ShortLookView"] || [n containsString:@"NotificationViewControllerView"]) {
            [gNotifCells addObject:v];
        }
        NBCollect(v, host, depth + 1, passcode);
    }
}

static CGPoint NBBaseFor(UIScrollView *sv, BOOL learn) {
    NSValue *b = [gBase objectForKey:sv];
    if (!b || (learn && !sv.isDragging && !sv.isDecelerating)) {
        b = [NSValue valueWithCGPoint:sv.contentOffset];
        [gBase setObject:b forKey:sv];
    }
    return b.CGPointValue;
}

static BOOL NBKeyboardOnScreen(void) {
    if (gKeyboardUp) return YES;
    Class k = NSClassFromString(@"UIKeyboard");
    SEL s = NSSelectorFromString(@"isOnScreen");
    if (k && [k respondsToSelector:s]) return ((BOOL (*)(id, SEL))objc_msgSend)((id)k, s);
    return NO;
}

// The lock screen editor / wallpaper switcher (long press on the lock screen) is shown over the cover sheet.
static BOOL gEditorCached;
static CFAbsoluteTime gEditorScan;

static BOOL NBEditorName(NSString *n) {
    BOOL poster = [n containsString:@"Poster"] || [n hasPrefix:@"PR"] || [n containsString:@"Wallpaper"] || [n containsString:@"LockScreen"];
    if (!poster) return NO;
    for (NSString *k in @[@"Switcher", @"Editing", @"Editor", @"Gallery", @"Customiz"]) {
        if ([n containsString:k]) return YES;
    }
    return NO;
}

static BOOL NBFindEditor(UIView *v, UIView *root, int depth, NSMutableString *log) {
    if (depth > 9) return NO;
    NSString *n = NSStringFromClass([v class]);
    if (log && depth <= 3) [log appendFormat:@"%*s%@\n", depth * 2, "", n];
    if (v != gBar && NBEditorName(n) && NBCoverage(v, root) > 0.25) return YES;
    for (UIView *s in v.subviews) {
        if (s == gBar) continue;
        if (NBFindEditor(s, root, depth + 1, log)) return YES;
    }
    return NO;
}

static BOOL NBEditorVisible(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gEditorScan < 0.15) return gEditorCached;
    gEditorScan = now;
    BOOL found = NO;
    NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) [wins addObjectsFromArray:((UIWindowScene *)sc).windows];
    }
    for (UIWindow *w in [UIApplication sharedApplication].windows) if (![wins containsObject:w]) [wins addObject:w];
    NSMutableString *log = nil;

    for (UIWindow *w in wins) {
        if (w.hidden || w.alpha < 0.05) continue;
        NSString *wn = NSStringFromClass([w class]);

        if (NBEditorName(wn) || NBFindEditor(w, w, 0, log)) { found = YES; break; }
    }

    gEditorCached = found;
    return found;
}

static BOOL gQuickSeenFull;   // the stock buttons were fully visible at some point of this lock session

static BOOL NBShouldHideBar(void) {
    if (gQuick.window && NBEffectiveAlpha(gQuick) >= 0.95) gQuickSeenFull = YES;
    UIView *host = gHost;
    if (!host || !host.window) return NO;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastScan > 0.2) {
        gLastScan = now;
        [gPageScrolls removeAllObjects];
        [gNotifScrolls removeAllObjects];
        [gNotifCells removeAllObjects];
        BOOL pc = NO;
        NBCollect(host, host, 0, &pc);
        gPasscodeCached = pc;
    }
    BOOL learning = now < gBaselineUntil;

    NSString *reason = nil;
    // notifications no longer hide the bar (on iOS 16+ they never reach it)
    if (NBKeyboardOnScreen()) reason = @"keyboard";
    else if (gPasscodeCached) reason = @"passcode";
    else if (NBEditorVisible()) reason = @"editor";
    else if (!learning && gQuickSeenFull && gQuick.window && NBEffectiveAlpha(gQuick) < 0.1) reason = @"quick-hidden";

    if (!reason) {
        for (UIScrollView *sv in gPageScrolls.allObjects) {
            CGPoint base = NBBaseFor(sv, learning);
            if (learning) continue;
            if (fabs(sv.contentOffset.x - base.x) > sv.bounds.size.width * 0.18) {
                reason = [NSString stringWithFormat:@"page:%@ off=%.0f base=%.0f", NSStringFromClass([sv class]), sv.contentOffset.x, base.x];
                break;
            }
        }
    }

    gReason = reason;
    return reason != nil;
}



#pragma mark - Hooks

#pragma mark - Text log (state timeline only, for the settings page "send log")

static NSString *const kLogPath = @"/var/mobile/Library/Preferences/com.nowbarx.diag.txt";
static NSString *gLastState;
static CFAbsoluteTime gLastLogTime;


// Class names only (never any text): what is on screen when the cover sheet shows up while the bar is parked.
static void NBTreeNames(UIView *v, int depth, NSMutableString *out) {
    if (depth > 6 || out.length > 6000) return;
    [out appendFormat:@"%@%@ a=%.1f h=%d %.0fx%.0f@%.0f,%.0f%@\n",
        [@"" stringByPaddingToLength:(NSUInteger)depth * 2 withString:@" " startingAtIndex:0],
        NSStringFromClass([v class]), v.alpha, v.hidden, v.frame.size.width, v.frame.size.height, v.frame.origin.x, v.frame.origin.y,
        (v == (UIView *)gBar) ? @"  <== NOWBAR" : @""];
    for (UIView *s in v.subviews) NBTreeNames(s, depth + 1, out);
}

static void NBLogCurtain(void) {
    UIView *h = gHost;
    NSMutableString *out = [NSMutableString stringWithFormat:@"CURTAIN bar: hidden=%d alpha=%.1f tx=%.0f window=%d superview=%@ parked=%d real=%d\n",
        gBar.hidden, gBar.alpha, gBar.transform.tx, gBar.window != nil, NSStringFromClass([gBar.superview class]), gParked, gRealLock];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        [out appendFormat:@"  window %@ lvl=%.0f hidden=%d a=%.1f\n", NSStringFromClass([w class]), w.windowLevel, w.hidden, w.alpha];
    }
    if (h.window) NBTreeNames(h.window, 0, out);
    NBLogLine(out);
}

// Looks for any NowBarX view that is visible while it should not be (home screen, apps): names its superview chain.
// Layer tree by class names only (no text): shows things that are not views, e.g. snapshots and replicas.
static void NBLayerNames(CALayer *l, int depth, NSMutableString *out, int *budget) {
    if (!l || depth > 8 || (*budget)-- <= 0 || out.length > 12000) return;
    if (l.hidden || l.opacity < 0.01) return;
    id d = l.delegate;
    [out appendFormat:@"%@%@ (%@) o=%.1f %.0fx%.0f@%.0f,%.0f%@%@\n",
        [@"" stringByPaddingToLength:(NSUInteger)depth * 2 withString:@" " startingAtIndex:0],
        NSStringFromClass([l class]), d ? NSStringFromClass([d class]) : @"-", l.opacity,
        l.bounds.size.width, l.bounds.size.height, l.position.x, l.position.y,
        l.contents ? @" CONTENTS" : @"", (d && d == (id)gBar) ? @"  <== NOWBAR" : @""];
    for (CALayer *s in l.sublayers) NBLayerNames(s, depth + 1, out, budget);
}

static void NBLogScene(NSString *tag) {
    NSMutableString *out = [NSMutableString stringWithFormat:@"SCENE %@ bar: hidden=%d alpha=%.1f tx=%.0f window=%d parked=%d real=%d cover=%d\n",
        tag, gBar.hidden, gBar.alpha, gBar.transform.tx, gBar.window != nil, gParked, gRealLock, gCoverVisible];
    int budget = 900;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        [out appendFormat:@"WINDOW %@ lvl=%.0f a=%.1f\n", NSStringFromClass([w class]), w.windowLevel, w.alpha];
        NBLayerNames(w.layer, 1, out, &budget);
    }
    NBLogLine(out);
}

static NSString *gLastZombie;
static void NBZombieWalk(UIView *v, NSString *chain, BOOL ok, NSMutableString *found, int *budget) {
    if (!v || (*budget)-- <= 0) return;
    BOOL vis = ok && !v.hidden && v.alpha > 0.01;
    NSString *cn = NSStringFromClass([v class]);
    NSString *c2 = [chain stringByAppendingFormat:@"/%@", cn];
    if (vis && [cn isEqualToString:@"NBBarView"]) {
        CGRect r = [v convertRect:v.bounds toView:nil];
        if (r.origin.x > -2000 && r.origin.x < 3000) [found appendFormat:@"  VISIBLE %@ frame=%@ tx=%.0f\n", c2, NSStringFromCGRect(r), v.transform.tx];
    }
    for (UIView *s in v.subviews) NBZombieWalk(s, c2, vis, found, budget);
}

static void NBZombieScan(void) {
    if (gCoverVisible && !gParked) return;   // legitimate: the lock screen itself
    NSMutableString *found = [NSMutableString string];
    int budget = 6000;
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
        if (win.hidden || win.alpha < 0.01) continue;
        NBZombieWalk(win, NSStringFromClass([win class]), YES, found, &budget);
    }
    if (found.length && ![found isEqualToString:gLastZombie]) {
        gLastZombie = [found copy];
        NBLogLine([@"ZOMBIE nowbar visible outside the lock screen:\n" stringByAppendingString:found]);
        NBLogScene(@"zombie");
        gBar.hidden = YES;
        gBar.transform = CGAffineTransformMakeTranslation(-4000, 0);
    } else if (!found.length) gLastZombie = nil;
}

static void NBLogLine(NSString *line) {
    @try {
        static NSDateFormatter *df;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; });
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *at = [fm attributesOfItemAtPath:kLogPath error:nil];
        if (!at) [fm createFileAtPath:kLogPath contents:nil attributes:nil];
        else if ([at fileSize] > 300 * 1024) [@"" writeToFile:kLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
        if (!h) return;
        [h seekToEndOfFile];
        [h writeData:[[NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], line] dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    } @catch (NSException *e) {}
}

// Class names only (public API): where the stock player lives and why it is not hidden.
static void NBMediaNames(UIView *v, int depth, NSMutableDictionary<NSString *, NSNumber *> *out, UILabel **found) {
    if (depth > 26) return;
    NBItem *it = [[NBDataSource shared] mediaItem];
    for (UIView *s in v.subviews) {
        if (s == gBar) continue;
        NSString *n = NSStringFromClass([s class]);
        for (NSString *k in @[@"Media", @"NowPlaying", @"MRU", @"Adjunct", @"Platter", @"Player", @"Marquee", @"Notification"]) {
            if ([n containsString:k]) { out[n] = @(out[n].intValue + 1); break; }
        }
        if (!*found && it.title.length && [s isKindOfClass:[UILabel class]] && [((UILabel *)s).text isEqualToString:it.title]) *found = (UILabel *)s;
        NBMediaNames(s, depth + 1, out, found);
    }
}

static void NBLogMediaInfo(void) {
    static int logged;
    if (logged++ >= 6) return;
    UIView *host = gHost;
    if (!host || !host.window) { NBLogLine(@"MEDIAINFO no host window"); return; }
    NSMutableString *w = [NSMutableString string];
    NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) [wins addObjectsFromArray:((UIWindowScene *)sc).windows];
    }
    for (UIWindow *x in wins) [w appendFormat:@"%@/lvl%.0f/%@/a%.1f%@ ", NSStringFromClass([x class]), x.windowLevel, x.hidden ? @"hid" : @"vis", x.alpha, x == host.window ? @"(HOST)" : @""];
    NBLogLine([@"MEDIAINFO windows: " stringByAppendingString:w]);
    NSMutableString *chain = [NSMutableString string];
    for (UIView *x = host; x; x = x.superview) [chain appendFormat:@"%@ < ", NSStringFromClass([x class])];
    NBLogLine([@"MEDIAINFO host chain: " stringByAppendingString:chain]);
    NSMutableString *top = [NSMutableString string];
    for (UIView *x in host.window.subviews) [top appendFormat:@"%@, ", NSStringFromClass([x class])];
    NBLogLine([@"MEDIAINFO window children: " stringByAppendingString:top]);
    NSMutableDictionary<NSString *, NSNumber *> *names = [NSMutableDictionary dictionary];
    UILabel *lab = nil;
    NBMediaNames(host.window, 0, names, &lab);
    NBLogLine([NSString stringWithFormat:@"MEDIAINFO keyword classes: %@", names]);
    if (lab) {
        NSMutableString *c = [NSMutableString string];
        BOOL inHost = NO;
        for (UIView *x = lab; x; x = x.superview) {
            [c appendFormat:@"%@[%.0fx%.0f a%.1f%@] < ", NSStringFromClass([x class]), x.bounds.size.width, x.bounds.size.height, x.alpha, x.hidden ? @" hid" : @""];
            if (x == host) inHost = YES;
        }
        NBLogLine([NSString stringWithFormat:@"MEDIAINFO title label found inHost=%d chain: %@", inHost, c]);
    } else {
        NBLogLine(@"MEDIAINFO title label NOT found in the cover sheet window");
    }
    UIView *cc = nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:host.window];
    for (int g = 0; stack.count && g < 4000 && !cc; g++) {
        UIView *x = stack.firstObject; [stack removeObjectAtIndex:0];
        if ([NSStringFromClass([x class]) isEqualToString:@"PLPlatterCustomContentView"]) { cc = x; break; }
        for (UIView *s in x.subviews) if (s != gBar) [stack addObject:s];
    }
    if (cc) {
        NSMutableString *inner = [NSMutableString string];
        NSMutableArray<NSArray *> *q = [NSMutableArray arrayWithObject:@[cc, @0]];
        int n = 0;
        while (q.count && n++ < 60) {
            NSArray *e = q.firstObject; [q removeObjectAtIndex:0];
            UIView *x = e[0]; int d = [e[1] intValue];
            [inner appendFormat:@"%*s%@ %.0fx%.0f\n", d * 2, "", NSStringFromClass([x class]), x.bounds.size.width, x.bounds.size.height];
            if (d < 6) for (UIView *s in x.subviews) [q addObject:@[s, @(d + 1)]];
        }
        NBLogLine([@"MEDIAINFO custom content tree:\n" stringByAppendingString:inner]);
    }
    NBLogLine([NSString stringWithFormat:@"MEDIAINFO hiddenMedia=%lu hideStockPlayer=%d", (unsigned long)gHiddenMedia.count, [NBSettings shared].hideStockPlayer]);
    NSMutableString *cls = [NSMutableString string];
    for (NSString *c in @[@"CSMediaControlsViewController", @"MRUCoverSheetViewController", @"MRUNowPlayingView", @"CSAdjunctListView", @"CSQuickActionsView", @"MTMaterialView"]) {
        [cls appendFormat:@"%@=%d ", c, NSClassFromString(c) != nil];
    }
    NBLogLine([@"MEDIAINFO classes: " stringByAppendingString:cls]);
}

// Only public values: no view trees, no private selectors.
static void NBLogState(CGFloat p) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastLogTime < 0.1) return;
    gLastLogTime = now;
    UIView *host = gHost;
    CGPoint o = CGPointZero;
    if (host.window) {
        CALayer *pl = host.layer.presentationLayer ?: host.layer;
        o = [pl convertPoint:CGPointZero toLayer:host.window.layer];
    }
    UIView *q = gQuick;
    CGFloat qa = (q && q.window) ? NBEffectiveAlpha(q) : -1;
    CGFloat ha = host ? NBEffectiveAlpha(host) : -1;
    CGRect sr = host.window ? [host convertRect:host.bounds toCoordinateSpace:[UIScreen mainScreen].coordinateSpace] : CGRectZero;
    UIWindow *hw = host.window;
    NSString *st = [NSString stringWithFormat:@"locked=%d session=%d barHidden=%d barTy=%.0f p=%.1f hostY=%.0f scrY=%.0f scrScale=%.2f winY=%.0f winA=%.1f hostA=%.1f quickA=%.1f seenFull=%d editor=%d reason=%@ kb=%d pass=%d media=%d hiddenMedia=%lu parked=%d real=%d tx=%.0f",
        NBRawLocked(), gSessionLocked, gBar.hidden, round(gBar.transform.ty / 20) * 20, round(p * 10) / 10, round(o.y / 10) * 10,
        round(sr.origin.y / 10) * 10, round((host.bounds.size.height > 1 ? sr.size.height / host.bounds.size.height : 1) * 50) / 50,
        hw ? round(hw.frame.origin.y / 10) * 10 : 0, hw ? round(hw.alpha * 10) / 10 : -1,
        round(ha * 10) / 10, round(qa * 10) / 10, gQuickSeenFull, gEditorCached, gReason ?: @"-",
        gKeyboardUp, gPasscodeCached, [[NBDataSource shared] hasMedia], (unsigned long)gHiddenMedia.count, gParked, gRealLock, gBar.transform.tx];
    if ([st isEqualToString:gLastState]) return;
    gLastState = st;
    NBLogLine(st);
}

%hook CSCoverSheetViewController

- (void)viewDidLoad {
    %orig;
    NBEnsureBar(self);
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (!gCoverVisible) {
        gCoverVisible = YES;
        gRealLock = NO;
        gSessionLocked = NBRawLocked();
        NBLogLine([NSString stringWithFormat:@"EVENT session start locked=%d", gSessionLocked]);
    } else if (gLeaving && !NBRawLocked()) {
        // The phone is already unlocked and the cover sheet comes back before it has even finished leaving:
        // that is the curtain pulled right after unlocking, not a rubber-band on the lock screen.
        gParked = YES;
        gRealLock = NO;
        NBLogLine(@"EVENT curtain right after unlock: parked");
    }
    gLeaving = NO;
    gQuickSeenFull = NO;
    NBLogLine(@"EVENT coverSheet willAppear");
    if (gParked) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gCoverVisible && gParked) { NBLogCurtain(); NBLogScene(@"curtain 0.7s"); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gCoverVisible && gParked) NBLogScene(@"curtain 2s");
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gCoverVisible && [[NBDataSource shared] hasMedia]) NBLogMediaInfo();
    });
    gKeyboardUp = NO;   // a keyboard that was up when the lock screen went away must not stick
    gBaselineUntil = CFAbsoluteTimeGetCurrent() + 1.2;   // learn the resting scroll positions
    NBEnsureBar(self);
    [gBar setActive:YES];
    NBUpdateStock();
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NBUpdateStock();
    NBMaybeDump();

}

- (void)viewDidLayoutSubviews {
    %orig;
    NBEnsureBar(self);
    NBUpdateStock();
    [gBar checkSuppressed];
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    NBLogLine(@"EVENT coverSheet willDisappear");
    gLeaving = YES;
    [gBar setActive:NO];   // the bar is gone before the system can take any picture of the lock screen
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    NBLogLine(@"EVENT coverSheet didDisappear");
    gCoverVisible = NO;
    gSessionLocked = NO;
    gRealLock = NO;
    gLeaving = NO;
    gParked = YES;
    NBLogLine(@"EVENT parked");
    for (NSNumber *dly in @[@0.3, @1.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([dly doubleValue] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NBLogScene([NSString stringWithFormat:@"after unlock +%.1fs", [dly doubleValue]]);
        });
    }
    [gBar setActive:NO];
}

%end

#pragma mark - Stock flashlight / camera buttons


// The system keeps them at the bottom, a bit in from the sides. Move them toward the corners (like on Android).
static void NBPlaceStockButtons(UIView *q) {
    NBSettings *st = [NBSettings shared];
    UIWindow *w = q.window;
    if (!w) return;
    NSMutableArray<UIView *> *btns = [NSMutableArray array];
    for (UIView *v in q.subviews) {
        if (v.hidden) continue;
        NSString *n = NSStringFromClass([v class]);
        if ([v isKindOfClass:[UIControl class]] || [n containsString:@"Button"]) [btns addObject:v];
    }
    if (btns.count < 2) return;
    [btns sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return a.center.x < b.center.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    UIView *L = btns.firstObject, *R = btns.lastObject;
    if (!NBStockEffect) {   // copy the buttons' own glass so the capsule matches it exactly
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:L];
        for (int guard = 0; stack.count && guard < 60; guard++) {
            UIView *x = stack.firstObject;
            [stack removeObjectAtIndex:0];
            if ([x isKindOfClass:[UIVisualEffectView class]] && ((UIVisualEffectView *)x).effect) {
                NBStockEffect = ((UIVisualEffectView *)x).effect;
                [[NSNotificationCenter defaultCenter] postNotificationName:NBSettingsChangedNotification object:nil];
                break;
            }
            [stack addObjectsFromArray:x.subviews];
        }
    }
    L.transform = CGAffineTransformIdentity;
    R.transform = CGAffineTransformIdentity;
    if (!st.stockMove) return;
    CGFloat S = st.stockSize;
    CGRect wb = w.bounds;
    CGFloat cy = wb.size.height - st.stockBottom - S / 2;
    CGPoint pl = [q convertPoint:CGPointMake(st.stockSide + S / 2, cy) fromView:w];
    CGPoint pr = [q convertPoint:CGPointMake(wb.size.width - st.stockSide - S / 2, cy) fromView:w];
    // Resize the real frame instead of scaling with a transform: a transform left the button's icon blank.
    for (NSArray *pair in @[@[L, [NSValue valueWithCGPoint:pl]], @[R, [NSValue valueWithCGPoint:pr]]]) {
        UIView *v = pair[0];
        v.bounds = CGRectMake(0, 0, S, S);
        v.center = [pair[1] CGPointValue];
        v.layer.cornerRadius = S / 2;
        [v setNeedsLayout];
        [v layoutIfNeeded];
        for (UIView *sub in v.subviews) sub.hidden = NO;
    }
}

// iOS 16+: the player's view controllers hide their own view, so it never shows even for a frame.
static void NBHidePlayerView(UIViewController *vc) {
    NBSettings *st = [NBSettings shared];
    if (!(st.enabled && st.hideStockPlayer && [[NBDataSource shared] hasMedia]) || !vc.isViewLoaded) return;
    UIView *host = gHost ?: vc.view.window;
    if (host) NBHideMediaWithBackground(vc.view, host);
}

%hook CSMediaControlsViewController
- (void)viewDidLayoutSubviews { %orig; NBHidePlayerView(self); }
- (void)viewWillAppear:(BOOL)a { %orig; NBHidePlayerView(self); }
%end

%hook MRUCoverSheetViewController
- (void)viewDidLayoutSubviews { %orig; NBHidePlayerView(self); }
- (void)viewWillAppear:(BOOL)a { %orig; NBHidePlayerView(self); }
%end

%hook CSQuickActionsView

- (void)layoutSubviews {
    %orig;
    gQuick = self;
    NBPlaceStockButtons(self);
}

%end

// The screen going off is the only reliable "the phone was locked" signal: lockcomplete, hasBlankedScreen and
// isUILocked all fire while the curtain is pulled or the phone is being unlocked.
static int gDisplayToken;
static int gBlankToken;
static void NBWatchDisplay(void) {
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &gBlankToken, dispatch_get_main_queue(), ^(int tok) {
        NBLogLine(@"EVENT hasBlankedScreen (log only)");
    });
    notify_register_dispatch("com.apple.iokit.hid.displayStatus", &gDisplayToken, dispatch_get_main_queue(), ^(int tok) {
        uint64_t s = 1;
        notify_get_state(tok, &s);
        NBLogLine([NSString stringWithFormat:@"EVENT display %@", s ? @"on" : @"off"]);
        if (!s) { gParked = NO; NBLogLine(@"EVENT unparked: screen off"); }
    });
}

%ctor {
    @autoreleasepool {
        gHiddenMedia = [NSHashTable weakObjectsHashTable];
        gHiddenHint = [NSHashTable weakObjectsHashTable];
        gPageScrolls = [NSHashTable weakObjectsHashTable];
        gNotifCells = [NSHashTable weakObjectsHashTable];
        gNotifScrolls = [NSHashTable weakObjectsHashTable];
        gBase = [NSMapTable weakToStrongObjectsMapTable];
        NSNotificationCenter *kc = [NSNotificationCenter defaultCenter];
        [kc addObserverForName:UIKeyboardWillShowNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) { gKeyboardUp = YES; }];
        [kc addObserverForName:UIKeyboardWillHideNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) { gKeyboardUp = NO; }];
        [NBSettings shared];
        [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *tm) { NBZombieScan(); }];
        NBWatchDisplay();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!NBRawLocked()) { gParked = YES; NBLogLine(@"EVENT parked (startup, phone unlocked)"); }
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NBDataSource shared] start];
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserverForName:NBItemsChangedNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                NBUpdateStock();
                NBMaybeDump();
            }];
            [nc addObserverForName:NBSettingsChangedNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                NBUpdateStock();
                [gQuick setNeedsLayout];
            }];
        });
    }
}
