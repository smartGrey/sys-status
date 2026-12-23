#import <InputMethodKit/InputMethodKit.h>

@interface NetRatePromptSession: IMKInputController
+ (NetRatePromptSession * _Nullable)active;
- (NSString * _Nullable)identityFor:(NSString * _Nonnull)bundle;
- (BOOL)commit:(NSString * _Nonnull)text to:(NSString * _Nonnull)identity bundle:(NSString * _Nonnull)bundle;
@end
