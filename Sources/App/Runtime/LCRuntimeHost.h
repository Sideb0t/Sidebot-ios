// SideBot ↔ vendored LiveContainer runtime (vendor/LiveContainer). A small ObjC surface for Swift:
// the private UIKit/FrontBoard declarations AppSceneViewController needs stay in LCRuntimeHost.m.
@import UIKit;

NS_ASSUME_NONNULL_BEGIN

/// Process-wide setup LiveContainer's own `LiveContainerMain` would have done in a stock LC host, plus the
/// signing certificate the host injects (LC's own build reads it from an app group, which this app does not have).
@interface SideBotLCRuntime : NSObject

/// Sets LC's host globals (main bundle, defaults, URL scheme) and `LC_HOME_PATH` = `$HOME`. Idempotent.
+ (void)prepareHostWithURLScheme:(NSString *)urlScheme;
/// `checkCodeSignature` on `executablePath`: whether the kernel accepts the current signature.
+ (BOOL)checkCodeSignatureAtPath:(NSString *)executablePath;

/// The p12 the guest signer uses. `nil` clears it.
+ (void)setCertificateData:(nullable NSData *)p12Data password:(nullable NSString *)password;

/// Patches the guest's Mach-O to a dylib and signs it with the injected certificate.
/// `completion` runs on the main queue; `error` is nil on success.
+ (void)signAppAtPath:(NSString *)path force:(BOOL)force completion:(void (^)(NSString * _Nullable error))completion;

/// Team id of a p12 (ZSign), or nil when the certificate cannot be read.
+ (nullable NSString *)teamIDForCertificate:(NSData *)p12Data password:(NSString *)password;

/// Signs an unpacked .app bundle in place with ZSign and the injected certificate (the straight App Store
/// signature an install to the iPhone needs, not the dylib patch `signAppAtPath:force:` applies for LiveContainer).
+ (void)signAppBundleAtPath:(NSString *)path completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// Signs arbitrary Mach-O files (tweak .dylib / TweakLoader.dylib in Documents/Tweaks) with ZSign and the injected
/// certificate, so the guest can load them without AMFI's «different Team IDs» kill.
+ (void)signFilesAtPaths:(NSArray<NSString *> *)paths completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// Marks the guest as JIT-needing in its LCAppInfo.plist (LiveContainer then keeps the JIT-less signing path and
/// expects a debugger/JIT enabler to attach to the launched process). Persisted in the bundle.
+ (void)setJITNeeded:(BOOL)needed forAppAtPath:(NSString *)path;

/// Certificate validity through ZSign. `expiresAt` is 0 when it could not be read.
+ (void)validateCertificateWithCompletion:(void (^)(int status, NSTimeInterval expiresAt, NSString * _Nullable message))completion;

@end

/// Hosts one guest: starts it in the LiveProcess extension and shows its scene full size.
/// Callbacks run on the main queue. Exactly one of `onError` or `onExit` follows a launch.
@interface SideBotGuestHostController : UIViewController

- (instancetype)initWithFolderName:(NSString *)folderName
                          dataUUID:(NSString *)dataUUID
                           onStart:(void (^)(int pid))onStart
                      onFirstScene:(void (^)(void))onFirstScene
                           onError:(void (^)(NSString *message))onError
                            onExit:(void (^)(void))onExit NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property(nonatomic, readonly) int pid;
@property(nonatomic, readonly) BOOL isRunning;
/// SIGTERM, then SIGKILL after 3 s (LiveContainer's terminate).
- (void)terminate;
/// Immediate SIGKILL of the guest process.
- (void)killNow;

@end

NS_ASSUME_NONNULL_END
