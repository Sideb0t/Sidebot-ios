// SideBotAgent — a small HTTP server inside the host process (a game, usually) with screenshot, tap and swipe.
// Built as a plain arm64 iOS dylib: no CydiaSubstrate, no logos; everything starts from a constructor.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NSData * _Nullable (^SBAHTTPHandler)(NSString *method, NSString *path, NSData * _Nullable body,
                                             NSString * _Nullable * _Nullable contentType);

/// A tiny one-connection-at-a-time HTTP/1.1 server on 127.0.0.1.
@interface SBAHTTPServer : NSObject
@property(nonatomic, readonly) uint16_t port;
- (instancetype)initWithPort:(uint16_t)port handler:(SBAHTTPHandler)handler;
- (BOOL)startWithError:(NSError **)error;
- (void)stop;
@property(nonatomic, readonly, getter=isRunning) BOOL running;
@end

/// PNG/JPEG screenshot of the key window.
NSData * _Nullable SBAScreenshotData(NSString *format, CGFloat scale, NSString ** _Nullable errorMessage);
/// JSON answer, UTF-8.
NSData *SBAJSONResponse(NSDictionary *payload, NSString **contentType);

NS_ASSUME_NONNULL_END
