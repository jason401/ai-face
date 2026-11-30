#import "MessagesArchive.h"

NSString *AIFaceUnarchiveMessageBody(NSData *data) {
    @try {
        // Messages stores legacy typedstreams, which NSKeyedUnarchiver cannot read.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        id object = [NSUnarchiver unarchiveObjectWithData:data];
#pragma clang diagnostic pop
        return [object isKindOfClass:[NSAttributedString class]] ? [object string] : nil;
    } @catch (NSException *exception) {
        // Keep the exception and archive contents out of diagnostics.
        return nil;
    }
}
