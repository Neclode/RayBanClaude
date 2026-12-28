import Foundation
import Speech
import AVFoundation

// MARK: - Audio playback

@MainActor
final class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    /// Plays in the existing voice chat session – no switching to `.playback`
    /// (that broke the Bluetooth route on the glasses).
    func play(data: Data, completion: @escaping () -> Void) {
        stop()
        do {
            try AudioSessionManager.shared.configureForVoiceChat()
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            self.player = player
            self.completion = completion
            if !player.play() { finish() }
        } catch {
            print("[Audio] Playback failed: \(error)")
            completion()
        }
    }

    /// Cancels without triggering the completion callback (otherwise listening would start twice).
    func stop() {
        completion = nil
        player?.stop()
        player = nil
    }

    private func finish() {
        let done = completion
        completion = nil
        player = nil
        done?()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.finish() }
    }
}

// MARK: - Speech input and output

/// Listening mode: standby (waits for “Hey Claude”/“Claudi”), command (records the sentence) or
/// barge-in (while Claude is speaking: only “stop” or the wake word get through).
enum ListenMode: Equatable {
    case standby
    case command
    case bargeIn
}

@MainActor
final class SpeechManager: NSObject, ObservableObject {
    @Published private(set) var transcribedText: String = ""
    @Published private(set) var listenMode: ListenMode?
    @Published private(set) var isSpeaking: Bool = false

    var isListening: Bool { listenMode != nil }

    /// Recognized command after a speech pause
    var onSpeechPause: ((String) -> Void)?
    /// Wake word recognized – the command is now being recorded
    var onWakeWord: (() -> Void)?
    /// Speech output finished naturally (not on cancellation)
    var onSpeechFinished: (() -> Void)?
    /// The user said “stop” while Claude was speaking – speech is already cut off
    var onBargeInStop: (() -> Void)?
    /// Command listening ended without a command (error, timeout, nothing said)
    var onListeningStopped: ((String?) -> Void)?

    /// Wake word active? Then it returns to standby after every command.
    var wakeWordEnabled = false
    /// Keep listening while Claude speaks, so “stop” or “Hey Claude” can interrupt
    var bargeInEnabled = true
    /// The current reply is played over the glasses in music mode
    private var speaksOverGlasses = false
    /// Words of the reply currently being spoken – the microphone may pick them up from the speakers
    private var spokenWords: Set<String> = []

    private let microphone: any Microphone
    private let recognizer: any Recognizer
    private let voice: any Voice
    private let keepAwake: any KeepAwake
    let audio: any AudioRouting
    private var languageCode: String = ClaudeConfig.defaultLanguage

    private var silenceTimer: Timer?
    private var noSpeechTimer: Timer?
    private var standbyRefreshTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    private var pauseHandled = false
    /// Command came via the wake word → only the part after it counts
    private var viaWakeWord = false
    /// Every recognition session gets a number – callbacks from old sessions are ignored
    private var generation = 0
    private var standbyRetries = 0
    private var standbySince = Date.distantPast
    /// Waiting time of the current command listening, for a restart after a route change
    private var commandTimeout: TimeInterval?
    private var commandRetries = 0
    /// Ends a reply whose end iOS never reported
    private var speakingGuard: Task<Void, Never>?

    /// Restart standby regularly: recognition via Apple's servers is limited to about a minute;
    /// on-device the limit doesn't apply – then less often (otherwise the text grows endlessly, and in the
    /// background every restart is more likely to fail)
    private let standbyRefreshInterval: TimeInterval = 50
    private let onDeviceStandbyRefreshInterval: TimeInterval = 240
    /// How long to wait for the command after the wake word
    private let wakeCommandTimeout: TimeInterval = 7
    /// A Bluetooth route settles within a second or two – until then, starting the microphone fails
    private let retryDelay: TimeInterval = 0.3
    private let maxCommandRetries = 15
    /// Standby that ran this long was fine: the next restart is quick again
    private let healthyStandby: TimeInterval = 10
    /// Slow speech is about ten characters per second, plus a pause for Bluetooth
    private let speakingBase: Double
    private let speakingPerCharacter = 0.12

    init(hardware: SpeechHardware? = nil, speakingBase: Double = 15) {
        let hardware = hardware ?? .system()
        microphone = hardware.microphone
        recognizer = hardware.recognizer
        voice = hardware.voice
        keepAwake = hardware.keepAwake
        audio = hardware.audio
        self.speakingBase = speakingBase
        super.init()
        voice.onFinished = { [weak self] in self?.finishSpeaking() }
        microphone.onRouteChange = { [weak self] in self?.routeChanged() }
        setLanguage(languageCode)
    }

    // MARK: Settings

    /// Language for recognition and voice (used to be fixed to English – German was not understood).
    func setLanguage(_ code: String) {
        languageCode = code
        recognizer.setLanguage(code)
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }

    func requestAuthorization() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech == .authorized && mic
    }

    // MARK: Listening (Apple speech recognition, on-device when possible)

    /// Waits for the wake word. Without the wake word setting, it just stops.
    func enterStandby() {
        guard wakeWordEnabled, !isSpeaking else {
            stopListening()
            return
        }
        do {
            try startListening(mode: .standby)
        } catch {
            scheduleStandbyRestart()
        }
    }

    /// - Parameter noSpeechTimeout: If no word comes within this time, listening ends (e.g. after an answer).
    func startListening(mode: ListenMode = .command, noSpeechTimeout: TimeInterval? = nil) throws {
        if isSpeaking && mode != .bargeIn { stopSpeaking() }
        stopListening()

        guard recognizer.isAvailable else { throw SpeechError.recognizerUnavailable(languageCode) }
        if mode == .command { commandTimeout = noSpeechTimeout }
        do {
            try startMicrophone()
        } catch where mode == .command && commandRetries < maxCommandRetries {
            retryCommand()
            return
        }
        commandRetries = 0

        generation += 1
        let session = generation
        pauseHandled = false
        viaWakeWord = false
        transcribedText = ""
        listenMode = mode

        if mode == .standby {
            standbySince = Date()
            let interval = recognizer.isOnDevice ? onDeviceStandbyRefreshInterval : standbyRefreshInterval
            standbyRefreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == session, self.listenMode == .standby else { return }
                    self.enterStandby()
                }
            }
        } else if let noSpeechTimeout {
            startNoSpeechTimer(noSpeechTimeout, session: session)
        }

        recognizer.begin { [weak self] text, isFinal, ended in
            guard let self, self.generation == session, self.listenMode != nil else { return }
            if let text { self.handleTranscript(text, isFinal: isFinal) }
            if ended && !self.pauseHandled { self.handleRecognitionEnd() }
        }
    }

    /// The route is still changing (the glasses switch between music and call mode after every reply):
    /// the user is already being listened to as far as they know, so keep trying quietly.
    private func retryCommand() {
        commandRetries += 1
        listenMode = .command
        keepAwake.start()
        let session = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self, self.generation == session, self.listenMode == .command else { return }
            do {
                try self.startListening(mode: .command, noSpeechTimeout: self.commandTimeout)
            } catch {
                self.commandRetries = 0
                AppLog.shared.add("listen", "gave up after \(self.maxCommandRetries) attempts: \(error.localizedDescription)")
                self.stopListening()
                self.onListeningStopped?(nil)
            }
        }
    }

    func stopListening() {
        generation += 1 // discard in-flight callbacks
        silenceTimer?.invalidate()
        silenceTimer = nil
        noSpeechTimer?.invalidate()
        noSpeechTimer = nil
        standbyRefreshTimer?.invalidate()
        standbyRefreshTimer = nil
        recognizer.end() // recording continues but no longer goes to any recognition
        listenMode = nil
        transcribedText = ""
    }

    // MARK: Recording (runs continuously while listening)

    /// Start recording if it isn't running yet
    private func startMicrophone() throws {
        if speaksOverGlasses { try audio.configureForGlassesPlayback() } else { try audio.configureForVoiceChat() }
        try microphone.start { [recognizer] buffer in recognizer.append(buffer) }
        keepAwake.stop() // the real recording has taken over
    }

    /// Release the microphone completely (no wake word, app disconnected) – the orange dot disappears too
    func releaseMicrophone() {
        stopListening()
        microphone.stop()
        keepAwake.stop()
    }

    /// The PC is gone but may come back: stay awake off screen for a while, otherwise iOS suspends the app
    /// and it cannot reconnect.
    func stayAwake(minutes: Double) {
        guard minutes > 0 else { return }
        keepAwake.start()
        keepAwake.stop(after: minutes * 60)
    }

    /// Route or format changed – set up recording again and continue where we left off
    private func routeChanged() {
        let mode = listenMode
        let nothingHeard = transcribedText.isEmpty
        microphone.stop()
        switch mode {
        case .standby: enterStandby()
        case .command:
            guard nothingHeard else { return handleRecognitionEnd() }
            stopListening()
            retryCommand()
        case .bargeIn:
            stopListening()
            guard speaksOverGlasses else { break }
            keepAwake.start()
            listenForInterruption()
        case nil: break
        }
    }

    private func handleTranscript(_ text: String, isFinal: Bool) {
        switch listenMode {
        case .standby:
            standbyRetries = 0
            // Nothing is shown in standby – only listening for the wake word
            guard let command = WakeWord.command(in: text) else { return }
            listenMode = .command
            viaWakeWord = true
            standbyRefreshTimer?.invalidate()
            standbyRefreshTimer = nil
            Chime.shared.play()
            onWakeWord?()
            transcribedText = command
            if command.isEmpty {
                startNoSpeechTimer(wakeCommandTimeout, session: generation)
            } else {
                resetSilenceTimer()
            }
        case .command:
            noSpeechTimer?.invalidate()
            noSpeechTimer = nil
            transcribedText = viaWakeWord ? (WakeWord.command(in: text) ?? text) : text
            guard !transcribedText.isEmpty else { return }
            resetSilenceTimer()
            if isFinal { handlePause() }
        case .bargeIn:
            if let command = WakeWord.command(in: text) {
                // “Hey Claude …” while speaking: cut the reply off and take the new command
                stopSpeaking(keepListening: true)
                listenMode = .command
                viaWakeWord = true
                Chime.shared.play()
                onWakeWord?()
                transcribedText = command
                if command.isEmpty {
                    startNoSpeechTimer(wakeCommandTimeout, session: generation)
                } else {
                    resetSilenceTimer()
                }
            } else if VoiceCommand.saysStop(text, whileSpeaking: spokenWords) {
                stopSpeaking()
                onBargeInStop?()
            }
        case nil:
            break
        }
    }

    /// Recognition ended (error, silence, Apple's time limit)
    private func handleRecognitionEnd() {
        if listenMode == .standby {
            scheduleStandbyRestart()
            return
        }
        if listenMode == .bargeIn {
            stopListening()
            return
        }
        let heard = transcribedText
        stopListening()
        onListeningStopped?(heard.isEmpty ? nil : heard)
    }

    /// Restart standby with a growing pause if recognition fails repeatedly
    private func scheduleStandbyRestart() {
        if listenMode == .standby, Date().timeIntervalSince(standbySince) > healthyStandby { standbyRetries = 0 }
        stopListening()
        if !microphone.isRunning { keepAwake.start() } // off screen, a pause without recording would suspend the app
        standbyRetries += 1
        let delay = min(retryDelay * Double(standbyRetries), 5.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.listenMode == nil, !self.isSpeaking, self.wakeWordEnabled else { return }
            self.enterStandby()
        }
    }

    private func startNoSpeechTimer(_ timeout: TimeInterval, session: Int) {
        noSpeechTimer?.invalidate()
        noSpeechTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == session, self.transcribedText.isEmpty else { return }
                self.stopListening()
                self.onListeningStopped?(nil)
            }
        }
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        let session = generation
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == session else { return }
                self.handlePause()
            }
        }
    }

    /// Pause or final result – passed on only ONCE per utterance (used to be doubled at times).
    private func handlePause() {
        guard !pauseHandled, listenMode == .command else { return }
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pauseHandled = true
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: Speaking

    /// Speech output with the free, built-in iPhone voice. While it speaks, the microphone keeps
    /// listening for “stop” and the wake word (barge-in).
    func speak(_ text: String) {
        stopSpeaking()
        isSpeaking = true
        spokenWords = Set(VoiceCommand.words(in: text))
        // Over the glasses a reply plays like music (see configureForGlassesPlayback); their microphone is off meanwhile
        speaksOverGlasses = audio.isBluetoothConnected && audio.sound != .call
        AppLog.shared.add("speak", "\(text.count) characters, \(speaksOverGlasses ? "glasses, \(audio.sound.rawValue)" : "call mode or iPhone")")
        if speaksOverGlasses {
            stopListening()
            if audio.sound != .phoneMic { microphone.stop() }
            if !microphone.isRunning { keepAwake.start() }
            try? audio.configureForGlassesPlayback()
        } else {
            try? audio.configureForVoiceChat()
        }
        voice.speak(text, language: languageCode)
        guardSpeaking(text)
        listenForInterruption()
    }

    private func listenForInterruption() {
        guard bargeInEnabled, isSpeaking, !speaksOverGlasses || audio.sound != .music else { return }
        do {
            try startListening(mode: .bargeIn)
        } catch {
            guard speaksOverGlasses else { return }
            // The switch to music mode takes a moment
            let session = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
                guard let self, self.generation == session, self.speaksOverGlasses else { return }
                self.listenForInterruption()
            }
        }
    }

    /// iOS does not always report the end of a reply (glasses folded, phone call) – the app would stay on “Speaking” for good
    private func guardSpeaking(_ text: String) {
        let limit = speakingBase + Double(text.count) * speakingPerCharacter
        speakingGuard = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isSpeaking else { return }
            AppLog.shared.add("speak", "no end reported after \(Int(limit)) s – going on")
            self.voice.stop()
            self.finishSpeaking()
        }
    }

    /// - Parameter keepListening: the running recognition goes on (the wake word interrupted the reply)
    func stopSpeaking(keepListening: Bool = false) {
        speakingGuard?.cancel()
        AudioDataPlayer.shared.stop()
        voice.stop()
        isSpeaking = false
        speaksOverGlasses = false
        if !keepListening && listenMode == .bargeIn { stopListening() }
    }

    /// `keepAwake` goes on until the next listening has the microphone or it is released
    private func finishSpeaking() {
        guard isSpeaking else { return }
        speakingGuard?.cancel()
        isSpeaking = false
        speaksOverGlasses = false
        AppLog.shared.add("speak", "finished")
        if listenMode == .bargeIn { stopListening() }
        onSpeechFinished?()
    }
}

enum SpeechError: LocalizedError {
    case recognizerUnavailable(String)
    case inputNotReady(String)

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable(let code):
            return "Speech recognition for \(code) is not available – check the language in Settings"
        case .inputNotReady(let reason):
            return "Microphone not ready yet (\(reason))"
        }
    }
}
