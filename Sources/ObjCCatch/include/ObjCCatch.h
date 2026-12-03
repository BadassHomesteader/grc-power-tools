#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns the Objective-C exception it raised, or nil.
/// Swift can't catch NSExceptions, and some system APIs raise them for
/// recoverable conditions — AVAudioNode.installTap raises "format mismatch"
/// when the audio device switches mid-call, which aborted the whole app.
NSException * _Nullable PTCatchObjCException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
