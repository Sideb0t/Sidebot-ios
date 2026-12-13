// Touch synthesis with UIKit's private touch/event plumbing — the same in-process route apps like TouchSynth use.
// Nothing here is public API: every step is guarded, and a failure is reported instead of pretended.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SBATouchResult)(BOOL ok, NSString * _Nullable error);

/// Single tap at `point` (window coordinates).
void SBATap(CGPoint point, SBATouchResult completion);
/// Swipe from `from` to `to` over `duration` seconds.
void SBASwipe(CGPoint from, CGPoint to, NSTimeInterval duration, SBATouchResult completion);

NS_ASSUME_NONNULL_END
