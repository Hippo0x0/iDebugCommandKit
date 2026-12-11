//
//  IDCDebugCommandServer.m
//  iDebugCommandKit
//
//  DEBUG-only loopback (127.0.0.1) newline-delimited JSON command server
//  implemented in pure Objective-C for UIKit apps.
//

#if defined(DEBUG) || defined(I_DEBUG_COMMAND_KIT)

#import "IDCDebugCommandServer.h"

#import <QuartzCore/QuartzCore.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>

NSString *const IDCDebugCommandErrorCodeKey = @"IDCDebugCommandErrorCode";

static const uint16_t kIDCDefaultPort = 47666;
static NSString *const kIDCDefaultToken = @"icmd-debug";
static const NSUInteger kIDCMaxRequestBytes = 16 * 1024 * 1024;
static const int kIDCSocketTimeoutSeconds = 10;

static NSSet<NSString *> *IDCBuiltInCommands(void) {
    static NSSet<NSString *> *commands = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        commands = [NSSet setWithArray:@[
            @"ping",
            @"viewTree",
            @"captureScreen",
            @"tap",
            @"scroll",
            @"setText",
            @"autoScroll",
        ]];
    });
    return commands;
}

#pragma mark - IDCDebugCommandContext

@implementation IDCDebugCommandContext

- (instancetype)initWithScene:(nullable UIWindowScene *)scene
                      windows:(NSArray<UIWindow *> *)windows {
    self = [super init];
    if (self) {
        _scene = scene;
        _windows = [windows copy] ?: @[];
    }
    return self;
}

@end

#pragma mark - IDCAutoScrollSession

@interface IDCAutoScrollSession : NSObject
@property (nonatomic, weak) UIScrollView *scrollView;
@property (nonatomic, strong, nullable) CADisplayLink *displayLink;
@property (nonatomic, assign) CFTimeInterval startTime;
@property (nonatomic, assign) CFTimeInterval lastTimestamp;
@property (nonatomic, assign) CFTimeInterval duration;
@property (nonatomic, assign) CGFloat speed;
@property (nonatomic, assign) NSInteger direction;
@property (nonatomic, assign) BOOL bounceBothWays;
@property (nonatomic, assign) CGFloat totalDistance;
@property (nonatomic, assign) NSUInteger frameCount;
@property (nonatomic, copy, nullable) void (^completion)(NSDictionary *result);
@end

@implementation IDCAutoScrollSession

- (void)start {
    self.startTime = CACurrentMediaTime();
    self.lastTimestamp = self.startTime;
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick:)];
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)stopAndFinish {
    [self.displayLink invalidate];
    self.displayLink = nil;
    CFTimeInterval elapsed = CACurrentMediaTime() - self.startTime;
    if (self.completion) {
        void (^cb)(NSDictionary *) = self.completion;
        self.completion = nil;
        UIScrollView *sv = self.scrollView;
        cb(@{
            @"elapsedSeconds": @(elapsed),
            @"frames": @(self.frameCount),
            @"totalDistance": @(self.totalDistance),
            @"finalOffset": @{
                @"x": @(sv ? sv.contentOffset.x : 0),
                @"y": @(sv ? sv.contentOffset.y : 0),
            },
        });
    }
}

- (void)onTick:(CADisplayLink *)link {
    (void)link;
    UIScrollView *sv = self.scrollView;
    CFTimeInterval now = CACurrentMediaTime();
    if (!sv || !sv.window || (now - self.startTime) >= self.duration) {
        [self stopAndFinish];
        return;
    }

    CFTimeInterval dt = now - self.lastTimestamp;
    if (dt <= 0 || dt > 0.25) {
        dt = 1.0 / 60.0;
    }
    self.lastTimestamp = now;
    self.frameCount += 1;

    CGFloat minY = -sv.adjustedContentInset.top;
    CGFloat maxY = MAX(minY, sv.contentSize.height - sv.bounds.size.height + sv.adjustedContentInset.bottom);
    if (maxY <= minY + 1.0) {
        [self stopAndFinish];
        return;
    }

    CGFloat step = self.speed * (CGFloat)dt * (CGFloat)self.direction;
    CGFloat nextY = sv.contentOffset.y + step;
    if (nextY >= maxY) {
        nextY = maxY;
        if (self.bounceBothWays) {
            self.direction = -1;
        }
    } else if (nextY <= minY) {
        nextY = minY;
        if (self.bounceBothWays) {
            self.direction = 1;
        }
    }

    CGFloat moved = fabs(nextY - sv.contentOffset.y);
    self.totalDistance += moved;
    [sv setContentOffset:CGPointMake(sv.contentOffset.x, nextY) animated:NO];
}

@end

#pragma mark - IDCDebugCommandServer

@interface IDCDebugCommandServer ()
@property (nonatomic, assign, readwrite) BOOL isRunning;
@property (nonatomic, assign, readwrite) uint16_t port;
@property (nonatomic, copy, readwrite) NSString *token;
@property (nonatomic, copy, nullable) IDCDebugCommandWindowFilter excludedWindow;
@property (nonatomic, assign) int listenFD;
@property (nonatomic, strong, nullable) dispatch_source_t acceptSource;
@property (nonatomic, strong) dispatch_queue_t serverQueue;
@property (nonatomic, strong) dispatch_queue_t clientQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, IDCDebugCommandHandler> *customHandlers;
@property (nonatomic, strong, nullable) IDCAutoScrollSession *activeAutoScroll;
@end

@implementation IDCDebugCommandServer

+ (instancetype)sharedServer {
    static IDCDebugCommandServer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint16_t port = kIDCDefaultPort;
        const char *envPort = getenv("IDEBUG_COMMAND_PORT");
        if (envPort) {
            int parsed = atoi(envPort);
            if (parsed > 0 && parsed < 65536) {
                port = (uint16_t)parsed;
            }
        }
        NSString *token = kIDCDefaultToken;
        const char *envToken = getenv("IDEBUG_COMMAND_TOKEN");
        if (envToken && strlen(envToken) > 0) {
            NSString *candidate = [NSString stringWithUTF8String:envToken];
            if (candidate.length > 0) {
                token = candidate;
            }
        }
        instance = [[IDCDebugCommandServer alloc] initWithPort:port token:token excludedWindow:nil];
    });
    return instance;
}

- (instancetype)initWithToken:(NSString *)token {
    return [self initWithPort:kIDCDefaultPort token:token excludedWindow:nil];
}

- (instancetype)initWithPort:(uint16_t)port
                       token:(NSString *)token
              excludedWindow:(nullable IDCDebugCommandWindowFilter)excludedWindow {
    NSParameterAssert(port > 0);
    NSParameterAssert(token.length > 0);
    self = [super init];
    if (self) {
        _port = port > 0 ? port : kIDCDefaultPort;
        _token = token.length > 0 ? [token copy] : kIDCDefaultToken;
        _excludedWindow = [excludedWindow copy];
        _listenFD = -1;
        _serverQueue = dispatch_queue_create("com.idebugcommandkit.objc.accept", DISPATCH_QUEUE_SERIAL);
        _clientQueue = dispatch_queue_create("com.idebugcommandkit.objc.client", DISPATCH_QUEUE_CONCURRENT);
        _customHandlers = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (BOOL)start {
    return [self startWithPort:self.port token:self.token];
}

- (BOOL)startWithPort:(uint16_t)port token:(NSString *)token {
    __block BOOL started = NO;
    dispatch_sync(self.serverQueue, ^{
        if (self.isRunning) {
            started = YES;
            return;
        }
        uint16_t resolvedPort = port > 0 ? port : kIDCDefaultPort;
        NSString *resolvedToken = token.length > 0 ? [token copy] : kIDCDefaultToken;

        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            NSLog(@"[iDebugCommandKit] socket() failed: %d", errno);
            return;
        }

        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_len = sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_port = htons(resolvedPort);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            NSLog(@"[iDebugCommandKit] bind(127.0.0.1:%u) failed: %d", resolvedPort, errno);
            close(fd);
            return;
        }

        if (listen(fd, SOMAXCONN) != 0) {
            NSLog(@"[iDebugCommandKit] listen() failed: %d", errno);
            close(fd);
            return;
        }

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) {
            fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        }

        self.listenFD = fd;
        self.port = resolvedPort;
        self.token = resolvedToken;
        self.isRunning = YES;

        dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.serverQueue);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(source, ^{
            [weakSelf acceptAvailableConnections];
        });
        dispatch_source_set_cancel_handler(source, ^{
            close(fd);
        });
        self.acceptSource = source;
        dispatch_resume(source);

        NSLog(@"[iDebugCommandKit] listening on 127.0.0.1:%u", self.port);
        started = YES;
    });
    return started;
}

- (void)stop {
    dispatch_async(self.serverQueue, ^{
        if (!self.isRunning) {
            return;
        }
        self.isRunning = NO;
        self.listenFD = -1;
        dispatch_source_t source = self.acceptSource;
        self.acceptSource = nil;
        if (source) {
            dispatch_source_cancel(source);
        }
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.activeAutoScroll stopAndFinish];
        self.activeAutoScroll = nil;
    });
}

- (void)registerCommand:(NSString *)name handler:(IDCDebugCommandHandler)handler {
    NSString *normalized = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!normalized.length || !handler) {
        return;
    }
    NSAssert(![IDCBuiltInCommands() containsObject:normalized],
             @"%@ is a built-in debug command and cannot be overridden.", normalized);
    if ([IDCBuiltInCommands() containsObject:normalized]) {
        return;
    }
    @synchronized(self.customHandlers) {
        self.customHandlers[normalized] = [handler copy];
    }
}

- (void)unregisterCommand:(NSString *)name {
    if (!name.length) {
        return;
    }
    @synchronized(self.customHandlers) {
        [self.customHandlers removeObjectForKey:name];
    }
}

#pragma mark - Socket Loop

- (void)acceptAvailableConnections {
    while (self.isRunning && self.listenFD >= 0) {
        int clientFD = accept(self.listenFD, NULL, NULL);
        if (clientFD >= 0) {
            int flags = fcntl(clientFD, F_GETFL, 0);
            if (flags >= 0) {
                fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK);
            }
            int yes = 1;
#ifdef SO_NOSIGPIPE
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
            struct timeval tv;
            tv.tv_sec = kIDCSocketTimeoutSeconds;
            tv.tv_usec = 0;
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

            __weak typeof(self) weakSelf = self;
            dispatch_async(self.clientQueue, ^{
                [weakSelf handleClientFD:clientFD];
            });
            continue;
        }
        if (errno == EWOULDBLOCK || errno == EAGAIN) {
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        break;
    }
}

- (void)handleClientFD:(int)clientFD {
    @autoreleasepool {
        NSMutableData *buffer = [NSMutableData data];
        uint8_t chunk[4096];
        while (buffer.length < kIDCMaxRequestBytes) {
            ssize_t n = recv(clientFD, chunk, sizeof(chunk), 0);
            if (n <= 0) {
                break;
            }
            [buffer appendBytes:chunk length:(NSUInteger)n];
            if (memchr(chunk, '\n', (size_t)n) != NULL) {
                break;
            }
        }

        NSData *lineData = buffer;
        const uint8_t *bytes = (const uint8_t *)buffer.bytes;
        for (NSUInteger i = 0; i < buffer.length; i++) {
            if (bytes[i] == '\n') {
                lineData = [buffer subdataWithRange:NSMakeRange(0, i)];
                break;
            }
        }

        NSDictionary *response = [self handleRequestData:lineData];
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:response options:0 error:nil];
        if (jsonData) {
            NSMutableData *wire = [NSMutableData dataWithData:jsonData];
            [wire appendBytes:"\n" length:1];
            const uint8_t *ptr = (const uint8_t *)wire.bytes;
            size_t remaining = wire.length;
            while (remaining > 0) {
                ssize_t sent = send(clientFD, ptr, remaining, 0);
                if (sent <= 0) {
                    break;
                }
                ptr += sent;
                remaining -= (size_t)sent;
            }
        }
        close(clientFD);
    }
}

#pragma mark - Request Routing

- (NSDictionary *)okResponseWithId:(nullable NSString *)reqId payload:(NSDictionary *)payload {
    NSMutableDictionary *resp = [NSMutableDictionary dictionaryWithDictionary:@{
        @"status": @"ok",
        @"payload": payload ?: @{},
    }];
    if (reqId) {
        resp[@"id"] = reqId;
    }
    return resp;
}

- (NSDictionary *)errorResponseWithId:(nullable NSString *)reqId code:(NSString *)code message:(NSString *)message {
    NSMutableDictionary *resp = [NSMutableDictionary dictionaryWithDictionary:@{
        @"status": @"error",
        @"error": @{
            @"code": code ?: @"error",
            @"message": message ?: @"Unknown error",
        },
    }];
    if (reqId) {
        resp[@"id"] = reqId;
    }
    return resp;
}

- (NSDictionary *)runOnMainSync:(NSDictionary *(^)(void))block {
    if ([NSThread isMainThread]) {
        return block();
    }
    __block NSDictionary *result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        result = block();
    });
    return result;
}

- (NSDictionary *)handleRequestData:(NSData *)data {
    if (data.length == 0) {
        return [self errorResponseWithId:nil code:@"empty_request" message:@"Empty request."];
    }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        return [self errorResponseWithId:nil code:@"invalid_json" message:@"Request must be a JSON object."];
    }
    NSDictionary *req = (NSDictionary *)obj;
    NSString *reqId = [req[@"id"] isKindOfClass:[NSString class]] ? req[@"id"] : nil;
    NSString *reqToken = [req[@"token"] isKindOfClass:[NSString class]] ? req[@"token"] : nil;
    if (![reqToken isEqualToString:self.token]) {
        return [self errorResponseWithId:reqId code:@"unauthorized" message:@"Invalid debug token."];
    }
    NSString *cmd = [req[@"command"] isKindOfClass:[NSString class]] ? req[@"command"] : nil;
    if (!cmd.length) {
        return [self errorResponseWithId:reqId code:@"missing_command" message:@"Missing command."];
    }
    NSDictionary *params = [req[@"params"] isKindOfClass:[NSDictionary class]] ? req[@"params"] : @{};

    if ([cmd isEqualToString:@"ping"]) {
        return [self runOnMainSync:^NSDictionary *{
            UIApplicationState st = UIApplication.sharedApplication.applicationState;
            NSString *stateStr = (st == UIApplicationStateActive) ? @"active" : (st == UIApplicationStateInactive ? @"inactive" : @"background");
            return [self okResponseWithId:reqId payload:@{
                @"bundleIdentifier": NSBundle.mainBundle.bundleIdentifier ?: @"",
                @"port": @(self.port),
                @"appState": stateStr,
                @"timestamp": @([[NSDate date] timeIntervalSince1970]),
            }];
        }];
    }
    if ([cmd isEqualToString:@"viewTree"]) {
        return [self runOnMainSync:^NSDictionary *{
            return [self handleViewTreeWithId:reqId params:params];
        }];
    }
    if ([cmd isEqualToString:@"captureScreen"]) {
        return [self runOnMainSync:^NSDictionary *{
            return [self handleCaptureScreenWithId:reqId params:params];
        }];
    }
    if ([cmd isEqualToString:@"tap"]) {
        return [self runOnMainSync:^NSDictionary *{
            return [self handleTapWithId:reqId params:params];
        }];
    }
    if ([cmd isEqualToString:@"scroll"]) {
        return [self runOnMainSync:^NSDictionary *{
            return [self handleScrollWithId:reqId params:params];
        }];
    }
    if ([cmd isEqualToString:@"setText"]) {
        return [self runOnMainSync:^NSDictionary *{
            return [self handleSetTextWithId:reqId params:params];
        }];
    }
    if ([cmd isEqualToString:@"autoScroll"]) {
        return [self handleAutoScrollWithId:reqId params:params];
    }

    IDCDebugCommandHandler custom = nil;
    @synchronized(self.customHandlers) {
        custom = self.customHandlers[cmd];
    }
    if (custom) {
        return [self runOnMainSync:^NSDictionary *{
            UIWindowScene *scene = [self activeWindowScene];
            NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:NO];
            IDCDebugCommandContext *ctx = [[IDCDebugCommandContext alloc] initWithScene:scene windows:windows];
            NSError *err = nil;
            NSDictionary *payload = custom(ctx, params, &err);
            if (err) {
                NSString *errCode = [err.userInfo[IDCDebugCommandErrorCodeKey] isKindOfClass:[NSString class]]
                    ? err.userInfo[IDCDebugCommandErrorCodeKey]
                    : @"custom_command_failed";
                return [self errorResponseWithId:reqId code:errCode message:err.localizedDescription ?: @"Custom command failed."];
            }
            return [self okResponseWithId:reqId payload:payload ?: @{}];
        }];
    }
    return [self errorResponseWithId:reqId code:@"unknown_command" message:[NSString stringWithFormat:@"Unsupported command: %@", cmd]];
}

#pragma mark - UIKit Window & View Helpers

- (nullable UIWindowScene *)activeWindowScene {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

- (NSArray<UIWindow *> *)visibleWindowsInScene:(nullable UIWindowScene *)scene
                               includeExcluded:(BOOL)includeExcluded
                                 includeHidden:(BOOL)includeHidden {
    NSMutableArray<UIWindow *> *all = [NSMutableArray array];
    if (scene) {
        [all addObjectsFromArray:scene.windows];
    } else {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                [all addObjectsFromArray:((UIWindowScene *)s).windows];
            }
        }
    }
    NSMutableArray<UIWindow *> *visible = [NSMutableArray array];
    for (UIWindow *w in all) {
        if ((!includeHidden && (w.hidden || w.alpha <= 0.01)) || CGRectIsEmpty(w.bounds)) {
            continue;
        }
        if (!includeExcluded && self.excludedWindow && self.excludedWindow(w)) {
            continue;
        }
        [visible addObject:w];
    }
    [visible sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return visible;
}

- (NSArray<UIWindow *> *)visibleWindowsInScene:(nullable UIWindowScene *)scene includeExcluded:(BOOL)includeExcluded {
    return [self visibleWindowsInScene:scene includeExcluded:includeExcluded includeHidden:NO];
}

- (NSString *)visibleTextForView:(UIView *)view {
    if ([view isKindOfClass:[UILabel class]]) {
        return ((UILabel *)view).text ?: @"";
    }
    if ([view isKindOfClass:[UIButton class]]) {
        return ((UIButton *)view).currentTitle ?: @"";
    }
    if ([view isKindOfClass:[UITextField class]]) {
        return ((UITextField *)view).text ?: @"";
    }
    if ([view isKindOfClass:[UITextView class]]) {
        return ((UITextView *)view).text ?: @"";
    }
    return @"";
}

- (NSDictionary *)rectDict:(CGRect)r {
    return @{@"x": @(r.origin.x), @"y": @(r.origin.y), @"width": @(r.size.width), @"height": @(r.size.height)};
}

- (NSDictionary *)pointDict:(CGPoint)p {
    return @{@"x": @(p.x), @"y": @(p.y)};
}

- (CGPoint)scenePointForView:(UIView *)view window:(nullable UIWindow *)window {
    if (!window) {
        return CGPointMake(CGRectGetMidX(view.frame), CGRectGetMidY(view.frame));
    }
    CGRect rect = [view convertRect:view.bounds toView:window];
    return CGPointMake(CGRectGetMinX(window.frame) + CGRectGetMidX(rect),
                       CGRectGetMinY(window.frame) + CGRectGetMidY(rect));
}

- (NSDictionary *)viewSummary:(UIView *)view window:(nullable UIWindow *)window {
    CGRect frameInWin = window ? [view convertRect:view.bounds toView:window] : view.frame;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
        @"type": NSStringFromClass(view.class) ?: @"",
        @"frame": [self rectDict:view.frame],
        @"screenFrame": [self rectDict:frameInWin],
        @"hidden": @(view.hidden),
        @"alpha": @(view.alpha),
        @"userInteractionEnabled": @(view.userInteractionEnabled),
    }];
    if (view.accessibilityIdentifier.length) d[@"identifier"] = view.accessibilityIdentifier;
    if (view.accessibilityLabel.length) d[@"label"] = view.accessibilityLabel;
    if (view.accessibilityValue.length) d[@"value"] = view.accessibilityValue;
    NSString *txt = [self visibleTextForView:view];
    if (txt.length) d[@"text"] = txt;
    if ([view isKindOfClass:[UIControl class]]) d[@"actionable"] = @YES;
    if ([view isKindOfClass:[UITextField class]] || [view isKindOfClass:[UITextView class]]) d[@"editable"] = @YES;
    return d;
}

- (NSDictionary *)serializeView:(UIView *)view
                         window:(UIWindow *)window
                      indexPath:(NSString *)indexPath
                          depth:(NSInteger)depth
                       maxDepth:(NSInteger)maxDepth
                  includeHidden:(BOOL)includeHidden {
    NSMutableDictionary *node = [[self viewSummary:view window:window] mutableCopy];
    node[@"indexPath"] = indexPath;
    NSMutableArray *children = [NSMutableArray array];
    if (depth < maxDepth) {
        NSArray<UIView *> *subviews = view.subviews;
        for (NSUInteger idx = 0; idx < subviews.count; idx++) {
            UIView *sub = subviews[idx];
            if (!includeHidden && (sub.hidden || sub.alpha <= 0.01)) {
                continue;
            }
            NSString *childPath = [NSString stringWithFormat:@"%@.%lu", indexPath, (unsigned long)idx];
            [children addObject:[self serializeView:sub window:window indexPath:childPath depth:depth + 1 maxDepth:maxDepth includeHidden:includeHidden]];
        }
    }
    node[@"children"] = children;
    return node;
}

- (nullable UIView *)findFirstResponderInView:(UIView *)view {
    if (view.isFirstResponder) {
        return view;
    }
    for (UIView *sub in view.subviews) {
        UIView *found = [self findFirstResponderInView:sub];
        if (found) return found;
    }
    return nil;
}

- (nullable UIView *)findEditableViewFrom:(nullable UIView *)view {
    if (!view) return nil;
    if ([view isKindOfClass:[UITextField class]] || [view isKindOfClass:[UITextView class]]) {
        return view;
    }
    for (UIView *sub in view.subviews) {
        UIView *found = [self findEditableViewFrom:sub];
        if (found) return found;
    }
    return nil;
}

- (nullable UIView *)findViewWithIdentifier:(NSString *)identifier inWindows:(NSArray<UIWindow *> *)windows {
    if (!identifier.length) return nil;
    for (UIWindow *w in windows.reverseObjectEnumerator) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
        while (stack.count > 0) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v.accessibilityIdentifier isEqualToString:identifier]) {
                return v;
            }
            for (UIView *sub in v.subviews) {
                [stack addObject:sub];
            }
        }
    }
    return nil;
}

- (nullable UIView *)findViewMatchingParams:(NSDictionary *)params inWindows:(NSArray<UIWindow *> *)windows {
    NSString *qText = [params[@"text"] isKindOfClass:[NSString class]] ? params[@"text"] : nil;
    NSString *qId = [params[@"identifier"] isKindOfClass:[NSString class]] ? params[@"identifier"] : nil;
    NSString *qLabel = [params[@"label"] isKindOfClass:[NSString class]] ? params[@"label"] : nil;
    NSString *qType = [params[@"type"] isKindOfClass:[NSString class]] ? params[@"type"] : nil;
    BOOL contains = [params[@"contains"] boolValue];

    if (!qText.length && !qId.length && !qLabel.length && !qType.length) {
        return nil;
    }

    BOOL (^matchStr)(NSString *, NSString *) = ^BOOL(NSString *actual, NSString *expected) {
        if (!expected.length) return YES;
        if (!actual.length) return NO;
        return contains ? [actual containsString:expected] : [actual isEqualToString:expected];
    };

    for (UIWindow *w in windows.reverseObjectEnumerator) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
        while (stack.count > 0) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (v.hidden || v.alpha <= 0.01) continue;
            CGRect frameInWin = [v convertRect:v.bounds toView:w];
            if (!CGRectIntersectsRect(w.bounds, frameInWin)) continue;
            if (matchStr([self visibleTextForView:v], qText) &&
                matchStr(v.accessibilityIdentifier, qId) &&
                matchStr(v.accessibilityLabel, qLabel) &&
                matchStr(NSStringFromClass(v.class), qType)) {
                return v;
            }
            for (UIView *sub in v.subviews) {
                [stack addObject:sub];
            }
        }
    }
    return nil;
}

- (nullable UIView *)hitViewAtParams:(NSDictionary *)params
                             inScene:(nullable UIWindowScene *)scene
                             windows:(NSArray<UIWindow *> *)windows
                       outScenePoint:(nullable CGPoint *)outScenePoint {
    if (![params[@"x"] isKindOfClass:[NSNumber class]] || ![params[@"y"] isKindOfClass:[NSNumber class]]) {
        return nil;
    }
    CGFloat scale = ([params[@"coordinateSpace"] isEqualToString:@"pixels"]) ? (scene ? scene.screen.scale : UIScreen.mainScreen.scale) : 1.0;
    CGPoint pt = CGPointMake([params[@"x"] doubleValue] / scale, [params[@"y"] doubleValue] / scale);
    if (outScenePoint) {
        *outScenePoint = pt;
    }
    for (UIWindow *w in windows.reverseObjectEnumerator) {
        CGPoint winPt = CGPointMake(pt.x - CGRectGetMinX(w.frame), pt.y - CGRectGetMinY(w.frame));
        if (!CGRectContainsPoint(w.bounds, winPt)) continue;
        UIView *hit = [w hitTest:winPt withEvent:nil];
        if (hit) return hit;
    }
    return nil;
}

- (nullable UIScrollView *)ancestorScrollViewOf:(nullable UIView *)view {
    UIView *cur = view;
    while (cur) {
        if ([cur isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)cur;
            if (sv.contentSize.height > sv.bounds.size.height + 1.0 || sv.contentSize.width > sv.bounds.size.width + 1.0) {
                return sv;
            }
        }
        cur = cur.superview;
    }
    return nil;
}

- (nullable UIScrollView *)primaryScrollViewInWindows:(NSArray<UIWindow *> *)windows direction:(NSString *)direction {
    BOOL vertical = ([direction isEqualToString:@"up"] || [direction isEqualToString:@"down"] || [direction isEqualToString:@"both"]);
    UIScrollView *best = nil;
    CGFloat bestScore = 0;

    for (UIWindow *w in windows.reverseObjectEnumerator) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
        while (stack.count > 0) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (v.hidden || v.alpha <= 0.01) continue;
            if ([v isKindOfClass:[UIScrollView class]]) {
                UIScrollView *sv = (UIScrollView *)v;
                if (!sv.scrollEnabled) continue;
                CGRect frameInWin = [sv convertRect:sv.bounds toView:w];
                CGRect visible = CGRectIntersection(frameInWin, w.bounds);
                if (!CGRectIsEmpty(visible)) {
                    CGFloat range = vertical
                        ? (sv.contentSize.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom - sv.bounds.size.height)
                        : (sv.contentSize.width + sv.adjustedContentInset.left + sv.adjustedContentInset.right - sv.bounds.size.width);
                    if (range > 1.0) {
                        CGFloat area = visible.size.width * visible.size.height;
                        CGFloat score = area + MIN(range, 3000.0) * 10.0;
                        if (score > bestScore) {
                            bestScore = score;
                            best = sv;
                        }
                    }
                }
            }
            for (UIView *sub in v.subviews) {
                [stack addObject:sub];
            }
        }
    }
    return best;
}

- (NSUInteger)triggerRegisteredActionsOnControl:(UIControl *)control {
    NSUInteger count = 0;
    UIControlEvents events[] = {
        UIControlEventTouchUpInside,
        UIControlEventPrimaryActionTriggered,
        UIControlEventValueChanged,
    };
    for (size_t i = 0; i < sizeof(events) / sizeof(events[0]); i++) {
        for (id target in control.allTargets) {
            NSArray<NSString *> *actions = [control actionsForTarget:target forControlEvent:events[i]];
            for (NSString *actionName in actions) {
                SEL sel = NSSelectorFromString(actionName);
                if (sel && [UIApplication.sharedApplication sendAction:sel to:target from:control forEvent:nil]) {
                    count += 1;
                }
            }
        }
    }
    return count;
}

#pragma mark - Built-in Commands

- (NSDictionary *)handleViewTreeWithId:(nullable NSString *)reqId params:(NSDictionary *)params {
    UIWindowScene *scene = [self activeWindowScene];
    BOOL includeHidden = [params[@"includeHidden"] boolValue];
    NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:NO includeHidden:includeHidden];
    if (windows.count == 0) {
        return [self errorResponseWithId:reqId code:@"view_tree_failed" message:@"No visible windows."];
    }
    NSInteger maxDepth = [params[@"maxDepth"] isKindOfClass:[NSNumber class]] ? [params[@"maxDepth"] integerValue] : 8;
    maxDepth = MAX(0, MIN(maxDepth, 32));

    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    CGFloat scale = scene ? scene.screen.scale : UIScreen.mainScreen.scale;

    NSMutableArray *winNodes = [NSMutableArray array];
    for (NSUInteger idx = 0; idx < windows.count; idx++) {
        UIWindow *w = windows[idx];
        NSString *path = [NSString stringWithFormat:@"%lu", (unsigned long)idx];
        [winNodes addObject:[self serializeView:w window:w indexPath:path depth:0 maxDepth:maxDepth includeHidden:includeHidden]];
    }
    return [self okResponseWithId:reqId payload:@{
        @"screen": [self rectDict:bounds],
        @"scale": @(scale),
        @"windowCount": @(winNodes.count),
        @"windows": winNodes,
    }];
}

- (NSDictionary *)handleCaptureScreenWithId:(nullable NSString *)reqId params:(NSDictionary *)params {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        return [self errorResponseWithId:reqId code:@"capture_failed" message:@"App is not active."];
    }
    UIWindowScene *scene = [self activeWindowScene];
    BOOL includeExcluded = params[@"includeExcludedWindows"]
        ? [params[@"includeExcludedWindows"] boolValue]
        : [params[@"includeDebugOverlay"] boolValue];
    NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:includeExcluded];
    if (windows.count == 0) {
        return [self errorResponseWithId:reqId code:@"capture_failed" message:@"No visible windows."];
    }
    BOOL afterUpdates = params[@"afterScreenUpdates"] ? [params[@"afterScreenUpdates"] boolValue] : YES;
    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) {
        return [self errorResponseWithId:reqId code:@"capture_failed" message:@"Invalid scene bounds."];
    }
    CGFloat scale = scene ? scene.screen.scale : UIScreen.mainScreen.scale;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:bounds.size format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor clearColor] setFill];
        [ctx fillRect:CGRectMake(0, 0, bounds.size.width, bounds.size.height)];
        for (UIWindow *w in windows) {
            CGContextSaveGState(ctx.CGContext);
            CGContextTranslateCTM(ctx.CGContext,
                                  CGRectGetMinX(w.frame) - CGRectGetMinX(bounds),
                                  CGRectGetMinY(w.frame) - CGRectGetMinY(bounds));
            [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:afterUpdates];
            CGContextRestoreGState(ctx.CGContext);
        }
    }];
    NSData *png = UIImagePNGRepresentation(img);
    if (!png) {
        return [self errorResponseWithId:reqId code:@"capture_failed" message:@"PNG encoding failed."];
    }
    return [self okResponseWithId:reqId payload:@{
        @"format": @"png",
        @"width": @(img.size.width),
        @"height": @(img.size.height),
        @"scale": @(img.scale),
        @"pngBase64": [png base64EncodedStringWithOptions:0],
    }];
}

- (NSDictionary *)handleTapWithId:(nullable NSString *)reqId params:(NSDictionary *)params {
    UIWindowScene *scene = [self activeWindowScene];
    NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:NO];
    CGPoint scenePoint = CGPointZero;
    BOOL hasCoords = ([params[@"x"] isKindOfClass:[NSNumber class]] && [params[@"y"] isKindOfClass:[NSNumber class]]);
    UIView *target = hasCoords
        ? [self hitViewAtParams:params inScene:scene windows:windows outScenePoint:&scenePoint]
        : [self findViewMatchingParams:params inWindows:windows];
    if (!target) {
        return [self errorResponseWithId:reqId code:@"tap_failed" message:@"No matching view found."];
    }
    if (!hasCoords) {
        scenePoint = [self scenePointForView:target window:target.window];
    }
    NSDictionary *ptDict = [self pointDict:scenePoint];

    UIView *cur = target;
    while (cur) {
        if ([cur isKindOfClass:[UISwitch class]] && ((UISwitch *)cur).enabled) {
            UISwitch *sw = (UISwitch *)cur;
            [sw setOn:!sw.isOn animated:NO];
            [sw sendActionsForControlEvents:UIControlEventValueChanged];
            return [self okResponseWithId:reqId payload:@{
                @"action": @"UISwitchValueChanged",
                @"on": @(sw.isOn),
                @"target": [self viewSummary:cur window:cur.window],
                @"point": ptDict,
            }];
        }
        if ([cur isKindOfClass:[UIControl class]] && ((UIControl *)cur).enabled) {
            UIControl *ctrl = (UIControl *)cur;
            NSUInteger directCount = [self triggerRegisteredActionsOnControl:ctrl];
            if (directCount > 0) {
                return [self okResponseWithId:reqId payload:@{
                    @"action": [NSString stringWithFormat:@"control.directActions(%lu)", (unsigned long)directCount],
                    @"target": [self viewSummary:ctrl window:ctrl.window],
                    @"point": ptDict,
                }];
            }
            [ctrl sendActionsForControlEvents:UIControlEventTouchDown];
            [ctrl sendActionsForControlEvents:UIControlEventTouchUpInside];
            [ctrl sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
            [ctrl sendActionsForControlEvents:UIControlEventValueChanged];
            return [self okResponseWithId:reqId payload:@{
                @"action": @"control.sendActions",
                @"target": [self viewSummary:ctrl window:ctrl.window],
                @"point": ptDict,
            }];
        }
        if ([cur isKindOfClass:[UITableView class]]) {
            UITableView *tv = (UITableView *)cur;
            CGPoint winPt = CGPointMake(scenePoint.x - CGRectGetMinX(tv.window.frame), scenePoint.y - CGRectGetMinY(tv.window.frame));
            CGPoint tvPt = tv.window ? [tv.window convertPoint:winPt toView:tv] : CGPointZero;
            NSIndexPath *ip = [tv indexPathForRowAtPoint:tvPt];
            if (ip && tv.delegate && [tv.delegate respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                [tv selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
                [tv.delegate tableView:tv didSelectRowAtIndexPath:ip];
                return [self okResponseWithId:reqId payload:@{
                    @"action": @"tableView.didSelectRow",
                    @"target": [self viewSummary:target window:target.window],
                    @"point": ptDict,
                }];
            }
        }
        if ([cur isKindOfClass:[UICollectionView class]]) {
            UICollectionView *cv = (UICollectionView *)cur;
            CGPoint winPt = CGPointMake(scenePoint.x - CGRectGetMinX(cv.window.frame), scenePoint.y - CGRectGetMinY(cv.window.frame));
            CGPoint cvPt = cv.window ? [cv.window convertPoint:winPt toView:cv] : CGPointZero;
            NSIndexPath *ip = [cv indexPathForItemAtPoint:cvPt];
            if (ip && cv.delegate && [cv.delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                [cv selectItemAtIndexPath:ip animated:NO scrollPosition:UICollectionViewScrollPositionNone];
                [cv.delegate collectionView:cv didSelectItemAtIndexPath:ip];
                return [self okResponseWithId:reqId payload:@{
                    @"action": @"collectionView.didSelectItem",
                    @"target": [self viewSummary:target window:target.window],
                    @"point": ptDict,
                }];
            }
        }
        cur = cur.superview;
    }

    UIView *editable = [self findEditableViewFrom:target];
    if (editable) {
        [editable becomeFirstResponder];
        return [self okResponseWithId:reqId payload:@{
            @"action": @"becomeFirstResponder",
            @"target": [self viewSummary:editable window:editable.window],
            @"point": ptDict,
        }];
    }
    return [self errorResponseWithId:reqId code:@"tap_failed" message:@"Matched view has no activatable UIKit control or cell ancestor."];
}

- (NSDictionary *)handleScrollWithId:(nullable NSString *)reqId params:(NSDictionary *)params {
    UIWindowScene *scene = [self activeWindowScene];
    NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:NO];
    NSString *direction = [params[@"direction"] isKindOfClass:[NSString class]] ? params[@"direction"] : @"down";
    CGFloat amount = [params[@"amount"] isKindOfClass:[NSNumber class]] ? [params[@"amount"] doubleValue] : 360.0;
    BOOL animated = [params[@"animated"] boolValue];
    CGFloat overshoot = [params[@"overshoot"] isKindOfClass:[NSNumber class]] ? MAX(0.0, [params[@"overshoot"] doubleValue]) : 0.0;
    BOOL endDragging = [params[@"endDragging"] boolValue];

    UIView *seed = [self hitViewAtParams:params inScene:scene windows:windows outScenePoint:NULL] ?: [self findViewMatchingParams:params inWindows:windows];
    UIScrollView *sv = seed ? [self ancestorScrollViewOf:seed] : [self primaryScrollViewInWindows:windows direction:direction];
    if (!sv) {
        return [self errorResponseWithId:reqId code:@"scroll_failed" message:@"No visible scrollable UIScrollView found."];
    }

    CGPoint before = sv.contentOffset;
    CGFloat minX = -sv.adjustedContentInset.left;
    CGFloat minY = -sv.adjustedContentInset.top;
    CGFloat maxX = MAX(minX, sv.contentSize.width - sv.bounds.size.width + sv.adjustedContentInset.right);
    CGFloat maxY = MAX(minY, sv.contentSize.height - sv.bounds.size.height + sv.adjustedContentInset.bottom);

    CGPoint target = before;
    if ([direction isEqualToString:@"down"]) {
        target.y += amount;
    } else if ([direction isEqualToString:@"up"]) {
        target.y -= amount;
    } else if ([direction isEqualToString:@"right"]) {
        target.x += amount;
    } else if ([direction isEqualToString:@"left"]) {
        target.x -= amount;
    } else {
        return [self errorResponseWithId:reqId code:@"scroll_failed" message:@"Unsupported direction."];
    }

    target.x = MIN(MAX(target.x, minX - overshoot), maxX + overshoot);
    target.y = MIN(MAX(target.y, minY - overshoot), maxY + overshoot);
    [sv setContentOffset:target animated:animated];
    [sv layoutIfNeeded];
    if (endDragging && sv.delegate && [sv.delegate respondsToSelector:@selector(scrollViewDidEndDragging:willDecelerate:)]) {
        [sv.delegate scrollViewDidEndDragging:sv willDecelerate:NO];
    }

    return [self okResponseWithId:reqId payload:@{
        @"target": [self viewSummary:sv window:sv.window],
        @"direction": direction,
        @"amount": @(amount),
        @"animated": @(animated),
        @"before": [self pointDict:before],
        @"after": [self pointDict:target],
        @"maximum": @{@"x": @(maxX), @"y": @(maxY)},
    }];
}

- (NSDictionary *)handleSetTextWithId:(nullable NSString *)reqId params:(NSDictionary *)params {
    NSString *text = [params[@"text"] isKindOfClass:[NSString class]] ? params[@"text"] : nil;
    if (!text.length) {
        return [self errorResponseWithId:reqId code:@"set_text_failed" message:@"Missing text."];
    }
    UIWindowScene *scene = [self activeWindowScene];
    NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:NO];
    UIView *firstResponder = nil;
    for (UIWindow *w in windows.reverseObjectEnumerator) {
        UIView *responder = [self findFirstResponderInView:w];
        if (responder) {
            firstResponder = responder;
            break;
        }
    }

    NSString *qId = [params[@"identifier"] isKindOfClass:[NSString class]] ? params[@"identifier"] : nil;
    UIView *matched = (qId.length ? [self findViewWithIdentifier:qId inWindows:windows] : nil)
        ?: [self findViewMatchingParams:params inWindows:windows];
    UIView *target = matched ?: firstResponder;
    UIView *editable = [self findEditableViewFrom:target];

    if ([editable isKindOfClass:[UITextField class]]) {
        UITextField *tf = (UITextField *)editable;
        tf.text = text;
        [tf sendActionsForControlEvents:UIControlEventEditingChanged];
        return [self okResponseWithId:reqId payload:@{
            @"target": [self viewSummary:tf window:tf.window],
            @"textLength": @(text.length),
        }];
    }
    if ([editable isKindOfClass:[UITextView class]]) {
        UITextView *tv = (UITextView *)editable;
        tv.text = text;
        [[NSNotificationCenter defaultCenter] postNotificationName:UITextViewTextDidChangeNotification object:tv];
        if (tv.delegate && [tv.delegate respondsToSelector:@selector(textViewDidChange:)]) {
            [tv.delegate textViewDidChange:tv];
        }
        return [self okResponseWithId:reqId payload:@{
            @"target": [self viewSummary:tv window:tv.window],
            @"textLength": @(text.length),
        }];
    }
    if (target && [target conformsToProtocol:@protocol(UIKeyInput)]) {
        if (!target.isFirstResponder) {
            [target becomeFirstResponder];
        }
        [(id<UIKeyInput>)target insertText:text];
        return [self okResponseWithId:reqId payload:@{
            @"target": [self viewSummary:target window:target.window],
            @"textLength": @(text.length),
            @"action": @"UIKeyInput.insertText",
        }];
    }
    return [self errorResponseWithId:reqId code:@"set_text_failed" message:@"No matching text input was found."];
}

- (NSDictionary *)handleAutoScrollWithId:(nullable NSString *)reqId params:(NSDictionary *)params {
    NSString *direction = [params[@"direction"] isKindOfClass:[NSString class]] ? params[@"direction"] : @"both";
    CFTimeInterval duration = [params[@"duration"] isKindOfClass:[NSNumber class]] ? [params[@"duration"] doubleValue] : 10.0;
    duration = MAX(0.5, MIN(duration, 60.0));
    CGFloat speed = [params[@"speed"] isKindOfClass:[NSNumber class]] ? [params[@"speed"] doubleValue] : 900.0;
    speed = MAX(50.0, MIN(speed, 5000.0));
    BOOL waitForCompletion = params[@"wait"] ? [params[@"wait"] boolValue] : NO;

    __block NSDictionary *startError = nil;
    __block NSDictionary *targetSummary = nil;
    dispatch_semaphore_t sem = waitForCompletion ? dispatch_semaphore_create(0) : nil;
    __block NSDictionary *finishedResult = nil;

    dispatch_sync(dispatch_get_main_queue(), ^{
        [self.activeAutoScroll stopAndFinish];
        self.activeAutoScroll = nil;

        UIWindowScene *scene = [self activeWindowScene];
        NSArray<UIWindow *> *windows = [self visibleWindowsInScene:scene includeExcluded:NO];
        UIView *seed = [self hitViewAtParams:params inScene:scene windows:windows outScenePoint:NULL] ?: [self findViewMatchingParams:params inWindows:windows];
        UIScrollView *sv = seed ? [self ancestorScrollViewOf:seed] : [self primaryScrollViewInWindows:windows direction:direction];
        if (!sv) {
            startError = [self errorResponseWithId:reqId code:@"auto_scroll_failed" message:@"No visible scrollable UIScrollView found."];
            if (sem) dispatch_semaphore_signal(sem);
            return;
        }
        targetSummary = [self viewSummary:sv window:sv.window];
        IDCAutoScrollSession *session = [[IDCAutoScrollSession alloc] init];
        session.scrollView = sv;
        session.duration = duration;
        session.speed = speed;
        session.direction = [direction isEqualToString:@"up"] ? -1 : 1;
        session.bounceBothWays = [direction isEqualToString:@"both"];
        __weak typeof(self) weakSelf = self;
        session.completion = ^(NSDictionary *res) {
            finishedResult = res;
            if (weakSelf.activeAutoScroll == session) {
                weakSelf.activeAutoScroll = nil;
            }
            if (sem) dispatch_semaphore_signal(sem);
        };
        self.activeAutoScroll = session;
        [session start];
    });

    if (startError) {
        return startError;
    }
    if (sem) {
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((duration + 3.0) * NSEC_PER_SEC)));
        return [self okResponseWithId:reqId payload:@{
            @"status": @"completed",
            @"target": targetSummary ?: @{},
            @"result": finishedResult ?: @{},
        }];
    }
    return [self okResponseWithId:reqId payload:@{
        @"status": @"started",
        @"direction": direction,
        @"duration": @(duration),
        @"speed": @(speed),
        @"target": targetSummary ?: @{},
    }];
}

@end

#endif
