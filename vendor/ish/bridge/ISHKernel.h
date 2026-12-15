//
//  ISHKernel.h
//  SideBot
//
//  The host side of the iSH-ARM64 kernel that runs the Alpine guest inside the app process.
//  `scripts/fetch-ish.sh` builds libish/libish_emu/libfakefs from OpenMinis/ish-arm64 and links
//  them; without those libraries the class is absent and the Swift bridge reports that honestly.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SBKernelCompletion)(NSString * _Nullable output, NSError * _Nullable error);

@interface ISHKernel : NSObject

@property (class, readonly) ISHKernel *shared;
@property (nonatomic, readonly) BOOL isBooted;

/// Mounts the fakefs root at `<rootPath>/data` (the `data/` + `meta.db` layout `fakefsify` produces).
- (int)bootWithRootPath:(NSString *)rootPath;

/// Runs `command` through `/bin/sh -c` in the guest and returns its combined stdout/stderr.
- (void)executeCommandAndWait:(NSString *)command
                      timeout:(NSTimeInterval)timeout
                   completion:(SBKernelCompletion)completion;

/// Kept for the terminal surface; an interactive console is not part of this bridge.
- (void)sendInputString:(NSString *)input;
- (void)setTerminalSize:(int)columns rows:(int)rows;

/// Exposes a host directory inside the guest (used for Documents). Returns 0 on success.
- (int)bindMountPath:(NSString *)linuxPath toHostPath:(NSString *)hostPath;

@end

NS_ASSUME_NONNULL_END
