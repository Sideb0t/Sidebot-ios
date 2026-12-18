#import "LCRuntimeHost.h"
#import "AppSceneViewController.h"
#import "LCAppInfo.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "LCUtils.h"
#include <signal.h>
#include <stdlib.h>

// Globals defined in LiveContainerShared (LCBootstrap.m). LiveContainerMain sets them in a stock LC host.
extern NSString *lcAppUrlScheme;
extern NSUserDefaults *lcUserDefaults;
extern NSBundle *lcMainBundle;

@implementation SideBotLCRuntime

+ (void)prepareHostWithURLScheme:(NSString *)urlScheme {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lcMainBundle = NSBundle.mainBundle;
        lcUserDefaults = NSUserDefaults.standardUserDefaults;
        lcAppUrlScheme = [urlScheme copy];
        // LCSharedUtils.findBundleWithBundleId resolves guests under $LC_HOME_PATH/Documents/Applications.
        setenv("LC_HOME_PATH", getenv("HOME"), 0);
    });
}

+ (BOOL)checkCodeSignatureAtPath:(NSString *)executablePath {
    return checkCodeSignature(executablePath.fileSystemRepresentation);
}

+ (void)setCertificateData:(NSData *)p12Data password:(NSString *)password {
    if (!p12Data) {
        [LCUtils setCertificateProvider:nil];
        return;
    }
    NSString *pass = password ?: @"";
    [LCUtils setCertificateProvider:^LCCertificate * _Nullable{
        return [[LCCertificate alloc] initWithP12Data:p12Data password:pass];
    }];
}

+ (void)signAppAtPath:(NSString *)path force:(BOOL)force completion:(void (^)(NSString * _Nullable))completion {
    if (![NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingPathComponent:@"Info.plist"]]) {
        completion(@"Info.plist not found in the bundle");
        return;
    }
    LCAppInfo *info = [[LCAppInfo alloc] initWithBundlePath:path];
    [info patchExecAndSignIfNeedWithCompletionHandler:^(bool success, NSString *errorInfo) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success ? nil : (errorInfo.length > 0 ? errorInfo : @"signing failed"));
        });
    } progressHandler:^(NSProgress *progress) {
        (void)progress;
    } forceSign:force];
}

+ (NSString *)teamIDForCertificate:(NSData *)p12Data password:(NSString *)password {
    return [LCUtils getCertTeamIdWithKeyData:p12Data password:password ?: @""];
}

+ (void)setJITNeeded:(BOOL)needed forAppAtPath:(NSString *)path {
    LCAppInfo *info = [[LCAppInfo alloc] initWithBundlePath:path];
    info.isJITNeeded = needed;
    [info save];
}

+ (void)validateCertificateWithCompletion:(void (^)(int, NSTimeInterval, NSString * _Nullable))completion {
    [LCUtils validateCertificateWithCompletionHandler:^(int status, NSDate *expirationDate, NSString *organizationalUnitName, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *message = error;
            if (!message.length && organizationalUnitName.length) {
                message = organizationalUnitName;
            }
            completion(status, expirationDate ? expirationDate.timeIntervalSince1970 : 0, message);
        });
    }];
}

+ (void)signAppBundleAtPath:(NSString *)path completion:(void (^)(BOOL, NSString * _Nullable))completion {
    [LCUtils signAppBundleWithZSign:[NSURL fileURLWithPath:path]
                  completionHandler:^(BOOL success, NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success, success ? nil : (error.localizedDescription.length > 0 ? error.localizedDescription : @"ZSign failed"));
        });
    }];
}

+ (void)signFilesAtPaths:(NSArray<NSString *> *)paths completion:(void (^)(BOOL, NSString * _Nullable))completion {
    NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *path in paths) {
        [urls addObject:[NSURL fileURLWithPath:path]];
    }
    [LCUtils signFilesWithZSignWithURLs:urls completionHandler:^(BOOL success, NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success, success ? nil : (error.localizedDescription.length > 0 ? error.localizedDescription : @"ZSign failed"));
        });
    }];
}

@end

@interface SideBotGuestHostController () <AppSceneViewControllerDelegate>
@property(nonatomic) NSString *folderName;
@property(nonatomic) NSString *dataUUID;
@property(nonatomic, copy) void (^onStart)(int);
@property(nonatomic, copy) void (^onFirstScene)(void);
@property(nonatomic, copy) void (^onError)(NSString *);
@property(nonatomic, copy) void (^onExit)(void);
@property(nonatomic) AppSceneViewController *sceneVC;
@property(nonatomic) BOOL didReportEnd;
@property(nonatomic) BOOL didReportFirstScene;
@end

@implementation SideBotGuestHostController

- (instancetype)initWithFolderName:(NSString *)folderName dataUUID:(NSString *)dataUUID
                           onStart:(void (^)(int))onStart
                      onFirstScene:(void (^)(void))onFirstScene
                           onError:(void (^)(NSString *))onError
                            onExit:(void (^)(void))onExit {
    self = [super initWithNibName:nil bundle:nil];
    _folderName = [folderName copy];
    _dataUUID = [dataUUID copy];
    _onStart = [onStart copy];
    _onFirstScene = [onFirstScene copy];
    _onError = [onError copy];
    _onExit = [onExit copy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    // Starts the extension request now; reports the error (and returns nil) if LiveProcess is missing.
    self.sceneVC = [[AppSceneViewController alloc] initWithBundleId:self.folderName
                                                          dataUUID:self.dataUUID
                                                             runId:nil
                                                          shotAtMs:nil
                                                        agentCheck:NO
                                                agentAccessibility:NO
                                                          delegate:self];
    if (!self.sceneVC) return;
    [self addChildViewController:self.sceneVC];
    self.sceneVC.view.frame = self.view.bounds;
    self.sceneVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.sceneVC.view];
    [self.sceneVC didMoveToParentViewController:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // AppSceneViewController drops its delegate whenever it leaves a window.
    self.sceneVC.delegate = self;
}

- (int)pid { return self.sceneVC.pid; }
- (BOOL)isRunning { return self.sceneVC.isAppRunning; }

- (void)terminate { [self.sceneVC terminate]; }

- (void)killNow {
    if (!self.sceneVC.isAppRunning) return;
    NSExtension *extension = [self.sceneVC valueForKey:@"extension"];
    [extension _kill:SIGKILL];
}

#pragma mark AppSceneViewControllerDelegate

- (void)appSceneVC:(AppSceneViewController *)vc didInitializeWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (error) {
            [vc appTerminationCleanUp];
            [self reportEnd:^{ self.onError(error.localizedDescription ?: @"Guest failed to start"); }];
        } else {
            self.onStart(vc.pid);
        }
    });
}

- (void)appSceneVCAppDidExit:(AppSceneViewController *)vc {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self reportEnd:^{ self.onExit(); }];
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    [self applySettingsFrom:vc.presenter.scene.settings.mutableCopy];
    if (!self.didReportFirstScene) {
        self.didReportFirstScene = YES;
        self.onFirstScene();
    }
}

- (void)appSceneVC:(AppSceneViewController *)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)settings
 transitionContext:(id)context lifecycleActionType:(uint32_t)actionType {
    (void)context;
    (void)actionType;
    [self applySettingsFrom:settings];
}

// Full-size scene, following the host's orientation and appearance (upstream DecoratedAppSceneViewController,
// maximized).
- (void)applySettingsFrom:(UIMutableApplicationSceneSettings *)base {
    CGSize size = self.view.bounds.size;
    [self.sceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = base.userInterfaceStyle;
        settings.interfaceOrientation = base.interfaceOrientation;
        settings.deviceOrientation = base.deviceOrientation;
        settings.foreground = YES;
        settings.frame = UIInterfaceOrientationIsLandscape(base.interfaceOrientation)
            ? CGRectMake(0, 0, size.height, size.width) : CGRectMake(0, 0, size.width, size.height);
    }];
}

- (void)reportEnd:(void (^)(void))report {
    if (self.didReportEnd) return;
    self.didReportEnd = YES;
    report();
}

@end
