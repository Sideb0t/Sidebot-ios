#import "SBATouchSynthesis.h"
#import <objc/message.h>

static UIWindow *SBAKeyWindow(void) {
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (window.isKeyWindow) return window;
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

/// KVC onto a UIKit object's private state; a key UIKit does not expose is skipped, not fatal.
static void SBASetValue(id object, NSString *key, id value) {
    @try {
        [object setValue:value forKey:key];
    } @catch (NSException *exception) {
        (void)exception;
    }
}

static UITouch *SBANewTouch(UIWindow *window, UIView *view, CGPoint point, UITouchPhase phase,
                            NSUInteger tapCount, NSTimeInterval timestamp) {
    UITouch *touch = [[UITouch alloc] init];
    SBASetValue(touch, @"window", window);
    SBASetValue(touch, @"view", view);
    SBASetValue(touch, @"locationInWindow", [NSValue valueWithCGPoint:point]);
    SBASetValue(touch, @"previousLocationInWindow", [NSValue valueWithCGPoint:point]);
    SBASetValue(touch, @"preciseLocationInWindow", [NSValue valueWithCGPoint:point]);
    SBASetValue(touch, @"previousPreciseLocationInWindow", [NSValue valueWithCGPoint:point]);
    SBASetValue(touch, @"phase", @(phase));
    SBASetValue(touch, @"tapCount", @(tapCount));
    SBASetValue(touch, @"timestamp", @(timestamp));
    SBASetValue(touch, @"pathIndex", @0);
    SBASetValue(touch, @"pathIdentity", @0);
    SBASetValue(touch, @"force", @1.0);
    SBASetValue(touch, @"maximumPossibleForce", @1.0);
    return touch;
}

static UIEvent *SBAEventWithTouch(UITouch *touch) {
    UIEvent *event = [[UIEvent alloc] init];
    SEL addSel = NSSelectorFromString(@"_addTouch:forDelayedDelivery:");
    if ([event respondsToSelector:addSel]) {
        typedef void (*AddTouchFn)(id, SEL, UITouch *, BOOL);
        ((AddTouchFn)objc_msgSend)(event, addSel, touch, NO);
    }
    SBASetValue(event, @"timestamp", @([NSProcessInfo processInfo].systemUptime));
    return event;
}

static BOOL SBADispatchTouch(UITouch *touch) {
    UIEvent *event = SBAEventWithTouch(touch);
    if (!event) return NO;
    [UIApplication.sharedApplication sendEvent:event];
    return YES;
}

void SBATap(CGPoint point, SBATouchResult completion) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = SBAKeyWindow();
        if (!window) {
            completion(NO, @"no key window");
            return;
        }
        UIView *view = [window hitTest:point withEvent:nil] ?: window;
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;

        UIWindow *touchWindow = window;
        UITouch *down = SBANewTouch(touchWindow, view, point, UITouchPhaseBegan, 1, now);
        if (!SBADispatchTouch(down)) {
            completion(NO, @"could not build the touch event (UIEvent._addTouch is unavailable)");
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UITouch *up = SBANewTouch(touchWindow, view, point, UITouchPhaseEnded, 1,
                                      [NSProcessInfo processInfo].systemUptime);
            SBADispatchTouch(up);
            completion(YES, nil);
        });
    });
}

void SBASwipe(CGPoint from, CGPoint to, NSTimeInterval duration, SBATouchResult completion) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = SBAKeyWindow();
        if (!window) {
            completion(NO, @"no key window");
            return;
        }
        UIView *view = [window hitTest:from withEvent:nil] ?: window;
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        UITouch *down = SBANewTouch(window, view, from, UITouchPhaseBegan, 1, now);
        if (!SBADispatchTouch(down)) {
            completion(NO, @"could not build the touch event (UIEvent._addTouch is unavailable)");
            return;
        }

        const NSInteger steps = 18;
        NSTimeInterval step = MAX(duration, 0.12) / (NSTimeInterval)steps;
        for (NSInteger index = 1; index <= steps; index++) {
            CGFloat progress = (CGFloat)index / (CGFloat)steps;
            CGPoint point = CGPointMake(from.x + (to.x - from.x) * progress,
                                        from.y + (to.y - from.y) * progress);
            UITouchPhase phase = index == steps ? UITouchPhaseEnded : UITouchPhaseMoved;
            UITouch *move = SBANewTouch(window, view, point, phase, 1, [NSProcessInfo processInfo].systemUptime);
            SBADispatchTouch(move);
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:step]];
        }
        completion(YES, nil);
    });
}
