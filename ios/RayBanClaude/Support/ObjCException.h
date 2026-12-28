#import <AVFAudio/AVFAudio.h>

// AVFAudio raises an Objective-C exception when the audio route changes at the wrong moment ("Failed to create
// tap due to format mismatch"). Swift cannot catch it, and it must not even pass through Swift code – so these
// calls are made here. Each returns nil on success, otherwise the reason.

NS_ASSUME_NONNULL_BEGIN

NSString *_Nullable RBCInstallInputTap(AVAudioEngine *engine, AVAudioFormat *_Nullable format, AVAudioNodeTapBlock block);
NSString *_Nullable RBCStartEngine(AVAudioEngine *engine);
NSString *_Nullable RBCStopEngine(AVAudioEngine *engine);

NS_ASSUME_NONNULL_END
