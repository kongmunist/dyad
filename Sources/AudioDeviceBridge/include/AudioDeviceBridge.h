#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMediaIO/CMIOHardware.h>

NS_ASSUME_NONNULL_BEGIN
/// Exact C ABI layout of CoreBrightness `StatusData` (`B@:^{?=BBBi{?={?=ii}{?=ii}}QB}`, 40 bytes, 8-byte aligned).
typedef struct {
    int32_t hour;
    int32_t minute;
} CBBlueLightTime;

typedef struct {
    CBBlueLightTime fromTime;
    CBBlueLightTime toTime;
} CBBlueLightSchedule;

typedef struct {
    BOOL active;
    BOOL enabled;
    BOOL sunSchedulePermitted;
    int32_t mode;
    CBBlueLightSchedule schedule;
    uint64_t disableFlags;
    BOOL available;
} CBBlueLightStatusData;

/// Holds one Objective-C block pointer identity for CoreAudio property listener registration/removal.
/// Swift closures bridge to a fresh ObjC block on every call, which causes CoreAudio removal to silently miss.
@interface CoreAudioPropertyListenerToken : NSObject
@property(nonatomic, readonly) AudioObjectID objectID;
+ (nullable instancetype)registerOnObject:(AudioObjectID)objectID
                                 selector:(AudioObjectPropertySelector)selector
                                    scope:(AudioObjectPropertyScope)scope
                                  element:(AudioObjectPropertyElement)element
                                    queue:(dispatch_queue_t)queue
                                  handler:(void (^)(void))handler;
- (OSStatus)invalidate;
@end

/// Holds one Objective-C block pointer identity for CoreMediaIO property listener registration/removal.
@interface CMIOPropertyListenerToken : NSObject
@property(nonatomic, readonly) CMIOObjectID objectID;
+ (nullable instancetype)registerOnObject:(CMIOObjectID)objectID
                                 selector:(CMIOObjectPropertySelector)selector
                                    scope:(CMIOObjectPropertyScope)scope
                                  element:(CMIOObjectPropertyElement)element
                                    queue:(dispatch_queue_t)queue
                                  handler:(void (^)(void))handler;
- (OSStatus)invalidate;
@end

/// Read-only, runtime-checked AirPods interface. Never changes a listening mode.
@interface NoiseControlReader : NSObject
@property(atomic, copy, nullable) void (^onChange)(void);
- (void)invalidate;
- (NSDictionary<NSString *, id> *)readModeForDeviceUID:(NSString *)uid;
@end
/// Read-only SMC fan/temperature telemetry. Contains no control/write command.
@interface FanSpeedReader : NSObject
- (NSDictionary<NSString *, id> *)readSnapshot;
- (NSDictionary<NSString *, id> *)readTemperaturesForKeys:(NSArray<NSString *> *)keys NS_SWIFT_NAME(readTemperatures(keys:));
- (void)close;
@end
/// Runs `block` inside an Objective-C `@try/@catch` so CoreAudio / AVFAudio
/// `NSException`s (which Swift `do/catch` cannot catch) become typed `NSError`s.
@interface ObjCExceptionCatcher : NSObject
+ (BOOL)tryBlock:(void (NS_NOESCAPE ^)(void))block error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(run(_:));
@end
NS_ASSUME_NONNULL_END
