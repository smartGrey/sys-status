#import "ActivityReaders.h"
#import <dlfcn.h>

// Each consumer has its own lifetime and baseline, even when both are visible.
@interface ReportSubscription : NSObject
@property (nonatomic, readonly) void *library;
- (BOOL)subscribeTo:(CFStringRef)group subgroup:(CFStringRef)subgroup format:(int)format
           matching:(BOOL (^)(NSString *, CFDictionaryRef))matches;
- (NSArray<NSDictionary *> *)sampleRows;
@end

@implementation ReportSubscription {
    void *_library;
    CFTypeRef _subscription;
    CFMutableDictionaryRef _channels;
    CFDictionaryRef _previous;
    CFDictionaryRef (*_sample)(CFTypeRef, CFMutableDictionaryRef, CFTypeRef);
    CFDictionaryRef (*_delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LOCAL | RTLD_LAZY);
    if (!_library) return nil;
    _sample = dlsym(_library, "IOReportCreateSamples");
    _delta = dlsym(_library, "IOReportCreateSamplesDelta");
    if (!_sample || !_delta) return nil;
    return self;
}

- (BOOL)subscribeTo:(CFStringRef)group subgroup:(CFStringRef)subgroup format:(int)format
           matching:(BOOL (^)(NSString *, CFDictionaryRef))matches {
    CFMutableDictionaryRef (*copy)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t) =
        dlsym(_library, "IOReportCopyChannelsInGroup");
    CFTypeRef (*subscribe)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef) =
        dlsym(_library, "IOReportCreateSubscription");
    int (*getFormat)(CFDictionaryRef) = dlsym(_library, "IOReportChannelGetFormat");
    CFStringRef (*getName)(CFDictionaryRef) = dlsym(_library, "IOReportChannelGetChannelName");
    if (!copy || !subscribe || !getFormat || !getName) return NO;
    NSMutableDictionary *request = CFBridgingRelease(copy(group, subgroup, 0, 0, 0));
    NSArray *channels = request[@"IOReportChannels"];
    if (![channels isKindOfClass:NSArray.class]) return NO;
    NSMutableArray *selected = [NSMutableArray array];
    for (NSDictionary *channel in channels) {
        if (![channel isKindOfClass:NSDictionary.class]) continue;
        CFDictionaryRef ref = (__bridge CFDictionaryRef)channel;
        if (getFormat(ref) != format) continue;
        NSString *name = (__bridge NSString *)getName(ref);
        if (name && matches(name, ref)) [selected addObject:channel];
    }
    if (!selected.count) return NO;
    request[@"IOReportChannels"] = selected;
    _subscription = subscribe(NULL, (__bridge CFMutableDictionaryRef)request, &_channels, 0, NULL);
    return _subscription && _channels;
}

- (NSArray<NSDictionary *> *)sampleRows {
    CFDictionaryRef next = _sample(_subscription, _channels, NULL);
    NSDictionary *delta = _previous && next ? CFBridgingRelease(_delta(_previous, next, NULL)) : nil;
    if (_previous) CFRelease(_previous);
    _previous = next;
    return delta[@"IOReportChannels"];
}

- (void)dealloc {
    if (_previous) CFRelease(_previous);
    if (_channels) CFRelease(_channels);
    if (_subscription) CFRelease(_subscription);
    if (_library) dlclose(_library);
}
@end

@implementation ANEActivityReader {
    ReportSubscription *_report;
    int (*_count)(CFDictionaryRef);
    CFStringRef (*_stateName)(CFDictionaryRef, int);
    uint64_t (*_residency)(CFDictionaryRef, int);
}

+ (instancetype)openReader { return [[self alloc] initWithClusterChannels]; }

- (instancetype)initWithClusterChannels {
    self = [super init];
    if (!self) return nil;
    _report = [ReportSubscription new];
    if (!_report) return nil;
    _count = dlsym(_report.library, "IOReportStateGetCount");
    _stateName = dlsym(_report.library, "IOReportStateGetNameForIndex");
    _residency = dlsym(_report.library, "IOReportStateGetResidency");
    if (!_count || !_stateName || !_residency) return nil;
    BOOL subscribed = [_report subscribeTo:CFSTR("SoC Stats") subgroup:CFSTR("Cluster Power States") format:2
                                 matching:^BOOL(NSString *name, CFDictionaryRef channel) {
        NSString *unit = [name componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lastObject;
        return [unit hasPrefix:@"ANE"] && unit.length > 3 &&
            [[unit substringFromIndex:3] rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
    }];
    return subscribed ? self : nil;
}

- (NSNumber *)samplePercent {
    NSNumber *highest = nil;
    for (NSDictionary *row in [_report sampleRows]) {
        CFDictionaryRef channel = (__bridge CFDictionaryRef)row;
        double active = 0, total = 0;
        BOOL foundActive = NO, foundIdle = NO, known = YES;
        int count = _count(channel);
        for (int i = 0; i < count; ++i) {
            NSString *state = (__bridge NSString *)_stateName(channel, i);
            double ticks = _residency(channel, i);
            if ([state isEqualToString:@"ACT"]) { active += ticks; foundActive = YES; }
            else if ([state isEqualToString:@"INACT"]) foundIdle = YES;
            else { known = NO; break; }
            total += ticks;
        }
        if (known && foundActive && foundIdle && total > 0) {
            double value = 100 * active / total;
            if (!highest || value > highest.doubleValue) highest = @(value);
        }
    }
    return highest;
}

@end

@implementation MediaActivityReader {
    ReportSubscription *_report;
    CFStringRef (*_channelName)(CFDictionaryRef);
    int64_t (*_value)(CFDictionaryRef, int);
}

+ (instancetype)openForChannels:(NSSet<NSString *> *)names {
    return [[self alloc] initWithChannels:names];
}

- (instancetype)initWithChannels:(NSSet<NSString *> *)names {
    self = [super init];
    if (!self) return nil;
    _report = [ReportSubscription new];
    if (!_report) return nil;
    _channelName = dlsym(_report.library, "IOReportChannelGetChannelName");
    _value = dlsym(_report.library, "IOReportSimpleGetIntegerValue");
    CFStringRef (*unit)(CFDictionaryRef) = dlsym(_report.library, "IOReportChannelGetUnitLabel");
    if (!_channelName || !_value || !unit) return nil;
    BOOL subscribed = [_report subscribeTo:CFSTR("AMC Stats") subgroup:CFSTR("Perf Counters") format:1
                                 matching:^BOOL(NSString *name, CFDictionaryRef channel) {
        return [names containsObject:name] && [(__bridge NSString *)unit(channel) isEqualToString:@"B"];
    }];
    return subscribed ? self : nil;
}

- (NSDictionary<NSString *, NSNumber *> *)sampleByteDeltas {
    NSArray *rows = [_report sampleRows];
    if (!rows.count) return nil;
    NSMutableDictionary *bytes = [NSMutableDictionary dictionary];
    for (NSDictionary *row in rows) {
        CFDictionaryRef channel = (__bridge CFDictionaryRef)row;
        NSString *name = (__bridge NSString *)_channelName(channel);
        if (!name || bytes[name]) return nil; // Ambiguous counter mapping.
        bytes[name] = @(_value(channel, 0));
    }
    return bytes;
}
@end
