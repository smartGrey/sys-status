#import "Session.h"

// An input session belongs to its client. Never retain it past deactivation.
static __weak NetRatePromptSession *current;
@implementation NetRatePromptSession
+ (NetRatePromptSession *)active { return current; }
- (void)activateServer:(id)sender { [super activateServer:sender]; current = self; }
- (void)deactivateServer:(id)sender {
    if (current == self) current = nil;
    [super deactivateServer:sender];
}
- (BOOL)inputText:(NSString *)text client:(id)sender { return NO; }
- (NSString *)identityFor:(NSString *)bundle {
    @try {
        id<IMKTextInput> c = self.client;
        if (current != self || ![c.bundleIdentifier isEqualToString:bundle] || !c.supportsUnicode) return nil;
        NSRange mark = c.markedRange;
        if (mark.location != NSNotFound && mark.length > 0) return nil;
        // uniqueClientIdentifierString generates a fresh global ID per call.
        // The controller and client belong to the same IMK input session.
        // Keep this comparison local, never log it or query document contents.
        return [NSString stringWithFormat:@"%p:%p:%@",self,c,NSStringFromRange(c.selectedRange)];
    } @catch (NSException *e) { return nil; }
}
- (BOOL)commit:(NSString *)text to:(NSString *)identity bundle:(NSString *)bundle {
    if (!text.length || ![[self identityFor:bundle] isEqualToString:identity]) return NO;
    @try {
        [self.client insertText:text replacementRange:NSMakeRange(NSNotFound,0)];
        return YES; // The API has no delivery receipt. The host verifies the exact inserted range.
    } @catch (NSException *e) { return NO; }
}
@end
