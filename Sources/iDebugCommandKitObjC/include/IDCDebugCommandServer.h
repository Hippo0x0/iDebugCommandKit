//
//  IDCDebugCommandServer.h
//  iDebugCommandKit
//
//  DEBUG-only loopback (127.0.0.1) newline-delimited JSON command server
//  implemented in pure Objective-C for UIKit apps.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#if defined(DEBUG) || defined(I_DEBUG_COMMAND_KIT)

NS_ASSUME_NONNULL_BEGIN

/// Optional userInfo key on custom command NSErrors to customize the wire error `code`.
extern NSString *const IDCDebugCommandErrorCodeKey;

/// Snapshot of active UIKit window context passed to app-defined command handlers on the main thread.
@interface IDCDebugCommandContext : NSObject

@property (nonatomic, strong, readonly, nullable) UIWindowScene *scene;
@property (nonatomic, copy, readonly) NSArray<UIWindow *> *windows;

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithScene:(nullable UIWindowScene *)scene
                      windows:(NSArray<UIWindow *> *)windows NS_DESIGNATED_INITIALIZER;

@end

/// Return YES to omit a window (such as a debug overlay) from normal inspection and screenshots.
typedef BOOL (^IDCDebugCommandWindowFilter)(UIWindow *window);

/// Executed on the main thread for an app-defined debug command.
/// Return a JSON-serializable payload dictionary on success, or return nil and set `*error` on failure.
typedef NSDictionary<NSString *, id> * _Nullable (^IDCDebugCommandHandler)(
    IDCDebugCommandContext *context,
    NSDictionary<NSString *, id> *params,
    NSError * _Nullable __autoreleasing *error
);

/// Pure Objective-C loopback TCP command server wire-compatible with `tools/debug-command`.
///
/// Built-in commands:
/// - `ping`
/// - `viewTree`
/// - `captureScreen`
/// - `tap`
/// - `scroll` (supports optional `overshoot` and `endDragging`)
/// - `setText`
/// - `autoScroll` (smooth CADisplayLink-driven scroll for repeatable benchmarks)
@interface IDCDebugCommandServer : NSObject

@property (nonatomic, assign, readonly) BOOL isRunning;
@property (nonatomic, assign, readonly) uint16_t port;
@property (nonatomic, copy, readonly) NSString *token;

/// Convenience shared instance (defaults to port 47666 / token "icmd-debug",
/// overridable via IDEBUG_COMMAND_PORT and IDEBUG_COMMAND_TOKEN environment variables).
+ (instancetype)sharedServer;

/// Creates a server bound to 127.0.0.1:`port` requiring `token` on every request.
- (instancetype)initWithPort:(uint16_t)port
                       token:(NSString *)token
              excludedWindow:(nullable IDCDebugCommandWindowFilter)excludedWindow NS_DESIGNATED_INITIALIZER;

/// Convenience initializer using the default port (47666) and no window filter.
- (instancetype)initWithToken:(NSString *)token;

- (instancetype)init NS_UNAVAILABLE;

/// Starts listening on 127.0.0.1 using the configured port and token. Repeated calls are safe.
- (BOOL)start;

/// Starts listening on 127.0.0.1 with an explicit port and token.
- (BOOL)startWithPort:(uint16_t)port token:(NSString *)token;

/// Stops the loopback listener and cancels any active `autoScroll` session.
- (void)stop;

/// Registers an app-defined command executed on the main thread.
/// Built-in command names cannot be overridden.
- (void)registerCommand:(NSString *)name handler:(IDCDebugCommandHandler)handler;

/// Removes a previously registered app-defined command.
- (void)unregisterCommand:(NSString *)name;

@end

NS_ASSUME_NONNULL_END

#endif
