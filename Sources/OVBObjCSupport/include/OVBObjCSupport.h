#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Starts `player` and catches the Objective-C exception AVFAudio raises when
/// the player cannot start (for example while CoreAudio resets its devices).
///
/// Swift cannot catch NSException, and an exception must not unwind through
/// Swift frames, so `-play` is called here directly inside `@try`. Returns YES
/// when `-play` returned normally, NO when it raised; `reason` then holds the
/// exception's name and reason for logging.
BOOL OVBStartPlayerCatchingException(AVAudioPlayerNode *player,
                                     NSString * _Nullable * _Nullable reason);

NS_ASSUME_NONNULL_END
