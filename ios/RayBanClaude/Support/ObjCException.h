#import <Foundation/Foundation.h>

/// Runs `block` and returns the Objective-C exception it raised, or nil. Swift cannot catch these:
/// AVFAudio raises one when the audio route changes at the wrong moment, and the app would end.
NSException *_Nullable RBCCatchException(NS_NOESCAPE void (^_Nonnull block)(void));
