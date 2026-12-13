#import "SBAHTTPServer.h"
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

@implementation SBAHTTPServer {
    uint16_t _port;
    SBAHTTPHandler _handler;
    int _listenFD;
    BOOL _running;
    dispatch_queue_t _queue;
}

- (instancetype)initWithPort:(uint16_t)port handler:(SBAHTTPHandler)handler {
    self = [super init];
    if (self) {
        _port = port;
        _handler = [handler copy];
        _listenFD = -1;
        _queue = dispatch_queue_create("com.sidebot.agent.http", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (uint16_t)port { return _port; }
- (BOOL)isRunning { return _running; }

- (BOOL)startWithError:(NSError **)error {
    if (_running) return YES;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:@"SideBotAgent" code:errno userInfo:@{NSLocalizedDescriptionKey: @"socket() failed"}];
        return NO;
    }
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(_port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 8) != 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"SideBotAgent" code:errno
                                    userInfo:@{NSLocalizedDescriptionKey:
                                                   [NSString stringWithFormat:@"bind/listen on 127.0.0.1:%u failed (errno %d)", _port, errno]}];
        }
        close(fd);
        return NO;
    }
    _listenFD = fd;
    _running = YES;

    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        [weakSelf acceptLoop];
    });
    return YES;
}

- (void)stop {
    _running = NO;
    if (_listenFD >= 0) {
        shutdown(_listenFD, SHUT_RDWR);
        close(_listenFD);
        _listenFD = -1;
    }
}

- (void)acceptLoop {
    while (_running && _listenFD >= 0) {
        int clientFD = accept(_listenFD, NULL, NULL);
        if (clientFD < 0) {
            if (!_running) break;
            continue;
        }
        @autoreleasepool {
            [self serveClient:clientFD];
        }
        close(clientFD);
    }
}

- (void)serveClient:(int)clientFD {
    NSMutableData *request = [NSMutableData data];
    uint8_t buffer[4096];
    NSRange headerEnd = NSMakeRange(NSNotFound, 0);
    while (headerEnd.location == NSNotFound && request.length < 256 * 1024) {
        ssize_t got = recv(clientFD, buffer, sizeof(buffer), 0);
        if (got <= 0) return;
        [request appendBytes:buffer length:(NSUInteger)got];
        headerEnd = [request rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]
                                 options:0 range:NSMakeRange(0, request.length)];
    }
    if (headerEnd.location == NSNotFound) return;

    NSString *head = [[NSString alloc] initWithData:[request subdataWithRange:NSMakeRange(0, headerEnd.location)]
                                           encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) return;
    NSArray<NSString *> *requestLine = [lines.firstObject componentsSeparatedByString:@" "];
    if (requestLine.count < 2) return;
    NSString *method = requestLine[0];
    NSString *path = requestLine[1];

    NSUInteger contentLength = 0;
    for (NSString *line in lines) {
        if ([line.lowercaseString hasPrefix:@"content-length:"]) {
            contentLength = (NSUInteger)[[line substringFromIndex:15] integerValue];
        }
    }
    NSUInteger bodyStart = headerEnd.location + 4;
    NSMutableData *body = [[request subdataWithRange:NSMakeRange(bodyStart, request.length - bodyStart)] mutableCopy];
    while (contentLength > 0 && body.length < contentLength) {
        ssize_t got = recv(clientFD, buffer, sizeof(buffer), 0);
        if (got <= 0) break;
        [body appendBytes:buffer length:(NSUInteger)got];
    }

    NSString *contentType = @"application/json";
    NSData *response = nil;
    @try {
        response = _handler(method, path, body, &contentType);
    } @catch (NSException *exception) {
        response = SBAJSONResponse(@{@"ok": @NO, @"error": exception.reason ?: @"exception"}, &contentType);
    }
    if (!response) {
        response = SBAJSONResponse(@{@"ok": @NO, @"error": @"no response"}, &contentType);
    }

    NSString *header = [NSString stringWithFormat:
        @"HTTP/1.1 200 OK\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n"
         "Access-Control-Allow-Origin: *\r\nCache-Control: no-store\r\n\r\n",
        contentType ?: @"application/json", (unsigned long)response.length];
    NSMutableData *payload = [[header dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [payload appendData:response];
    send(clientFD, payload.bytes, payload.length, 0);
}

@end

NSData *SBAJSONResponse(NSDictionary *payload, NSString **contentType) {
    if (contentType) *contentType = @"application/json; charset=utf-8";
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:0 error:nil];
    return data ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
}

static NSData *SBAScreenshotOnMain(NSString *format, CGFloat scale, NSString **errorMessage) {
    UIWindow *window = nil;
    for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
        if (candidate.isKeyWindow) { window = candidate; break; }
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    if (!window) {
        if (errorMessage) *errorMessage = @"no window";
        return nil;
    }
    UIGraphicsImageRendererFormat *renderFormat = [UIGraphicsImageRendererFormat defaultFormat];
    renderFormat.scale = scale > 0 ? scale : UIScreen.mainScreen.scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds format:renderFormat];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:NO];
    }];
    if ([format.lowercaseString isEqualToString:@"jpg"] || [format.lowercaseString isEqualToString:@"jpeg"]) {
        return UIImageJPEGRepresentation(image, 0.85);
    }
    return UIImagePNGRepresentation(image);
}

NSData *SBAScreenshotData(NSString *format, CGFloat scale, NSString **errorMessage) {
    if ([NSThread isMainThread]) {
        return SBAScreenshotOnMain(format, scale, errorMessage);
    }
    __block NSData *result = nil;
    __block NSString *message = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        result = SBAScreenshotOnMain(format, scale, &message);
    });
    if (errorMessage) *errorMessage = message;
    return result;
}
