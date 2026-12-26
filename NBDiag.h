#import <Foundation/Foundation.h>

// Diagnostics: a timeline of the lock screen state plus snapshots of its view tree, written to a text file
// that the tweak's settings page can send over AirDrop.
extern NSString *const NBDiagPath;

@interface NBDiag : NSObject
+ (void)start;
+ (BOOL)enabled;
+ (void)beginRisky;   // around work that touches private views
+ (void)endRisky;
+ (void)log:(NSString *)line;
+ (void)flush;
+ (void)setManualHandler:(void (^)(void))handler;   // "collect now" from the settings page
@end
