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

/// One recorded tap: where, and how long after the previous one it came.
@interface SBAAutoStep : NSObject
@property(nonatomic) CGPoint point;
@property(nonatomic) NSTimeInterval delay;
- (NSDictionary *)json;
@end

@implementation SBAAutoStep
- (NSDictionary *)json {
    return @{@"x": @(self.point.x), @"y": @(self.point.y), @"delay": @(self.delay)};
}
@end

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
// The floating menu (opened by tapping the pill) and the autoclick recorder it drives.
@property(nonatomic) UIView *pill;
@property(nonatomic) UIView *menu;
@property(nonatomic) UIView *recordCatcher;
@property(nonatomic) NSMutableArray<SBAAutoStep *> *steps;
@property(nonatomic) NSMutableArray<UILabel *> *markers;
@property(nonatomic) NSMutableArray<UIButton *> *buttons;
@property(nonatomic) UILabel *countLabel;
@property(nonatomic) UISwitch *loopSwitch;
@property(nonatomic) UISwitch *serverSwitch;
@property(nonatomic) UIButton *playButton;
@property(nonatomic) BOOL recording;
@property(nonatomic) BOOL playing;
@property(nonatomic) BOOL paused;
@property(nonatomic) BOOL looping;
@property(nonatomic) NSUInteger playIndex;
@property(nonatomic) NSUInteger playGeneration;
@property(nonatomic, strong) NSDate *lastTapAt;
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
                                 @"autoclick": [self autoclickSnapshot],
                                 @"endpoints": @[@"GET /screenshot", @"POST /tap", @"POST /swipe",
                                                 @"GET|POST /autoclick", @"POST /button"]},
                               contentType);
    }
    if ([routePath isEqualToString:@"/autoclick"]) {
        if ([method isEqualToString:@"POST"]) {
            NSDictionary *json = [self jsonFromBody:body];
            // The recorder lives on the main thread; this handler runs on the HTTP queue.
            dispatch_sync(dispatch_get_main_queue(), ^{
                if (json[@"record"]) {
                    if ([json[@"record"] boolValue]) [self startRecording]; else [self stopRecording];
                }
                if (json[@"loop"]) {
                    self.looping = [json[@"loop"] boolValue];
                    [self refreshMenuState];
                }
                if (json[@"play"]) {
                    if ([json[@"play"] boolValue]) [self startPlayback]; else [self stopPlayback];
                }
                if (json[@"clear"] && [json[@"clear"] boolValue]) [self clearSteps];
                if (json[@"stop"] && [json[@"stop"] boolValue]) [self stopAll];
            });
        }
        __block NSDictionary *snapshot = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{ snapshot = [self autoclickSnapshot]; });
        return SBAJSONResponse(snapshot, contentType);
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
        self.pill = pill;

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleMenu)];
        [pill addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragPill:)];
        [pill addGestureRecognizer:pan];
        // Long press still starts/stops the AI server directly, without opening the menu.
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        hold.minimumPressDuration = 0.55;
        [pill addGestureRecognizer:hold];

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
    [self refreshMenuState];
}

#pragma mark - Floating menu: autoclicker and the AI server

- (void)dragPill:(UIPanGestureRecognizer *)pan {
    UIView *pill = pan.view;
    CGPoint translation = [pan translationInView:pill.superview];
    pill.center = CGPointMake(pill.center.x + translation.x, pill.center.y + translation.y);
    [pan setTranslation:CGPointZero inView:pill.superview];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) [self toggleServer];
}

- (void)toggleMenu {
    if (!self.menu) [self buildMenu];
    BOOL show = self.menu.hidden;
    self.menu.hidden = !show;
    if (show) [self refreshMenuState];
}

- (UIButton *)menuButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    button.layer.cornerRadius = 9;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UILabel *)menuLabel:(NSString *)text frame:(CGRect)frame size:(CGFloat)size weight:(UIFontWeight)weight {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.text = text;
    label.textColor = [UIColor colorWithWhite:1 alpha:0.85];
    label.font = [UIFont systemFontOfSize:size weight:weight];
    return label;
}

/// The compact panel the pill opens: the autoclick recorder on top, the AI server underneath.
- (void)buildMenu {
    UIView *host = self.overlayWindow.rootViewController.view;
    CGFloat width = 238;
    CGFloat x = 14;
    CGFloat y = self.pill ? CGRectGetMaxY(self.pill.frame) + 8 : 170;
    UIView *menu = [[UIView alloc] initWithFrame:CGRectMake(x, y, width, 252)];
    menu.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
    menu.layer.cornerRadius = 16;
    menu.layer.borderWidth = 1;
    menu.layer.borderColor = [UIColor colorWithRed:0.28 green:0.92 blue:0.55 alpha:0.45].CGColor;
    menu.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    menu.userInteractionEnabled = YES;

    [menu addSubview:[self menuLabel:@"Автоклікер" frame:CGRectMake(12, 10, 150, 17) size:13 weight:UIFontWeightSemibold]];
    self.countLabel = [self menuLabel:@"Кроків: 0" frame:CGRectMake(12, 28, width - 24, 14) size:11 weight:UIFontWeightRegular];
    self.countLabel.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    [menu addSubview:self.countLabel];

    CGFloat buttonY = 50, buttonH = 32, gap = 6;
    CGFloat buttonW = (width - 24 - gap * 2) / 3.0;
    UIButton *record = [self menuButton:@"Запис" action:@selector(startRecording)];
    record.frame = CGRectMake(12, buttonY, buttonW, buttonH);
    [record setTitleColor:[UIColor colorWithRed:1 green:0.42 blue:0.42 alpha:1] forState:UIControlStateNormal];
    UIButton *stop = [self menuButton:@"Стоп" action:@selector(stopAll)];
    stop.frame = CGRectMake(12 + buttonW + gap, buttonY, buttonW, buttonH);
    self.playButton = [self menuButton:@"Старт" action:@selector(togglePlay)];
    self.playButton.frame = CGRectMake(12 + (buttonW + gap) * 2, buttonY, buttonW, buttonH);
    self.playButton.backgroundColor = [UIColor colorWithRed:0.24 green:0.86 blue:1.00 alpha:0.20];
    [self.playButton setTitleColor:[UIColor colorWithRed:0.24 green:0.86 blue:1.00 alpha:1] forState:UIControlStateNormal];
    for (UIButton *button in @[record, stop, self.playButton]) [menu addSubview:button];

    UILabel *loopLabel = [self menuLabel:@"Цикл" frame:CGRectMake(12, 94, 120, 30) size:12 weight:UIFontWeightMedium];
    [menu addSubview:loopLabel];
    self.loopSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(width - 12 - 51, 92, 51, 31)];
    self.loopSwitch.transform = CGAffineTransformMakeScale(0.85, 0.85);
    self.loopSwitch.onTintColor = [UIColor colorWithRed:0.24 green:0.86 blue:1.00 alpha:1];
    [self.loopSwitch addTarget:self action:@selector(loopChanged) forControlEvents:UIControlEventValueChanged];
    [menu addSubview:self.loopSwitch];

    UIButton *clear = [self menuButton:@"Очистити кроки" action:@selector(clearSteps)];
    clear.frame = CGRectMake(12, 128, width - 24, 30);
    [clear setTitleColor:[UIColor colorWithWhite:1 alpha:0.7] forState:UIControlStateNormal];
    [menu addSubview:clear];

    UIView *separator = [[UIView alloc] initWithFrame:CGRectMake(12, 168, width - 24, 1)];
    separator.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    [menu addSubview:separator];

    UILabel *serverLabel = [self menuLabel:[NSString stringWithFormat:@"AI-сервер :%u", SBAAgentPort]
                                     frame:CGRectMake(12, 178, 140, 30) size:12 weight:UIFontWeightMedium];
    [menu addSubview:serverLabel];
    self.serverSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(width - 12 - 51, 176, 51, 31)];
    self.serverSwitch.transform = CGAffineTransformMakeScale(0.85, 0.85);
    self.serverSwitch.onTintColor = [UIColor colorWithRed:0.28 green:0.92 blue:0.55 alpha:1];
    self.serverSwitch.on = self.server.isRunning;
    [self.serverSwitch addTarget:self action:@selector(serverSwitchChanged) forControlEvents:UIControlEventValueChanged];
    [menu addSubview:self.serverSwitch];

    UIButton *panel = [self menuButton:@"Панель AI" action:@selector(openAgentPanel)];
    panel.frame = CGRectMake(12, 212, width - 24, 28);
    [panel setTitleColor:[UIColor colorWithRed:0.24 green:0.86 blue:1.00 alpha:1] forState:UIControlStateNormal];
    panel.backgroundColor = [UIColor colorWithRed:0.24 green:0.86 blue:1.00 alpha:0.16];
    [menu addSubview:panel];

    menu.frame = CGRectMake(x, y, width, 252);
    menu.hidden = YES;
    [host addSubview:menu];
    self.menu = menu;
    [self refreshMenuState];
}

- (void)refreshMenuState {
    if (!self.menu) return;
    NSUInteger count = self.steps.count;
    self.countLabel.text = self.recording
        ? [NSString stringWithFormat:@"● запис · кроків: %lu", (unsigned long)count]
        : [NSString stringWithFormat:@"кроків: %lu · цикл %@", (unsigned long)count, self.looping ? @"ON" : @"OFF"];
    self.countLabel.textColor = self.recording
        ? [UIColor colorWithRed:1 green:0.42 blue:0.42 alpha:1]
        : [UIColor colorWithWhite:1 alpha:0.55];
    [self.playButton setTitle:self.playing ? (self.paused ? @"Далі" : @"Пауза") : @"Старт" forState:UIControlStateNormal];
    self.loopSwitch.on = self.looping;
    if (self.serverSwitch) self.serverSwitch.on = self.server.isRunning;
    self.pill.layer.borderColor = self.recording
        ? [UIColor colorWithRed:1 green:0.35 blue:0.35 alpha:0.9].CGColor
        : [UIColor colorWithRed:0.28 green:0.92 blue:0.55 alpha:0.65].CGColor;
}

- (NSMutableArray<SBAAutoStep *> *)stepStore {
    if (!_steps) _steps = [NSMutableArray array];
    return _steps;
}

#pragma mark Recording

- (void)startRecording {
    if (self.recording) return;
    [self stopPlayback];
    self.recording = YES;
    self.lastTapAt = [NSDate date];
    UIView *host = self.overlayWindow.rootViewController.view;
    UIView *catcher = [[UIView alloc] initWithFrame:host.bounds];
    catcher.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    catcher.backgroundColor = UIColor.clearColor;
    catcher.userInteractionEnabled = YES;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(handleRecordTap:)];
    [catcher addGestureRecognizer:tap];
    // Behind the pill and the menu, in front of the app: the tap is recorded and does not reach the app below.
    [host insertSubview:catcher atIndex:0];
    self.recordCatcher = catcher;
    [self refreshMenuState];
}

- (void)stopRecording {
    if (!self.recording) return;
    self.recording = NO;
    [self.recordCatcher removeFromSuperview];
    self.recordCatcher = nil;
    [self refreshMenuState];
}

- (void)handleRecordTap:(UITapGestureRecognizer *)tap {
    if (!self.recording) return;
    CGPoint point = [tap locationInView:self.overlayWindow.rootViewController.view];
    NSDate *now = [NSDate date];
    NSTimeInterval delay = self.steps.count == 0 ? 0.35 : MIN(MAX([now timeIntervalSinceDate:self.lastTapAt], 0.05), 600);
    self.lastTapAt = now;
    SBAAutoStep *step = [[SBAAutoStep alloc] init];
    step.point = point;
    step.delay = delay;
    [[self stepStore] addObject:step];
    [self addMarkerAt:point index:self.steps.count];
    [self refreshMenuState];
}

- (void)addMarkerAt:(CGPoint)point index:(NSUInteger)index {
    UIView *host = self.overlayWindow.rootViewController.view;
    UILabel *marker = [[UILabel alloc] initWithFrame:CGRectMake(point.x - 11, point.y - 11, 22, 22)];
    marker.text = [NSString stringWithFormat:@"%lu", (unsigned long)index];
    marker.textColor = UIColor.whiteColor;
    marker.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
    marker.textAlignment = NSTextAlignmentCenter;
    marker.backgroundColor = [UIColor colorWithRed:0.24 green:0.86 blue:1.00 alpha:0.75];
    marker.layer.cornerRadius = 11;
    marker.clipsToBounds = YES;
    marker.userInteractionEnabled = NO;
    [host addSubview:marker];
    if (!_markers) _markers = [NSMutableArray array];
    [self.markers addObject:marker];
}

#pragma mark Playback

- (void)togglePlay {
    if (self.playing && !self.paused) {
        self.paused = YES;
        [self refreshMenuState];
        return;
    }
    if (self.playing && self.paused) {
        self.paused = NO;
        [self refreshMenuState];
        [self scheduleNextStep];
        return;
    }
    [self startPlayback];
}

- (void)startPlayback {
    [self stopRecording];
    if (self.steps.count == 0) {
        self.countLabel.text = @"спочатку запишіть кроки";
        return;
    }
    self.playing = YES;
    self.paused = NO;
    self.playIndex = 0;
    self.playGeneration++;
    [self refreshMenuState];
    [self scheduleNextStep];
}

- (void)scheduleNextStep {
    if (!self.playing || self.paused) return;
    NSUInteger count = self.steps.count;
    if (count == 0) { self.playing = NO; [self refreshMenuState]; return; }
    if (self.playIndex >= count) {
        if (self.looping) {
            self.playIndex = 0;
        } else {
            self.playing = NO;
            [self refreshMenuState];
            return;
        }
    }
    SBAAutoStep *step = self.steps[self.playIndex];
    self.playIndex++;
    NSTimeInterval delay = MAX(step.delay, 0.02);
    NSUInteger generation = self.playGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.playing || strongSelf.paused) return;
        if (generation != strongSelf.playGeneration) return;
        SBATap(step.point, ^(BOOL ok, NSString *error) {
            (void)ok; (void)error;
        });
        [strongSelf scheduleNextStep];
    });
}

- (void)stopPlayback {
    self.playing = NO;
    self.paused = NO;
    self.playIndex = 0;
    self.playGeneration++;
    [self refreshMenuState];
}

- (void)stopAll {
    [self stopRecording];
    [self stopPlayback];
}

- (void)clearSteps {
    [self stopAll];
    [[self stepStore] removeAllObjects];
    for (UILabel *marker in self.markers) [marker removeFromSuperview];
    [self.markers removeAllObjects];
    [self refreshMenuState];
}

- (void)loopChanged {
    self.looping = self.loopSwitch.isOn;
    [self refreshMenuState];
}

- (void)serverSwitchChanged {
    if (self.serverSwitch.isOn == self.server.isRunning) return;
    [self toggleServer];
}

/// `sidebot://agent` — the AI panel of the host app (`agent.html`).
- (void)openAgentPanel {
    NSURL *url = [NSURL URLWithString:@"sidebot://agent"];
    if (!url) return;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (NSDictionary *)autoclickSnapshot {
    NSMutableArray *list = [NSMutableArray array];
    for (SBAAutoStep *step in self.steps) [list addObject:[step json]];
    return @{@"ok": @YES,
             @"recording": @(self.recording),
             @"playing": @(self.playing),
             @"paused": @(self.paused),
             @"loop": @(self.looping),
             @"count": @(self.steps.count),
             @"steps": list};
}

@end

__attribute__((constructor)) static void SBAAgentLoad(void) {
    NSLog(@"[SideBotAgent] loaded");
    dispatch_async(dispatch_get_main_queue(), ^{
        [[SBAAgent shared] start];
    });
}
