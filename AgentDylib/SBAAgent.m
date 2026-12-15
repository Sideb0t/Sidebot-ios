// SideBotAgent entry point: starts on load (no CydiaSubstrate, no logos), serves 127.0.0.1:8788 and puts a small
// "AI" button over the app.
//
//   GET  /                     status JSON
//   GET  /health               {"ok":true}
//   GET  /screenshot?format=png|jpg&scale=1
//   POST /tap    {"x":120,"y":400}
//   POST /swipe  {"x1":120,"y1":700,"x2":120,"y2":200,"duration":0.35}
//   POST /button {"visible":false}
//
// Coordinates are window points; a value of 0…1 for both x and y is read as a fraction of the window.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "SBAHTTPServer.h"
#import "SBATouchSynthesis.h"

static const uint16_t SBAAgentPort = 8788;

@interface SBAAgent : NSObject
@property(nonatomic) SBAHTTPServer *server;
@property(nonatomic) UIWindow *overlayWindow;
@property(nonatomic) UILabel *statusLabel;
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (void)setButtonVisible:(BOOL)visible;
@end

@interface SBAAgent ()
- (NSData *)responseForMethod:(NSString *)method path:(NSString *)path body:(NSData *)body
                  contentType:(NSString **)contentType;
- (NSDictionary *)jsonFromBody:(NSData *)body;
- (CGPoint)pointFromJSON:(NSDictionary *)json xKey:(NSString *)xKey yKey:(NSString *)yKey
                    altX:(NSString *)altX altY:(NSString *)altY;
@end

/// Only the floating control receives touches; everything else falls through to the app underneath.
@interface SBAPassthroughWindow : UIWindow
@end

@implementation SBAPassthroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

@implementation SBAAgent

+ (instancetype)shared {
    static SBAAgent *agent;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ agent = [[SBAAgent alloc] init]; });
    return agent;
}

- (void)start {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(attachOverlayToActiveScene)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(attachOverlayToActiveScene)
                   name:UISceneDidActivateNotification object:nil];
    // A constructor runs before any scene exists; try again shortly after launch as well.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self attachOverlayToActiveScene];
    });
    if (self.server.isRunning) return;
    __weak typeof(self) weakSelf = self;
    SBAHTTPServer *server = [[SBAHTTPServer alloc] initWithPort:SBAAgentPort
                                                        handler:^NSData *(NSString *method, NSString *path, NSData *body,
                                                                           NSString **contentType) {
        return [weakSelf responseForMethod:method path:path body:body contentType:contentType];
    }];
    NSError *error = nil;
    if (![server startWithError:&error]) {
        NSLog(@"[SideBotAgent] %@", error.localizedDescription);
        self.statusLabel.text = [NSString stringWithFormat:@"AI: port %u busy", SBAAgentPort];
        return;
    }
    self.server = server;
    NSLog(@"[SideBotAgent] listening on http://127.0.0.1:%u", SBAAgentPort);
    self.statusLabel.text = [NSString stringWithFormat:@"AI %u", SBAAgentPort];
    [self setButtonVisible:YES];
}

- (void)stop {
    [self.server stop];
    self.server = nil;
    self.statusLabel.text = @"AI off";
}

#pragma mark HTTP

- (NSData *)responseForMethod:(NSString *)method path:(NSString *)pathWithQuery body:(NSData *)body
                  contentType:(NSString **)contentType {
    NSArray<NSString *> *parts = [pathWithQuery componentsSeparatedByString:@"?"];
    NSString *routePath = parts.firstObject ?: @"/";
    NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary dictionary];
    if (parts.count > 1) {
        for (NSString *pair in [parts[1] componentsSeparatedByString:@"&"]) {
            NSArray<NSString *> *kv = [pair componentsSeparatedByString:@"="];
            if (kv.count == 2) query[kv[0]] = [kv[1] stringByRemovingPercentEncoding] ?: kv[1];
        }
    }

    if ([routePath isEqualToString:@"/health"]) {
        return SBAJSONResponse(@{@"ok": @YES}, contentType);
    }
    if ([routePath isEqualToString:@"/"] || [routePath isEqualToString:@"/status"]) {
        CGSize size = UIScreen.mainScreen.bounds.size;
        return SBAJSONResponse(@{@"ok": @YES,
                                 @"port": @(SBAAgentPort),
                                 @"size": @{@"width": @(size.width), @"height": @(size.height)},
                                 @"endpoints": @[@"GET /screenshot", @"POST /tap", @"POST /swipe"]},
                               contentType);
    }
    if ([routePath isEqualToString:@"/screenshot"]) {
        NSString *format = query[@"format"] ?: @"png";
        CGFloat scale = query[@"scale"] ? (CGFloat)[query[@"scale"] doubleValue] : 0;
        NSString *error = nil;
        NSData *image = SBAScreenshotData(format, scale, &error);
        if (!image) return SBAJSONResponse(@{@"ok": @NO, @"error": error ?: @"screenshot failed"}, contentType);
        if (contentType) *contentType = ([format.lowercaseString hasPrefix:@"jp"]) ? @"image/jpeg" : @"image/png";
        return image;
    }
    if ([routePath isEqualToString:@"/tap"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = [self jsonFromBody:body];
        CGPoint point = [self pointFromJSON:json xKey:@"x" yKey:@"y" altX:nil altY:nil];
        __block NSData *response = nil;
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        SBATap(point, ^(BOOL ok, NSString *error) {
            response = SBAJSONResponse(ok ? @{@"ok": @YES, @"x": @(point.x), @"y": @(point.y)}
                                          : @{@"ok": @NO, @"error": error ?: @"tap failed"}, NULL);
            dispatch_semaphore_signal(semaphore);
        });
        dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        if (contentType) *contentType = @"application/json";
        return response ?: SBAJSONResponse(@{@"ok": @NO, @"error": @"tap timed out"}, contentType);
    }
    if ([routePath isEqualToString:@"/swipe"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = [self jsonFromBody:body];
        CGPoint from = [self pointFromJSON:json xKey:@"x1" yKey:@"y1" altX:@"x" altY:@"y"];
        CGPoint to = [self pointFromJSON:json xKey:@"x2" yKey:@"y2" altX:nil altY:nil];
        NSTimeInterval duration = [json[@"duration"] doubleValue];
        if (duration <= 0) duration = 0.3;
        __block NSData *response = nil;
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        SBASwipe(from, to, duration, ^(BOOL ok, NSString *error) {
            response = SBAJSONResponse(ok ? @{@"ok": @YES}
                                          : @{@"ok": @NO, @"error": error ?: @"swipe failed"}, NULL);
            dispatch_semaphore_signal(semaphore);
        });
        dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)));
        if (contentType) *contentType = @"application/json";
        return response ?: SBAJSONResponse(@{@"ok": @NO, @"error": @"swipe timed out"}, contentType);
    }
    if ([routePath isEqualToString:@"/button"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = [self jsonFromBody:body];
        BOOL visible = json[@"visible"] ? [json[@"visible"] boolValue] : YES;
        dispatch_async(dispatch_get_main_queue(), ^{ [self setButtonVisible:visible]; });
        return SBAJSONResponse(@{@"ok": @YES, @"visible": @(visible)}, contentType);
    }
    return SBAJSONResponse(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"unknown route %@ %@", method, routePath]},
                           contentType);
}

- (NSDictionary *)jsonFromBody:(NSData *)body {
    if (body.length == 0) return @{};
    id json = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    return [json isKindOfClass:NSDictionary.class] ? json : @{};
}

- (CGPoint)pointFromJSON:(NSDictionary *)json xKey:(NSString *)xKey yKey:(NSString *)yKey
                    altX:(NSString *)altX altY:(NSString *)altY {
    CGFloat x = [json[xKey] doubleValue];
    CGFloat y = [json[yKey] doubleValue];
    if ((x == 0 && y == 0) && altX) {
        x = [json[altX] doubleValue];
        y = [json[altY] doubleValue];
    }
    CGSize size = UIScreen.mainScreen.bounds.size;
    if (x >= 0 && x <= 1 && y >= 0 && y <= 1) {
        x *= size.width;
        y *= size.height;
    }
    return CGPointMake(x, y);
}

#pragma mark Overlay

- (void)setButtonVisible:(BOOL)visible {
    if (!visible) {
        self.overlayWindow.hidden = YES;
        return;
    }
    if (!self.overlayWindow) {
        SBAPassthroughWindow *window = [[SBAPassthroughWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        window.windowScene = [self activeWindowScene];
        UIViewController *controller = [[UIViewController alloc] init];
        controller.view.backgroundColor = UIColor.clearColor;
        window.rootViewController = controller;
        window.windowLevel = UIWindowLevelAlert + 1;
        window.backgroundColor = UIColor.clearColor;

        UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(14, 120, 92, 42)];
        pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
        pill.layer.cornerRadius = 21;
        pill.layer.borderWidth = 1;
        pill.layer.borderColor = [UIColor colorWithRed:0.28 green:0.92 blue:0.55 alpha:0.65].CGColor;
        pill.userInteractionEnabled = YES;
        pill.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;

        UILabel *label = [[UILabel alloc] initWithFrame:pill.bounds];
        label.text = [NSString stringWithFormat:@"AI %u", SBAAgentPort];
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        label.userInteractionEnabled = NO;
        [pill addSubview:label];
        self.statusLabel = label;

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleServer)];
        [pill addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragPill:)];
        [pill addGestureRecognizer:pan];

        [controller.view addSubview:pill];
        self.overlayWindow = window;
    }
    self.overlayWindow.hidden = NO;
}

- (UIWindowScene *)activeWindowScene {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive ||
            scene.activationState == UISceneActivationStateForegroundInactive) {
            return (UIWindowScene *)scene;
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    }
    return nil;
}

/// A window created before its scene exists is never shown, so bind it as soon as a scene is active.
- (void)attachOverlayToActiveScene {
    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) return;
    if (!self.overlayWindow) {
        [self setButtonVisible:YES];
    }
    if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
    }
    self.overlayWindow.hidden = NO;
}

- (void)toggleServer {
    if (self.server.isRunning) {
        [self stop];
    } else {
        [self start];
    }
}

- (void)dragPill:(UIPanGestureRecognizer *)pan {
    UIView *pill = pan.view;
    CGPoint translation = [pan translationInView:pill.superview];
    pill.center = CGPointMake(pill.center.x + translation.x, pill.center.y + translation.y);
    [pan setTranslation:CGPointZero inView:pill.superview];
}

@end

__attribute__((constructor)) static void SBAAgentLoad(void) {
    NSLog(@"[SideBotAgent] loaded");
    dispatch_async(dispatch_get_main_queue(), ^{
        [[SBAAgent shared] start];
    });
}
