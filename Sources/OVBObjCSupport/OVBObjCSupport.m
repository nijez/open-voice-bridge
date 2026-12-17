#import "OVBObjCSupport.h"

BOOL OVBStartPlayerCatchingException(AVAudioPlayerNode *player,
                                     NSString * _Nullable * _Nullable reason) {
    @try {
        [player play];
        return YES;
    } @catch (NSException *exception) {
        if (reason != NULL) {
            *reason = [NSString stringWithFormat:@"%@: %@",
                       exception.name, exception.reason ?: @""];
        }
        return NO;
    }
}
