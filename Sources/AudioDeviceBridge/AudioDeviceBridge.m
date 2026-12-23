#import "AudioDeviceBridge.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <dlfcn.h>

// Undocumented CoreBluetooth selectors are confined to the disposable metadata
// helper. Every call is checked and exceptions become unknown telemetry.
@interface NSObject (NoiseControlPrivate)
- (instancetype)initWithQueue:(dispatch_queue_t)queue options:(NSDictionary *)options;
- (void)sendLocalDeviceStateRequest;
- (BOOL)tccApproved;
- (void)setTccApproved:(BOOL)approved;
- (id)retrievePairedPeersWithOptions:(NSDictionary *)options;
- (NSMapTable *)peers;
- (NSString *)addressString;
- (unsigned char)listeningMode;
@end

@interface NoiseControlReader () <CBCentralManagerDelegate>
@property(nonatomic, strong) CBCentralManager *central;
@property(nonatomic, strong) id classic;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) id observedPeer;
@end

@implementation NoiseControlReader
- (instancetype)init {
    if ((self = [super init])) _queue = dispatch_queue_create("Dyad.noise-control", DISPATCH_QUEUE_SERIAL);
    return self;
}
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    // All CoreBluetooth work, including reads, stays on this serial queue.
    if (central.state != CBManagerStatePoweredOn) {
        [self stopObservingLocked];
        self.classic = nil;
    }
    void (^cb)(void) = self.onChange;
    if (cb) cb();
}
- (NSDictionary *)readModeForDeviceUID:(NSString *)uid {
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"[0-9A-Fa-f]{2}(?:[:-][0-9A-Fa-f]{2}){5}" options:0 error:nil];
    NSTextCheckingResult *match = [pattern firstMatchInString:uid options:0 range:NSMakeRange(0, uid.length)];
    if (!match) return @{@"mode": @"unknown", @"status": @"device_address_unavailable"};
    NSString *address = [[[uid substringWithRange:match.range] stringByReplacingOccurrencesOfString:@"-" withString:@":"] lowercaseString];
    __block NSDictionary *result = @{@"mode": @"unknown", @"status": @"unavailable"};
    dispatch_sync(self.queue, ^{
        @try {
            CBManagerAuthorization authorization = CBCentralManager.authorization;
            if (authorization == CBManagerAuthorizationDenied || authorization == CBManagerAuthorizationRestricted) {
                result = @{@"mode": @"unknown", @"status": @"bluetooth_permission_denied"}; return;
            }
            if (!self.central) {
                self.central = [[CBCentralManager alloc] initWithDelegate:self queue:self.queue options:@{CBCentralManagerOptionShowPowerAlertKey: @NO}];
            }
            if (authorization != CBManagerAuthorizationAllowedAlways) {
                result = @{@"mode": @"unknown", @"status": @"bluetooth_permission_pending"}; return;
            }
            if (self.central.state != CBManagerStatePoweredOn) {
                result = @{@"mode": @"unknown", @"status": @"bluetooth_not_ready"}; return;
            }
            Class cls = NSClassFromString(@"CBClassicManager");
            if (!cls || ![cls instancesRespondToSelector:@selector(initWithQueue:options:)]) {
                result = @{@"mode": @"unknown", @"status": @"private_api_unavailable"}; return;
            }
            if (!self.classic) self.classic = [[cls alloc] initWithQueue:self.queue options:nil];
            if ([self.classic respondsToSelector:@selector(sendLocalDeviceStateRequest)]) [self.classic sendLocalDeviceStateRequest];
            // Sync the private client's flag only AFTER the public OS authorization
            // check and powered-on callback. This never grants or bypasses TCC access.
            if ([self.classic respondsToSelector:@selector(setTccApproved:)]) [self.classic setTccApproved:YES];
            if (![self.classic respondsToSelector:@selector(retrievePairedPeersWithOptions:)]) {
                result = @{@"mode": @"unknown", @"status": @"private_api_unavailable"}; return;
            }
            void *handle = dlopen("/System/Library/Frameworks/CoreBluetooth.framework/CoreBluetooth", RTLD_LAZY | RTLD_NOLOAD);
            NSString *__unsafe_unretained *symbol = handle ? (NSString *__unsafe_unretained *)dlsym(handle, "CBClassicManagerOptionPairedKey") : NULL;
            NSDictionary *options = symbol && *symbol ? @{*symbol: @YES} : @{};
            id peers = [self.classic retrievePairedPeersWithOptions:options];
            if (![peers isKindOfClass:NSArray.class] && [self.classic respondsToSelector:@selector(peers)]) {
                id table = [self.classic peers];
                if ([table isKindOfClass:NSMapTable.class]) peers = [[table objectEnumerator] allObjects];
            }
            if (handle) dlclose(handle);
            result = @{@"mode": @"unknown", @"status": @"peer_unavailable"};
            if (![peers isKindOfClass:NSArray.class]) return;
            for (id peer in peers) {
                if (![peer respondsToSelector:@selector(addressString)] || ![peer respondsToSelector:@selector(listeningMode)]) continue;
                NSString *candidate = [[[peer addressString] stringByReplacingOccurrencesOfString:@"-" withString:@":"] lowercaseString];
                if (![candidate isEqualToString:address]) continue;
                if (self.onChange && self.observedPeer != peer) {
                    [self stopObservingLocked];
                    // handlePeerUpdated: on this OS explicitly emits KVO for
                    // listeningMode. Observing never invokes its hardware setter.
                    [peer addObserver:self forKeyPath:@"listeningMode" options:0 context:(__bridge void *)self];
                    self.observedPeer = peer;
                }
                unsigned char raw = [peer listeningMode];
                NSArray *modes = @[@"unknown", @"off", @"anc", @"transparency", @"adaptive"];
                result = @{@"mode": raw < modes.count ? modes[raw] : @"unknown",
                           @"status": raw >= 1 && raw <= 4 ? @"ok" : @"unrecognized_mode",
                           @"raw_mode": @(raw), @"source": @"corebluetooth_private_kvo"};
                return;
            }
        } @catch (NSException *exception) {
            [self stopObservingLocked];
            self.classic = nil;
            result = @{@"mode": @"unknown", @"status": @"private_api_error"};
        }
    });
    return result;
}
- (void)stopObservingLocked {
    if (self.observedPeer) {
        @try { [self.observedPeer removeObserver:self forKeyPath:@"listeningMode" context:(__bridge void *)self]; }
        @catch (NSException *exception) { }
        self.observedPeer = nil;
    }
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == (__bridge void *)self) {
        void (^cb)(void) = self.onChange;
    if (cb) cb();
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}
- (void)invalidate {
    dispatch_sync(self.queue, ^{
        [self stopObservingLocked];
        self.classic = nil;
        self.central = nil;
    });
}

@end
