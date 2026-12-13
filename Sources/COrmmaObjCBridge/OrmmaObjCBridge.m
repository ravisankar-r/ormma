#import "OrmmaObjCBridge.h"

BOOL OrmmaObjCTry(void (NS_NOESCAPE ^block)(void), NSString * _Nullable * _Nullable outErrorMessage) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (outErrorMessage != NULL) {
            NSString *name = exception.name ?: @"NSException";
            NSString *reason = exception.reason ?: @"Unknown Objective-C exception";
            *outErrorMessage = [NSString stringWithFormat:@"%@: %@", name, reason];
        }
        return NO;
    }
}
