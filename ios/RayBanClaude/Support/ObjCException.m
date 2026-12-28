#import "ObjCException.h"

static NSString *reasonOf(NSException *exception) {
    return exception.reason ?: exception.name;
}

NSString *RBCInstallInputTap(AVAudioEngine *engine, AVAudioFormat *format, AVAudioNodeTapBlock block) {
    @try {
        AVAudioInputNode *input = engine.inputNode;
        AVAudioFormat *active = format ?: [input outputFormatForBus:0];
        if (active.sampleRate <= 0 || active.channelCount == 0) return @"no input";
        [input installTapOnBus:0 bufferSize:4096 format:active block:block];
        return nil;
    } @catch (NSException *exception) {
        return reasonOf(exception);
    }
}

NSString *RBCStartEngine(AVAudioEngine *engine) {
    @try {
        NSError *error = nil;
        [engine prepare];
        return [engine startAndReturnError:&error] ? nil : (error.localizedDescription ?: @"unknown error");
    } @catch (NSException *exception) {
        return reasonOf(exception);
    }
}

NSString *RBCStopEngine(AVAudioEngine *engine) {
    @try {
        [engine stop];
        [engine.inputNode removeTapOnBus:0];
        return nil;
    } @catch (NSException *exception) {
        return reasonOf(exception);
    }
}
