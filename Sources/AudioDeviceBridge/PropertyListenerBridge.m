#import "AudioDeviceBridge.h"
#import <os/lock.h>
#import <stdatomic.h>
#import <stdlib.h>

@implementation CoreAudioPropertyListenerToken {
    os_unfair_lock _lock;
    AudioObjectID _objectID;
    AudioObjectPropertyAddress _address;
    dispatch_queue_t _Nullable _queue;
    AudioObjectPropertyListenerBlock _Nullable _block;
    NSData *_Nullable _flagBox;
    _Atomic BOOL *_activeFlag;
    BOOL _invalidated;
}

@synthesize objectID = _objectID;

+ (nullable instancetype)registerOnObject:(AudioObjectID)objectID
                                 selector:(AudioObjectPropertySelector)selector
                                    scope:(AudioObjectPropertyScope)scope
                                  element:(AudioObjectPropertyElement)element
                                    queue:(dispatch_queue_t)queue
                                  handler:(void (^)(void))handler {
    AudioObjectPropertyAddress address = {
        .mSelector = selector,
        .mScope = scope,
        .mElement = element,
    };
    if (!AudioObjectHasProperty(objectID, &address)) {
        return nil;
    }
    _Atomic BOOL *activeFlag = (_Atomic BOOL *)calloc(1, sizeof(_Atomic BOOL));
    if (activeFlag == NULL) {
        return nil;
    }
    atomic_store_explicit(activeFlag, YES, memory_order_release);
    // Keep the flag alive via a tiny NSData box captured by both token and block (no retain cycle with token).
    NSData *flagBox = [NSData dataWithBytesNoCopy:activeFlag length:sizeof(_Atomic BOOL) freeWhenDone:YES];

    void (^copiedHandler)(void) = [handler copy];
    AudioObjectPropertyListenerBlock block = [^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        const _Atomic BOOL *flag = (const _Atomic BOOL *)flagBox.bytes;
        if (!atomic_load_explicit(flag, memory_order_acquire)) {
            return;
        }
        copiedHandler();
    } copy];
    OSStatus status = AudioObjectAddPropertyListenerBlock(objectID, &address, queue, block);
    if (status != noErr) {
        atomic_store_explicit(activeFlag, NO, memory_order_release);
        return nil;
    }
    CoreAudioPropertyListenerToken *token = [[CoreAudioPropertyListenerToken alloc] init];
    token->_lock = OS_UNFAIR_LOCK_INIT;
    token->_objectID = objectID;
    token->_address = address;
    token->_queue = queue;
    token->_block = block;
    token->_flagBox = flagBox;
    token->_activeFlag = activeFlag;
    token->_invalidated = NO;
    return token;
}

- (OSStatus)invalidate {
    os_unfair_lock_lock(&_lock);
    if (_invalidated) {
        os_unfair_lock_unlock(&_lock);
        return noErr;
    }
    _invalidated = YES;
    if (_activeFlag != NULL) {
        atomic_store_explicit(_activeFlag, NO, memory_order_release);
        _activeFlag = NULL;
    }
    AudioObjectID objectID = _objectID;
    AudioObjectPropertyAddress address = _address;
    dispatch_queue_t queue = _queue;
    AudioObjectPropertyListenerBlock block = _block;
    _queue = nil;
    _block = nil;
    _flagBox = nil;
    os_unfair_lock_unlock(&_lock);
    if (block != nil && queue != nil) {
        return AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block);
    }
    return noErr;
}

- (void)dealloc {
    [self invalidate];
}

@end

@implementation CMIOPropertyListenerToken {
    os_unfair_lock _lock;
    CMIOObjectID _objectID;
    CMIOObjectPropertyAddress _address;
    dispatch_queue_t _Nullable _queue;
    CMIOObjectPropertyListenerBlock _Nullable _block;
    NSData *_Nullable _flagBox;
    _Atomic BOOL *_activeFlag;
    BOOL _invalidated;
}

@synthesize objectID = _objectID;

+ (nullable instancetype)registerOnObject:(CMIOObjectID)objectID
                                 selector:(CMIOObjectPropertySelector)selector
                                    scope:(CMIOObjectPropertyScope)scope
                                  element:(CMIOObjectPropertyElement)element
                                    queue:(dispatch_queue_t)queue
                                  handler:(void (^)(void))handler {
    CMIOObjectPropertyAddress address = {
        .mSelector = selector,
        .mScope = scope,
        .mElement = element,
    };
    if (!CMIOObjectHasProperty(objectID, &address)) {
        return nil;
    }
    _Atomic BOOL *activeFlag = (_Atomic BOOL *)calloc(1, sizeof(_Atomic BOOL));
    if (activeFlag == NULL) {
        return nil;
    }
    atomic_store_explicit(activeFlag, YES, memory_order_release);
    NSData *flagBox = [NSData dataWithBytesNoCopy:activeFlag length:sizeof(_Atomic BOOL) freeWhenDone:YES];

    void (^copiedHandler)(void) = [handler copy];
    CMIOObjectPropertyListenerBlock block = [^(UInt32 numberAddresses, const CMIOObjectPropertyAddress *addresses) {
        (void)numberAddresses;
        (void)addresses;
        const _Atomic BOOL *flag = (const _Atomic BOOL *)flagBox.bytes;
        if (!atomic_load_explicit(flag, memory_order_acquire)) {
            return;
        }
        copiedHandler();
    } copy];
    OSStatus status = CMIOObjectAddPropertyListenerBlock(objectID, &address, queue, block);
    if (status != noErr) {
        atomic_store_explicit(activeFlag, NO, memory_order_release);
        return nil;
    }
    CMIOPropertyListenerToken *token = [[CMIOPropertyListenerToken alloc] init];
    token->_lock = OS_UNFAIR_LOCK_INIT;
    token->_objectID = objectID;
    token->_address = address;
    token->_queue = queue;
    token->_block = block;
    token->_flagBox = flagBox;
    token->_activeFlag = activeFlag;
    token->_invalidated = NO;
    return token;
}

- (OSStatus)invalidate {
    os_unfair_lock_lock(&_lock);
    if (_invalidated) {
        os_unfair_lock_unlock(&_lock);
        return noErr;
    }
    _invalidated = YES;
    if (_activeFlag != NULL) {
        atomic_store_explicit(_activeFlag, NO, memory_order_release);
        _activeFlag = NULL;
    }
    CMIOObjectID objectID = _objectID;
    CMIOObjectPropertyAddress address = _address;
    dispatch_queue_t queue = _queue;
    CMIOObjectPropertyListenerBlock block = _block;
    _queue = nil;
    _block = nil;
    _flagBox = nil;
    os_unfair_lock_unlock(&_lock);
    if (block != nil && queue != nil) {
        return CMIOObjectRemovePropertyListenerBlock(objectID, &address, queue, block);
    }
    return noErr;
}

- (void)dealloc {
    [self invalidate];
}

@end
