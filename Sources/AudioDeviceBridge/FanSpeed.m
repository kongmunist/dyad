#import "AudioDeviceBridge.h"
#import <IOKit/IOKitLib.h>
#include <math.h>
#include <string.h>

// SMC's undocumented 80-byte ABI, also used by Stats and macmon.
// https://github.com/vladkens/macmon/blob/main/src/sources.rs
typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } ATVersion;
typedef struct { uint16_t version, length; uint32_t cpu, gpu, memory; } ATLimits;
typedef struct { uint32_t size, type; uint8_t attributes; } ATKeyInfo;
typedef struct {
    uint32_t key; ATVersion version; ATLimits limits; ATKeyInfo info;
    uint8_t result, status, command; uint32_t data32; uint8_t bytes[32];
} ATKeyData;
_Static_assert(sizeof(ATKeyData) == 80, "Unexpected SMC ABI layout");

@implementation FanSpeedReader {
    io_connect_t _connection;
    NSMutableDictionary<NSString *, NSData *> *_keyInfo;
}
- (void)dealloc { if (_connection) IOServiceClose(_connection); }

- (void)close {
    @synchronized (self) {
        if (_connection) IOServiceClose(_connection);
        _connection = 0; _keyInfo = nil;
    }
}

- (BOOL)open {
    if (_connection) return YES;
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSMC"), &iterator) != KERN_SUCCESS) return NO;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, &_connection);
        IOObjectRelease(service);
        if (status == KERN_SUCCESS && _connection) break;
        _connection = 0;
    }
    IOObjectRelease(iterator);
    return _connection != 0;
}

- (BOOL)request:(ATKeyData *)input output:(ATKeyData *)output {
    // Whitelist the two read commands; no generic SMC write path exists here.
    if (input->command != 5 && input->command != 9) return NO;
    size_t size = sizeof(*output);
    memset(output, 0, size);
    return IOConnectCallStructMethod(_connection, 2, input, sizeof(*input), output, &size) == KERN_SUCCESS
        && size == sizeof(*output) && output->result == 0;
}

- (NSNumber *)readNumber:(const char *)key {
    if (strlen(key) != 4) return nil;
    ATKeyData input = {0}, output = {0};
    for (int i = 0; i < 4; i++) input.key = (input.key << 8) | (uint8_t)key[i];
    NSString *name = @(key);
    if (!_keyInfo) _keyInfo = [NSMutableDictionary dictionary];
    NSData *cached = _keyInfo[name];
    if (cached) {
        if (cached.length != sizeof(ATKeyInfo)) return nil; // Negative-cached absent SMC key.
        memcpy(&input.info, cached.bytes, sizeof(ATKeyInfo));
    } else {
        input.command = 9;
        if (![self request:&input output:&output] || output.info.size > 32) {
            _keyInfo[name] = [NSData data];
            return nil;
        }
        input.info = output.info;
        _keyInfo[name] = [NSData dataWithBytes:&input.info length:sizeof(ATKeyInfo)];
    }
    input.command = 5;
    if (![self request:&input output:&output]) return nil;
    uint32_t type = input.info.type, size = input.info.size;
    double value;
    if (type == 'flt ' && size == 4) {
        float number; memcpy(&number, output.bytes, 4); value = number;
    } else if (type == 'sp78' && size == 2) {
        int16_t raw = (int16_t)((uint16_t)output.bytes[0] << 8 | output.bytes[1]);
        value = raw / 256.0;
    } else if (type == 'fpe2' && size == 2) {
        value = ((uint16_t)output.bytes[0] << 8 | output.bytes[1]) / 4.0;
    } else if ((type == 'ui8 ' && size == 1) || (type == 'ui16' && size == 2) || (type == 'ui32' && size == 4)) {
        uint32_t number = 0;
        for (uint32_t i = 0; i < size; i++) number = (number << 8) | output.bytes[i];
        value = number;
    } else return nil;
    return isfinite(value) && value >= 0 ? @(value) : nil;
}

- (NSDictionary *)readSnapshot {
    @synchronized (self) {
        if (![self open]) return @{@"status": @"unavailable", @"source": @"smc_read_only"};
        NSNumber *count = [self readNumber:"FNum"];
        if (!count || count.doubleValue > 16 || floor(count.doubleValue) != count.doubleValue) {
            [self close];
            return @{@"status": @"fan_count_unavailable", @"source": @"smc_read_only"};
        }
        NSMutableArray *fans = [NSMutableArray array];
        BOOL complete = YES;
        for (unsigned int i = 0; i < count.unsignedIntValue; i++) {
            char key[5]; snprintf(key, sizeof(key), "F%XAc", i);
            NSNumber *rpm = [self readNumber:key];
            NSMutableDictionary *fan = [@{@"index": @(i), @"key": @(key), @"status": rpm ? @"ok" : @"unavailable"} mutableCopy];
            if (rpm) fan[@"rpm"] = rpm;
            else complete = NO;
            [fans addObject:fan];
        }
        return @{@"status": complete ? @"ok" : @"partial", @"source": @"smc_read_only",
                 @"fan_count": count, @"fans": fans};
    }
}
- (NSDictionary *)readTemperaturesForKeys:(NSArray<NSString *> *)keys {
    @synchronized (self) {
        if (![self open]) return @{@"status": @"unavailable", @"source": @"smc_read_only"};
        NSMutableDictionary *values = [NSMutableDictionary dictionary];
        NSMutableArray *unavailable = [NSMutableArray array];
        // Bounded, explicit temperature keys only; never enumerate or write SMC keys.
        for (NSString *key in [keys subarrayWithRange:NSMakeRange(0, MIN(keys.count, 64))]) {
            if (key.length != 4 || ![key hasPrefix:@"T"]) continue;
            NSNumber *value = [self readNumber:key.UTF8String];
            if (value && value.doubleValue > 0 && value.doubleValue <= 150) values[key] = value;
            else [unavailable addObject:key];
        }
        if (values.count == 0) [self close];
        return @{@"status": values.count == 0 ? @"unavailable" : unavailable.count ? @"partial" : @"ok",
                 @"source": @"smc_read_only", @"values_c": values, @"unavailable_keys": unavailable};
    }
}
@end
