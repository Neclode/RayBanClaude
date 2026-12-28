import AVFoundation
import Foundation
import Speech

// What SpeechManager needs from iOS. The tests put simulated parts in here, because a simulator has
// neither glasses nor changing Bluetooth routes.

@MainActor
protocol Microphone: AnyObject {
    var isRunning: Bool { get }
    /// Glasses connected/disconnected, phone call, switch between music and call mode: recording has stopped
    var onRouteChange: (() -> Void)? { get set }
    /// Throws while the route is changing – try again a moment later
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    func stop()
}

@MainActor
protocol Recognizer: AnyObject {
    var isAvailable: Bool { get }
    var isOnDevice: Bool { get }
    func setLanguage(_ code: String)
    /// `onUpdate` gets the text so far, whether it is final, and whether recognition has ended
    func begin(onUpdate: @escaping @MainActor (_ text: String?, _ isFinal: Bool, _ ended: Bool) -> Void)
    func end()
    nonisolated func append(_ buffer: AVAudioPCMBuffer)
}

@MainActor
protocol Voice: AnyObject {
    /// Finished naturally (not after `stop`)
    var onFinished: (() -> Void)? { get set }
    func speak(_ text: String, language: String)
    func stop()
}

/// Keeps the app from being suspended while the microphone is off
@MainActor
protocol KeepAwake: AnyObject {
    func start()
    func stop()
    func stop(after seconds: Double)
}

protocol AudioRouting: AnyObject {
    var sound: SoundMethod { get set }
    /// Glasses or headset connected
    var isBluetoothConnected: Bool { get }
    func configureForVoiceChat() throws
    func configureForGlassesPlayback() throws
}

@MainActor
struct SpeechHardware {
    let microphone: any Microphone
    let recognizer: any Recognizer
    let voice: any Voice
    let keepAwake: any KeepAwake
    let audio: any AudioRouting

    static func system() -> SpeechHardware {
        SpeechHardware(microphone: SystemMicrophone(), recognizer: AppleRecognizer(), voice: AppleVoice(),
                       keepAwake: KeepAwakeRecorder(), audio: AudioSessionManager.shared)
    }
}

// MARK: - Microphone

/// Recording runs continuously (also with the iPhone locked) – only the recognition switches.
/// It used to be stopped after every sentence; in the background iOS then won't let it restart.
@MainActor
final class SystemMicrophone: Microphone {
    var onRouteChange: (() -> Void)?
    private var engine = AVAudioEngine()
    private var tapInstalled = false

    var isRunning: Bool { tapInstalled && engine.isRunning }

    init() {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            let changed = (note.object as? AVAudioEngine).map(ObjectIdentifier.init)
            Task { @MainActor in
                guard let self, changed == ObjectIdentifier(self.engine) else { return }
                AppLog.shared.add("mic", "route changed, recording stopped by iOS")
                self.onRouteChange?()
            }
        }
    }

    /// With the format of the active route (iPhone 48 kHz, glasses/HFP 8–16 kHz)
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        guard !isRunning else { return }
        do {
            if !tapInstalled {
                try Self.installTap(on: engine.inputNode, format: engine.inputNode.outputFormat(forBus: 0), onBuffer: onBuffer)
                tapInstalled = true
            }
            try Self.catchingExceptions { [engine] in
                engine.prepare()
                try engine.start()
            }
            AppLog.shared.add("mic", "started, \(Int(engine.inputNode.outputFormat(forBus: 0).sampleRate)) Hz")
        } catch {
            AppLog.shared.add("mic", "start failed: \(error.localizedDescription)")
            // An engine that failed once can keep the format of the old route – begin with a new one
            stop()
            engine = AVAudioEngine()
            throw error
        }
    }

    func stop() {
        guard tapInstalled || engine.isRunning else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    /// While the route is changing the node's two rates differ, and `installTap` raises an exception (crash in build 15)
    static func installTap(on node: AVAudioNode, format: AVAudioFormat, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        guard format.channelCount > 0, format.sampleRate > 0 else { throw SpeechError.inputNotReady("no input") }
        try catchingExceptions {
            node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in onBuffer(buffer) }
        }
    }

    /// Turns an Objective-C exception into a Swift error – otherwise it ends the app
    static func catchingExceptions(_ work: () throws -> Void) throws {
        var failure: Error?
        let exception = RBCCatchException {
            do { try work() } catch { failure = error }
        }
        if let exception { throw SpeechError.inputNotReady(exception.reason ?? exception.name.rawValue) }
        if let failure { throw SpeechError.inputNotReady(failure.localizedDescription) }
    }
}

// MARK: - Speech recognition (Apple, on-device when possible)

@MainActor
final class AppleRecognizer: Recognizer {
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private nonisolated let sink = RecognitionSink()

    var isAvailable: Bool { recognizer?.isAvailable == true }
    var isOnDevice: Bool { recognizer?.supportsOnDeviceRecognition == true }

    func setLanguage(_ code: String) {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: code))
    }

    func begin(onUpdate: @escaping @MainActor (String?, Bool, Bool) -> Void) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = WakeWord.contextualStrings
        request.requiresOnDeviceRecognition = isOnDevice // Privacy: speech does not leave the iPhone
        self.request = request
        sink.set(request)
        task = recognizer?.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let ended = error != nil
            Task { @MainActor in onUpdate(text, isFinal, ended) }
        }
    }

    func end() {
        sink.set(nil) // recording continues but no longer goes to any recognition
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
    }

    nonisolated func append(_ buffer: AVAudioPCMBuffer) { sink.append(buffer) }
}

/// Passes the audio buffers of the continuous recording on to the currently active recognition.
/// Called from the audio thread – hence a lock instead of the main actor.
final class RecognitionSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        lock.unlock()
        current?.append(buffer)
    }
}

// MARK: - Voice (free, built into the iPhone)

@MainActor
final class AppleVoice: NSObject, Voice, AVSpeechSynthesizerDelegate {
    var onFinished: (() -> Void)?
    private let synthesizer = AVSpeechSynthesizer()
    private var current: ObjectIdentifier?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, language: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestVoice(for: language)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        current = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    func stop() {
        current = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    /// Best installed voice for the language (Premium > Enhanced > Standard)
    private static func bestVoice(for code: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == code }
        return voices.first { $0.quality == .premium }
            ?? voices.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: code)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finished = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.current == finished else { return }
            self.current = nil
            self.onFinished?()
        }
    }
}

// MARK: - Staying awake

/// Records into nowhere while the microphone is off: an app in the background that stops recording is
/// suspended and may not start again. AVAudioRecorder copes with route changes, unlike a tap on AVAudioEngine.
@MainActor
final class KeepAwakeRecorder: KeepAwake {
    private var recorder: AVAudioRecorder?
    private var stopTask: Task<Void, Never>?

    func start() {
        stopTask?.cancel()
        stopTask = nil
        guard recorder?.isRecording != true else { return }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]
        recorder = try? AVAudioRecorder(url: URL(fileURLWithPath: "/dev/null"), settings: settings)
        let started = recorder?.record() == true
        AppLog.shared.add("awake", started ? "recorder on" : "recorder did NOT start")
    }

    func stop() {
        stopTask?.cancel()
        stopTask = nil
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        AppLog.shared.add("awake", "recorder off")
    }

    func stop(after seconds: Double) {
        stopTask?.cancel()
        stopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
}
