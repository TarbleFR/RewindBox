// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#import "AzaharMetalJitSession.h"
#import "AzaharMetalJitArena.h"

#import <Security/Security.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <objc/message.h>
#import <poll.h>
#import <stdio.h>
#import <sys/socket.h>
#import <sys/sysctl.h>
#import <sys/types.h>
#import <unistd.h>

static NSString *const kAzMetalJitRequestType = @"com.neogamelab.neostation.libretro-jit-request";
static NSString *const kAzMetalJitHelperMarker = @"NeoStationLibretroJITHelper";
static const NSTimeInterval kAzMetalConnectTimeout = 30.0;
static const NSTimeInterval kAzMetalAttachTimeout = 600.0;
static const NSTimeInterval kAzMetalCompleteTimeout = 120.0;

extern void *SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(void *task, CFStringRef entitlement,
                                                CFErrorRef *error);
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

BOOL AzaharMetalJitHostHasGetTaskAllow(void) {
    void *task = SecTaskCreateFromSelf(NULL);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("get-task-allow"), NULL);
    BOOL allowed = (value == kCFBooleanTrue);
    if (value) CFRelease(value);
    CFRelease(task);
    return allowed;
}

BOOL AzaharMetalJitHostIsDebugged(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) return NO;
    return (flags & CS_DEBUGGED) != 0;
}

BOOL AzaharMetalJitHostHasLiveDebugger(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size == sizeof(info) &&
           (info.kp_proc.p_flag & P_TRACED) != 0;
}

BOOL AzaharMetalJitRequiresCoreHandshake(void) {
    if (@available(iOS 26.0, *)) return YES;
    return NO;
}

NSString *_Nullable AzaharMetalJitFindHelperBundleIdentifier(void) {
    NSURL *plugins = NSBundle.mainBundle.builtInPlugInsURL;
    if (!plugins) return nil;
    NSArray<NSURL *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtURL:plugins
                                                            includingPropertiesForKeys:nil
                                                                               options:0
                                                                                 error:nil];
    for (NSURL *entry in entries) {
        if (![entry.pathExtension.lowercaseString isEqualToString:@"appex"]) continue;
        NSBundle *bundle = [NSBundle bundleWithURL:entry];
        NSDictionary *ext = [bundle objectForInfoDictionaryKey:@"NSExtension"];
        NSString *point =
            [ext isKindOfClass:NSDictionary.class] ? ext[@"NSExtensionPointIdentifier"] : nil;
        NSString *marker = [bundle objectForInfoDictionaryKey:kAzMetalJitHelperMarker];
        if ([point isEqualToString:@"com.apple.share-services"] &&
            [marker isEqualToString:@"1"] && bundle.bundleIdentifier.length > 0) {
            return bundle.bundleIdentifier;
        }
    }
    return nil;
}

static NSError *AzMetalJitError(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:@"RewindBoxAzaharMetalJIT"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey : msg}];
}

@interface AzaharMetalJitSession ()
@property(nonatomic, strong, nullable) id extensionObject;
@property(nonatomic, strong, nullable) id requestIdentifier;
@end

@implementation AzaharMetalJitSession {
    int _listener;
    int _client;
    uint16_t _port;
    uint32_t _probeNonce;
    NSString *_token;
    NSCondition *_condition;
    BOOL _connected;
    BOOL _attached;
    BOOL _finished;
    BOOL _success;
    BOOL _closed;
    NSString *_finalMessage;
    dispatch_queue_t _readerQueue;
}

- (nullable instancetype)initWithError:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    _client = -1;
    _listener = socket(AF_INET, SOCK_STREAM, 0);
    if (_listener < 0) {
        if (error) *error = AzMetalJitError(3101, @"Failed to create JIT helper socket.");
        return nil;
    }
    int reuse = 1;
    setsockopt(_listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(_listener, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(_listener, 1) != 0) {
        close(_listener);
        _listener = -1;
        if (error) *error = AzMetalJitError(3102, @"Failed to bind JIT helper socket.");
        return nil;
    }
    socklen_t len = sizeof(addr);
    if (getsockname(_listener, (struct sockaddr *)&addr, &len) != 0) {
        close(_listener);
        _listener = -1;
        if (error) *error = AzMetalJitError(3103, @"Failed to inspect JIT helper socket port.");
        return nil;
    }
    _port = ntohs(addr.sin_port);
    _probeNonce = arc4random_uniform(0x7FFFFFFEu) + 1u;
    _token = [NSUUID UUID].UUIDString;
    _requiresCoreHandshake = AzaharMetalJitRequiresCoreHandshake();
    _condition = [[NSCondition alloc] init];
    _finalMessage = @"";
    _readerQueue = dispatch_queue_create("com.neogamelab.neostation.azahar_metal.jit.reader",
                                         DISPATCH_QUEUE_SERIAL);
    return self;
}

- (uint16_t)port {
    return _port;
}
- (uint32_t)probeNonce {
    return _probeNonce;
}
- (BOOL)connected {
    [_condition lock];
    BOOL v = _connected;
    [_condition unlock];
    return v;
}
- (BOOL)attached {
    [_condition lock];
    BOOL v = _attached;
    [_condition unlock];
    return v;
}
- (BOOL)finished {
    [_condition lock];
    BOOL v = _finished;
    [_condition unlock];
    return v;
}
- (BOOL)success {
    [_condition lock];
    BOOL v = _success;
    [_condition unlock];
    return v;
}
- (NSString *)finalMessage {
    [_condition lock];
    NSString *m = [_finalMessage copy];
    [_condition unlock];
    return m ?: @"";
}

- (void)markFinished:(BOOL)success message:(NSString *)message {
    [_condition lock];
    if (!_finished) {
        _finished = YES;
        _success = success;
        _finalMessage = message ?: @"";
        [_condition broadcast];
    }
    [_condition unlock];
}

- (void)cancelExtensionRequest {
    id ext = self.extensionObject;
    id req = self.requestIdentifier;
    if (!ext || !req) return;
    SEL cancelSel = NSSelectorFromString(@"cancelExtensionRequestWithIdentifier:");
    if ([ext respondsToSelector:cancelSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(ext, cancelSel, req);
    }
}

- (void)startAcceptLoop {
    __weak typeof(self) weakSelf = self;
    dispatch_async(_readerQueue, ^{
        AzaharMetalJitSession *strongSelf = weakSelf;
        if (!strongSelf) return;

        struct pollfd pfd = {0};
        pfd.fd = strongSelf->_listener;
        pfd.events = POLLIN;
        int ready = poll(&pfd, 1, (int)(kAzMetalConnectTimeout * 1000.0));
        if (ready <= 0) {
            [strongSelf markFinished:NO message:@"JIT helper timed out connecting."];
            return;
        }
        int client = accept(strongSelf->_listener, NULL, NULL);
        if (client < 0) {
            [strongSelf markFinished:NO message:@"JIT helper accept failed."];
            return;
        }
        [strongSelf->_condition lock];
        strongSelf->_client = client;
        [strongSelf->_condition unlock];

        FILE *stream = fdopen(client, "r");
        if (!stream) {
            [strongSelf->_condition lock];
            strongSelf->_client = -1;
            [strongSelf->_condition unlock];
            close(client);
            [strongSelf markFinished:NO message:@"JIT helper stream open failed."];
            return;
        }
        char buffer[8192];
        while (fgets(buffer, sizeof(buffer), stream) != NULL) {
            @autoreleasepool {
                NSData *lineData = [NSData dataWithBytes:buffer length:strlen(buffer)];
                NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:lineData
                                                                        options:0
                                                                          error:nil];
                if (![payload isKindOfClass:NSDictionary.class]) continue;
                NSString *tok = payload[@"token"];
                if (![tok isKindOfClass:NSString.class] || ![tok isEqualToString:strongSelf->_token]) {
                    continue;
                }
                NSString *event = payload[@"event"];
                NSString *message =
                    [payload[@"message"] isKindOfClass:NSString.class] ? payload[@"message"] : @"";
                [strongSelf->_condition lock];
                if ([event isEqualToString:@"helper_connected"] ||
                    [event isEqualToString:@"connected"]) {
                    strongSelf->_connected = YES;
                } else if (([event isEqualToString:@"pid_attached"] ||
                            [event isEqualToString:@"attached"]) &&
                           strongSelf->_connected) {
                    NSNumber *targetPID =
                        [payload[@"targetPID"] isKindOfClass:NSNumber.class]
                            ? payload[@"targetPID"]
                            : ([payload[@"pid"] isKindOfClass:NSNumber.class] ? payload[@"pid"]
                                                                              : nil);
                    if (!targetPID || [targetPID isEqualToNumber:@(getpid())]) {
                        strongSelf->_attached = YES;
                    }
                } else if ([event isEqualToString:@"complete"]) {
                    strongSelf->_finished = YES;
                    strongSelf->_success = [payload[@"success"] boolValue];
                    strongSelf->_finalMessage = message ?: @"";
                }
                [strongSelf->_condition broadcast];
                [strongSelf->_condition unlock];
            }
            if (strongSelf.finished) break;
        }
        [strongSelf->_condition lock];
        strongSelf->_client = -1;
        [strongSelf->_condition unlock];
        fclose(stream);
        if (!strongSelf.finished) {
            [strongSelf markFinished:NO
                             message:@"JIT helper disconnected before completing transaction."];
        }
    });
}

- (BOOL)waitForPredicate:(BOOL (^)(void))predicate timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [_condition lock];
    while (!predicate()) {
        if (![_condition waitUntilDate:deadline]) break;
    }
    BOOL ok = predicate();
    [_condition unlock];
    return ok;
}

- (BOOL)isClosed {
    [_condition lock];
    BOOL v = _closed;
    [_condition unlock];
    return v;
}

- (BOOL)waitUntilConnected:(NSTimeInterval)timeout {
    [self waitForPredicate:^BOOL {
        return self->_connected || self->_finished || self->_closed;
    }
                   timeout:timeout];
    return self.connected && ![self isClosed];
}

- (BOOL)waitUntilAttached:(NSTimeInterval)timeout {
    [self waitForPredicate:^BOOL {
        return self->_attached || self->_finished || self->_closed;
    }
                   timeout:timeout];
    return (self.attached && ![self isClosed] && !self.finished) ||
           (!self.requiresCoreHandshake && self.connected && self.finished && self.success);
}

- (BOOL)waitUntilFinished:(NSTimeInterval)timeout {
    return [self waitForPredicate:^BOOL {
        return self->_finished || self->_closed;
    }
                          timeout:timeout];
}

- (BOOL)launchHelperWithPairingData:(NSData *)pairingData error:(NSError **)error {
    NSString *helperId = AzaharMetalJitFindHelperBundleIdentifier();
    if (helperId.length == 0) {
        if (error) *error = AzMetalJitError(3201, @"Embedded JIT helper extension is missing.");
        return NO;
    }
    NSDictionary *req = @{
        @"protocolVersion" : @1,
        @"probeNonce" : @(self.probeNonce),
        @"targetPID" : @(getpid()),
        @"port" : @(self.port),
        @"token" : _token,
        @"pairingData" : [pairingData base64EncodedStringWithOptions:0],
        @"requiresCoreHandshake" : @(self.requiresCoreHandshake),
    };
    NSData *reqData = [NSJSONSerialization dataWithJSONObject:req options:0 error:error];
    if (!reqData) return NO;
    NSItemProvider *provider = [[NSItemProvider alloc] initWithItem:reqData
                                                     typeIdentifier:kAzMetalJitRequestType];
    NSExtensionItem *item = [NSExtensionItem new];
    item.attachments = @[ provider ];

    Class extClass = NSClassFromString(@"NSExtension");
    SEL createSel = NSSelectorFromString(@"extensionWithIdentifier:error:");
    SEL beginSel = NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:");
    if (!extClass || ![extClass respondsToSelector:createSel]) {
        if (error) *error = AzMetalJitError(3202, @"Cannot open NSExtension for JIT helper.");
        return NO;
    }
    id extObj =
        ((id (*)(id, SEL, NSString *, NSError **))objc_msgSend)(extClass, createSel, helperId, error);
    if (!extObj || ![extObj respondsToSelector:beginSel]) {
        if (error && !*error) *error = AzMetalJitError(3203, @"Failed to open JIT helper.");
        return NO;
    }
    self.extensionObject = extObj;
    AzaharMetalJitSession *strongSession = self;
    void (^completion)(id) = ^(id reqId) {
        strongSession.requestIdentifier = reqId;
        if (strongSession->_closed) [strongSession cancelExtensionRequest];
    };
    ((void (*)(id, SEL, NSArray *, id))objc_msgSend)(extObj, beginSel, @[ item ], completion);
    return YES;
}

- (void)close {
    [_condition lock];
    if (_closed) {
        [_condition unlock];
        return;
    }
    _closed = YES;
    if (_listener >= 0) {
        shutdown(_listener, SHUT_RDWR);
        close(_listener);
        _listener = -1;
    }
    if (_client >= 0) {
        shutdown(_client, SHUT_RDWR);
    }
    [_condition broadcast];
    [_condition unlock];
    if (!self.finished) [self cancelExtensionRequest];
}

- (void)dealloc {
    [self close];
}

@end

// ============================================================================
// Coordinator
// ============================================================================

@interface AzaharMetalJitCoordinator ()
@property(atomic, readwrite) BOOL busy;
@end

@implementation AzaharMetalJitCoordinator {
    dispatch_queue_t _queue;
}

+ (instancetype)shared {
    static AzaharMetalJitCoordinator *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[AzaharMetalJitCoordinator alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _queue = dispatch_queue_create(
        "com.neogamelab.neostation.azahar_metal.jit",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    return self;
}

- (void)prepareWithPairingFile:(NSString *)pairingFilePath
                         bytes:(uint64_t)bytes
                    completion:(void (^)(NSDictionary<NSString *, id> *facts))completion {
    void (^done)(NSDictionary<NSString *, id> *) = [completion copy];
    const BOOL universal = AzaharMetalJitRequiresCoreHandshake();
    NSMutableDictionary<NSString *, id> *facts = [@{
        @"success" : @NO,
        @"pid" : @(getpid()),
        @"mode" : universal ? @"universal" : @"classic",
        @"helperConnected" : @NO,
        @"pidAttached" : @NO,
        @"prepared" : @NO,
        @"executableProbe" : @NO,
        @"nonceProbe" : @NO,
        @"detached" : @NO,
        @"helperCompleted" : @NO,
        @"capacity" : @0,
    } mutableCopy];

    void (^refuse)(NSString *, NSString *) = ^(NSString *code, NSString *msg) {
        facts[@"code"] = code;
        facts[@"message"] = msg;
        dispatch_async(dispatch_get_main_queue(), ^{
            done(facts);
        });
    };

    if (!AzaharMetalJitHostHasGetTaskAllow()) {
        refuse(@"AZ_JIT_ENTITLEMENT", @"RewindBox build lacks get-task-allow entitlement.");
        return;
    }
    if (pairingFilePath.length == 0 ||
        ![NSFileManager.defaultManager isReadableFileAtPath:pairingFilePath]) {
        refuse(@"AZ_JIT_PAIRING", @"Pairing file missing or unreadable.");
        return;
    }
    if (bytes == 0 || bytes > AZAHAR_METAL_JIT_MAX_CAPACITY) {
        refuse(@"AZ_JIT_CAPACITY", @"Unsupported JIT arena size.");
        return;
    }
    if (AzaharMetalJitHostHasLiveDebugger()) {
        refuse(@"AZ_JIT_BUSY_DBG", @"Another debugger is already attached.");
        return;
    }
    @synchronized(self) {
        if (self.busy) {
            refuse(@"AZ_JIT_BUSY", @"JIT preparation already in progress.");
            return;
        }
        self.busy = YES;
    }
    azahar_metal_jit_arena_release();

    dispatch_async(_queue, ^{
        AzaharMetalJitSession *session = nil;
        void (^finish)(NSString *_Nullable, NSString *) = ^(NSString *_Nullable code, NSString *msg) {
            BOOL ok = (code == nil);
            if (!ok) azahar_metal_jit_arena_release();
            facts[@"success"] = @(ok);
            if (code) facts[@"code"] = code;
            facts[@"message"] = msg ?: @"";
            facts[@"debugged"] = @(AzaharMetalJitHostIsDebugged());
            facts[@"debuggerReleased"] = @(!AzaharMetalJitHostHasLiveDebugger());
            AzaharMetalJitArenaStats st;
            azahar_metal_jit_arena_stats(&st);
            facts[@"capacity"] = @(st.capacity);
            facts[@"executableProbe"] = @(st.executableProbe != 0);
            facts[@"nonceProbe"] = @(st.nonceProbe != 0);
            facts[@"detached"] = @(st.detached != 0);
            @synchronized(self) {
                self.busy = NO;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                done(facts);
            });
        };

        NSError *err = nil;
        NSData *pairingData = [NSData dataWithContentsOfFile:pairingFilePath options:0 error:&err];
        if (!pairingData) {
            finish(@"AZ_JIT_PAIRING_READ", err.localizedDescription ?: @"Cannot read pairing file.");
            return;
        }
        session = [[AzaharMetalJitSession alloc] initWithError:&err];
        if (!session) {
            finish(@"AZ_JIT_SOCKET", err.localizedDescription ?: @"Cannot initialize JIT socket.");
            return;
        }
        [session startAcceptLoop];
        if (![session launchHelperWithPairingData:pairingData error:&err]) {
            [session close];
            finish(@"AZ_JIT_HELPER_START", err.localizedDescription ?: @"Cannot start JIT helper.");
            return;
        }
        if (![session waitUntilConnected:kAzMetalConnectTimeout]) {
            [session close];
            finish(@"AZ_JIT_CONNECT_TIMEOUT", session.finalMessage);
            return;
        }
        facts[@"helperConnected"] = @YES;

        if (![session waitUntilAttached:kAzMetalAttachTimeout]) {
            [session close];
            finish(@"AZ_JIT_ATTACH_TIMEOUT", session.finalMessage);
            return;
        }
        facts[@"pidAttached"] = @YES;

        if (azahar_metal_jit_arena_prepare(bytes, universal ? 1 : 0) != 0) {
            if (universal) azahar_metal_jit_arena_detach();
            [session close];
            finish(@"AZ_JIT_ARENA_PREPARE", @"Dual-mapped W^X arena preparation failed.");
            return;
        }
        facts[@"prepared"] = @YES;

        if (universal) {
            const uint64_t expected = (uint64_t)session.probeNonce + 1ull;
            const uint64_t got = azahar_metal_jit_arena_probe(session.probeNonce);
            if (got != expected) {
                azahar_metal_jit_arena_detach();
                [session close];
                finish(@"AZ_JIT_NONCE_MISMATCH", @"Universal JIT nonce probe failed.");
                return;
            }
            azahar_metal_jit_arena_detach();
        }

        if (![session waitUntilFinished:kAzMetalCompleteTimeout] || !session.success) {
            [session close];
            finish(@"AZ_JIT_HELPER_FAIL", session.finalMessage);
            return;
        }
        facts[@"helperCompleted"] = @YES;
        [session close];

        if (!azahar_metal_jit_arena_ready()) {
            finish(@"AZ_JIT_NOT_READY", @"Arena did not reach ready state.");
            return;
        }
        finish(nil, @"JIT arena ready");
    });
}

@end
