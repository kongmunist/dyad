#import "AudioDeviceBridge.h"

@implementation ObjCExceptionCatcher
+ (BOOL)tryBlock:(void (NS_NOESCAPE ^)(void))block error:(NSError * _Nullable * _Nullable)error {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            NSMutableDictionary<NSErrorUserInfoKey, id> *info = [NSMutableDictionary dictionary];
            if (exception.reason) info[NSLocalizedDescriptionKey] = exception.reason;
            if (exception.name) info[@"NSExceptionName"] = exception.name;
            *error = [NSError errorWithDomain:@"com.dyad.app.ObjCException"
                                         code:1
                                     userInfo:info];
        }
        return NO;
    }
}
@end
