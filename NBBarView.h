#import <UIKit/UIKit.h>

// The material of the system flashlight / camera buttons, copied once they are seen (nil until then).
extern UIVisualEffect *NBStockEffect;

@interface NBBarView : UIView
- (void)setActive:(BOOL)active;
// Asked regularly: return YES while the passcode screen is up, the bar then fades out.
@property (nonatomic, copy) BOOL (^suppressProbe)(void);
// 0 = bar in place, 1 = fully slid down. Asked every frame: follows the unlock swipe, editor, search...
@property (nonatomic, copy) CGFloat (^progressProbe)(void);
@property (nonatomic, copy) BOOL (^lockedProbe)(void);   // NO while the cover sheet is only a curtain over the home screen / an app
- (CGRect)capsuleFrame;   // resting frame of the collapsed capsule, in the bar's coordinates
- (void)checkSuppressed;
- (void)checkSuppressedAnimated:(BOOL)animated;
@property (nonatomic, copy) void (^tickHook)(void);   // called a few times a second while the lock screen is up
@end
