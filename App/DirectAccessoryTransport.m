#import "DirectAccessoryTransport.h"
#import <TargetConditionals.h>
#import <objc/message.h>
#import <dlfcn.h>

// CoreAccessories 的私有选择器在不同 iOS 大版本上出现过改名/加参数的情况。
// 这里把主名与候选名都列出来，启动时按顺序探测第一个可用的，并把探测结果写进错误信息，
// 避免新系统上只看到一句笼统的 "methods are unavailable or have changed" 而无从下手。
static NSString *const ZYNPGCreatePrimary = @"createConnectionWithType:andIdentifier:";
static NSString *const ZYNPGCreateAlternate = @"createConnectionWithType:identifier:";
static NSString *const ZYNPGEndpointPrimary = @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:";
static NSString *const ZYNPGEndpointShort = @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:";
static NSString *const ZYNPGProcessPrimary = @"processIncomingData:forEndpointWithUUID:";
static NSString *const ZYNPGProcessShort = @"processIncomingData:forEndpoint:";
static NSString *const ZYNPGDestroyEndpointPrimary = @"destroyEndpointWithUUID:";
static NSString *const ZYNPGDestroyEndpointShort = @"destroyEndpoint:";
static NSString *const ZYNPGDestroyConnectionPrimary = @"destroyConnectionWithUUID:";
static NSString *const ZYNPGDestroyConnectionShort = @"destroyConnection:";

static NSString *const ZYNPGPrivateFrameworkPath = @"/System/Library/PrivateFrameworks/CoreAccessories.framework";

@interface DirectAccessoryTransport ()
@property(nonatomic, strong) id client;
@property(nonatomic, copy) NSString *connection;
@property(nonatomic, copy) NSString *endpoint;
@property(nonatomic, strong) NSUUID *generation;
@property(nonatomic, copy) NSString *createSelector;
@property(nonatomic, copy) NSString *endpointSelector;
@property(nonatomic, copy) NSString *processSelector;
@property(nonatomic, copy) NSString *destroyEndpointSelector;
@property(nonatomic, copy) NSString *destroyConnectionSelector;
@end

@implementation DirectAccessoryTransport
static BOOL Failed(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"TDSCarKit.DirectTransport" code:1
                                      userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}
static BOOL HasMethod(id object, NSString *name, NSUInteger arguments) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] &&
           [object methodSignatureForSelector:selector].numberOfArguments == arguments + 2;
}
/// 按顺序返回第一个签名匹配的选择器名；全部不可用时返回 nil。
static NSString *FirstAvailable(id object, NSArray<NSString *> *names, NSUInteger arguments) {
    for (NSString *name in names) {
        if (HasMethod(object, name, arguments)) return name;
    }
    return nil;
}

/// 加载 CoreAccessories 并解析 ACCTransportClient；新系统上框架可能已被合并进其它二进制，
/// 因此除了 bundle 路径加载，还会再试一次裸 dlopen。
+ (Class)transportClientClass {
    Class cls = NSClassFromString(@"ACCTransportClient");
    if (cls) return cls;
    NSBundle *bundle = [NSBundle bundleWithPath:ZYNPGPrivateFrameworkPath];
    if (bundle && [bundle load]) {
        cls = NSClassFromString(@"ACCTransportClient");
        if (cls) return cls;
    }
    NSString *binary = [ZYNPGPrivateFrameworkPath stringByAppendingPathComponent:@"CoreAccessories"];
    void *handle = dlopen(binary.fileSystemRepresentation, RTLD_NOW);
    if (handle) {
        cls = NSClassFromString(@"ACCTransportClient");
        if (cls) return cls;
    }
    return Nil;
}

/// 环境自检：把 iOS 版本、框架是否在盘、类是否能解析、每个候选选择器是否可用都摊开。
/// 调试 0xAA04 / "unavailable" 一类问题时先看这份结果。
+ (NSDictionary<NSString *, id> *)environmentReport {
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    report[@"os"] = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"unknown";
    report[@"frameworkOnDisk"] = @([[NSFileManager defaultManager] fileExistsAtPath:ZYNPGPrivateFrameworkPath]);
    Class cls = [self transportClientClass];
    report[@"classResolved"] = @(cls != Nil);
    id client = nil;
    if (cls && HasMethod(cls, @"sharedClient", 0)) {
        @try {
            client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
        } @catch (NSException *exception) {
            report[@"sharedClientException"] = exception.name ?: @"unknown";
        }
    }
    report[@"sharedClient"] = @(client != nil);
    NSMutableDictionary *selectors = [NSMutableDictionary dictionary];
    NSArray<NSString *> *all = @[ZYNPGCreatePrimary, ZYNPGCreateAlternate,
                                 ZYNPGEndpointPrimary, ZYNPGEndpointShort,
                                 ZYNPGProcessPrimary, ZYNPGProcessShort,
                                 ZYNPGDestroyEndpointPrimary, ZYNPGDestroyEndpointShort,
                                 ZYNPGDestroyConnectionPrimary, ZYNPGDestroyConnectionShort];
    for (NSString *name in all) {
        NSUInteger arguments = 2;
        if ([name isEqualToString:ZYNPGEndpointPrimary]) arguments = 6;
        else if ([name isEqualToString:ZYNPGEndpointShort]) arguments = 5;
        else if ([name isEqualToString:ZYNPGProcessPrimary] || [name isEqualToString:ZYNPGProcessShort]) arguments = 2;
        else if ([name isEqualToString:ZYNPGDestroyEndpointPrimary] || [name isEqualToString:ZYNPGDestroyEndpointShort] ||
                 [name isEqualToString:ZYNPGDestroyConnectionPrimary] || [name isEqualToString:ZYNPGDestroyConnectionShort]) arguments = 1;
        selectors[name] = @(client ? HasMethod(client, name, arguments) : NO);
    }
    report[@"selectors"] = selectors;
    return report;
}

+ (NSString *)environmentSummary {
    NSDictionary *report = [self environmentReport];
    NSDictionary *selectors = report[@"selectors"];
    NSMutableArray *available = [NSMutableArray array];
    for (NSString *name in selectors) {
        if ([selectors[name] boolValue]) [available addObject:name];
    }
    return [NSString stringWithFormat:@"iOS=%@ 类=%@ 客户端=%@ 可用选择器=[%@]",
            report[@"os"],
            [report[@"classResolved"] boolValue] ? @"有" : @"无",
            [report[@"sharedClient"] boolValue] ? @"有" : @"无",
            available.count ? [available componentsJoinedByString:@", "] : @"无"];
}

- (BOOL)startWithIdentifier:(NSString *)identifier transportType:(NSUInteger)transportType error:(NSError **)error {
    [self stop];
    if (transportType != 2 && transportType != 8) return Failed(error, @"不支持的本机传输类型。");
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return Failed(error, @"This transport test requires a physical iPhone; Catalyst and Simulator are not supported.");
#else
    @try {
        Class cls = [DirectAccessoryTransport transportClientClass];
        if (!cls) {
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories ACCTransportClient is unavailable on this iOS build. %@",
                                  [DirectAccessoryTransport environmentSummary]]);
        }
        if (!HasMethod(cls, @"sharedClient", 0)) {
            return Failed(error, [NSString stringWithFormat:@"ACCTransportClient 缺少 sharedClient。%@",
                                  [DirectAccessoryTransport environmentSummary]]);
        }
        self.client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
        if (!self.client) {
            return Failed(error, [NSString stringWithFormat:@"ACCTransportClient.sharedClient 返回空。%@",
                                  [DirectAccessoryTransport environmentSummary]]);
        }
        self.createSelector = FirstAvailable(self.client, @[ZYNPGCreatePrimary, ZYNPGCreateAlternate], 2);
        self.endpointSelector = FirstAvailable(self.client, @[ZYNPGEndpointPrimary, ZYNPGEndpointShort], 6)
            ?: FirstAvailable(self.client, @[ZYNPGEndpointPrimary, ZYNPGEndpointShort], 5);
        self.processSelector = FirstAvailable(self.client, @[ZYNPGProcessPrimary, ZYNPGProcessShort], 2);
        self.destroyEndpointSelector = FirstAvailable(self.client, @[ZYNPGDestroyEndpointPrimary, ZYNPGDestroyEndpointShort], 1);
        self.destroyConnectionSelector = FirstAvailable(self.client, @[ZYNPGDestroyConnectionPrimary, ZYNPGDestroyConnectionShort], 1);
        if (!self.createSelector || !self.endpointSelector || !self.processSelector ||
            !self.destroyEndpointSelector || !self.destroyConnectionSelector) {
            NSMutableArray *missing = [NSMutableArray array];
            if (!self.createSelector) [missing addObject:@"createConnection"];
            if (!self.endpointSelector) [missing addObject:@"createEndpoint"];
            if (!self.processSelector) [missing addObject:@"processIncomingData"];
            if (!self.destroyEndpointSelector) [missing addObject:@"destroyEndpoint"];
            if (!self.destroyConnectionSelector) [missing addObject:@"destroyConnection"];
            [self stop];
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories 传输方法不可用或签名已变更（缺 %@）。%@",
                                  [missing componentsJoinedByString:@"/"],
                                  [DirectAccessoryTransport environmentSummary]]);
        }
        // Try connection type 2, then 1; the Wi-Fi endpoint uses transport type 2.
        id connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(self.client, NSSelectorFromString(self.createSelector), 2, identifier);
        if (!connection) connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(self.client, NSSelectorFromString(self.createSelector), 1, identifier);
        if (![connection isKindOfClass:NSString.class]) {
            [self stop];
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories 拒绝了连接：当前签名多半没有私有传输权限。%@",
                                  [DirectAccessoryTransport environmentSummary]]);
        }
        self.connection = connection;
        self.generation = NSUUID.UUID;
        NSUUID *generation = self.generation;
        __weak DirectAccessoryTransport *weakSelf = self;
        // Transport callback signature: v32@?0@\"NSString\"8@\"NSString\"16@\"NSData\"24.
        void (^handler)(NSString *, NSString *, NSData *) = ^(NSString *a, NSString *b, NSData *data) {
            if (![data isKindOfClass:NSData.class] || data.length > 65536) return;
            NSData *copy = [data copy];
            DirectAccessoryTransport *strongSelf = weakSelf;
            if ([strongSelf.generation isEqual:generation] && strongSelf.onData) strongSelf.onData(copy);
        };
        id result = nil;
        if (self.endpointSelector.length && HasMethod(self.client, self.endpointSelector, 6)) {
            result = ((id (*)(id, SEL, NSUInteger, NSUInteger, id, id, id, BOOL))objc_msgSend)(
                self.client, NSSelectorFromString(self.endpointSelector), transportType, 4, nil, handler, self.connection, YES);
        } else {
            result = ((id (*)(id, SEL, NSUInteger, NSUInteger, id, id, id))objc_msgSend)(
                self.client, NSSelectorFromString(self.endpointSelector), transportType, 4, nil, handler, self.connection);
        }
        if (![result isKindOfClass:NSString.class]) {
            [self stop];
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories 拒绝发布 iAP2 端点。%@",
                                  [DirectAccessoryTransport environmentSummary]]);
        }
        self.endpoint = result;
        return YES;
    } @catch (NSException *exception) {
        [self stop];
        return Failed(error, [NSString stringWithFormat:@"CoreAccessories exception: %@", exception.name]);
    }
#endif
}
- (BOOL)sendData:(NSData *)data error:(NSError **)error {
    if (!self.endpoint || !self.client || !self.processSelector) return Failed(error, @"Direct transport is not open.");
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(self.client,
            NSSelectorFromString(self.processSelector), data, self.endpoint);
        return YES;
    } @catch (NSException *exception) {
        return Failed(error, [NSString stringWithFormat:@"CoreAccessories write exception: %@", exception.name]);
    }
}
- (void)stop {
    self.generation = nil;
    @try {
        if (self.endpoint && self.destroyEndpointSelector)
            ((void (*)(id, SEL, id))objc_msgSend)(self.client, NSSelectorFromString(self.destroyEndpointSelector), self.endpoint);
    } @catch (NSException *exception) { /* Continue cleaning up the connection. */ }
    @try {
        if (self.connection && self.destroyConnectionSelector)
            ((void (*)(id, SEL, id))objc_msgSend)(self.client, NSSelectorFromString(self.destroyConnectionSelector), self.connection);
    } @catch (NSException *exception) { /* State is cleared even when the OS refuses cleanup. */ }
    self.endpoint = nil; self.connection = nil; self.client = nil;
    self.createSelector = nil; self.endpointSelector = nil; self.processSelector = nil;
    self.destroyEndpointSelector = nil; self.destroyConnectionSelector = nil;
}
- (void)dealloc { [self stop]; }
@end
