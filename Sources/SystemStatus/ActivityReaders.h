#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Owned and sampled serially by SystemResourceReader.
@interface ANEActivityReader : NSObject
+ (nullable instancetype)openReader NS_SWIFT_NAME(open());
- (nullable NSNumber *)samplePercent;
@end

/// Only byte counters with the requested exact names are eligible.
@interface MediaActivityReader : NSObject
+ (nullable instancetype)openForChannels:(NSSet<NSString *> *)names NS_SWIFT_NAME(open(channels:));
- (nullable NSDictionary<NSString *, NSNumber *> *)sampleByteDeltas;
@end

NS_ASSUME_NONNULL_END
