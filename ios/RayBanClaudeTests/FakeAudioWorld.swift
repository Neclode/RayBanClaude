import AVFoundation
import XCTest
@testable import RayBanClaude

/// Glasses, Bluetooth route, microphone and ears of a user – simulated, with the behaviour seen on the real ones:
/// - switching between call and music mode stops the recording, and starting it fails for a moment (crash in build 15)
/// - in call mode a reply is silent on the glasses (build 13)
/// - an app that records nothing is suspended when it is off screen
@MainActor
final class FakeAudioWorld {
    enum Route { case idle, call, music }
    struct Spoken {
        let text: String
        var audible: Bool
    }

    var glassesConnected = true
    /// So many microphone starts fail after every switch of the route
    var failuresPerSwitch = 3
    /// iOS never reports the end of a reply
    var voiceHangs = false
    var replyDuration = 0.03

    fileprivate(set) var spoken: [Spoken] = []
    /// Moments in which nothing was recording although the app has to stay awake
    private(set) var gaps: [String] = []
    /// Set once the app has started listening
    var mustStayAwake = false

    let microphone = FakeMicrophone()
    let recognizer = FakeRecognizer()
    let voice = FakeVoice()
    let awake = FakeAwake()
    let audio = FakeAudio()

    init() {
        microphone.world = self
        voice.world = self
        awake.world = self
        audio.world = self
    }

    var hardware: SpeechHardware {
        SpeechHardware(microphone: microphone, recognizer: recognizer, voice: voice, keepAwake: awake, audio: audio)
    }

    var texts: [String] { spoken.map(\.text) }

    /// The user says something; false if nobody is listening
    @discardableResult
    func say(_ text: String) -> Bool {
        guard microphone.isRunning, let update = recognizer.update else { return false }
        update(text, false, false)
        return true
    }

    fileprivate func recordingChanged(_ what: String) {
        // iOS reacts to the state after the current step, not to every line of code
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mustStayAwake, !self.microphone.isRunning, !self.awake.isOn else { return }
            self.gaps.append(what)
        }
    }
}

@MainActor
final class FakeMicrophone: Microphone {
    weak var world: FakeAudioWorld?
    var onRouteChange: (() -> Void)?
    private(set) var isRunning = false
    var failuresLeft = 0
    private(set) var failedStarts = 0

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        guard !isRunning else { return }
        guard failuresLeft == 0 else {
            failuresLeft -= 1
            failedStarts += 1
            throw SpeechError.inputNotReady("format mismatch")
        }
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        world?.recordingChanged("microphone stopped")
    }

    /// iOS stops the recording because the route changed
    func routeSwitched(failures: Int) {
        failuresLeft = failures
        guard isRunning else { return }
        isRunning = false
        DispatchQueue.main.async { [weak self] in self?.onRouteChange?() }
    }
}

@MainActor
final class FakeRecognizer: Recognizer {
    var isAvailable = true
    let isOnDevice = true
    private(set) var update: ((String?, Bool, Bool) -> Void)?
    func setLanguage(_ code: String) {}
    func begin(onUpdate: @escaping @MainActor (String?, Bool, Bool) -> Void) { update = onUpdate }
    func end() { update = nil }
    nonisolated func append(_ buffer: AVAudioPCMBuffer) {}
}

@MainActor
final class FakeVoice: Voice {
    weak var world: FakeAudioWorld?
    var onFinished: (() -> Void)?
    private var number = 0
    private(set) var isTalking = false

    func speak(_ text: String, language: String) {
        guard let world else { return }
        number += 1
        let mine = number
        isTalking = true
        world.spoken.append(.init(text: text, audible: !world.glassesConnected || world.audio.route == .music))
        guard !world.voiceHangs else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + world.replyDuration) { [weak self] in
            guard let self, self.number == mine, self.isTalking else { return }
            self.isTalking = false
            self.onFinished?()
        }
    }

    func stop() { isTalking = false }

    func routeSwitched(to route: FakeAudioWorld.Route) {
        guard let world, isTalking, world.glassesConnected, route != .music, let last = world.spoken.indices.last else { return }
        world.spoken[last].audible = false
    }
}

@MainActor
final class FakeAwake: KeepAwake {
    weak var world: FakeAudioWorld?
    private(set) var isOn = false
    private(set) var stopsAfter: Double?
    func start() { isOn = true; stopsAfter = nil }
    func stop() {
        isOn = false
        world?.recordingChanged("keep-awake recorder stopped")
    }
    func stop(after seconds: Double) { stopsAfter = seconds }
}

final class FakeAudio: AudioRouting {
    weak var world: FakeAudioWorld?
    var sound: SoundMethod = .music
    private(set) var route: FakeAudioWorld.Route = .idle

    var isBluetoothConnected: Bool { MainActor.assumeIsolated { world?.glassesConnected == true } }
    func configureForVoiceChat() throws { go(to: sound == .phoneMic ? .music : .call) }
    func configureForGlassesPlayback() throws { go(to: .music) }

    private func go(to new: FakeAudioWorld.Route) {
        guard new != route else { return }
        route = new
        MainActor.assumeIsolated {
            guard let world, world.glassesConnected else { return }
            world.microphone.routeSwitched(failures: world.failuresPerSwitch)
            world.voice.routeSwitched(to: new)
        }
    }
}

struct TimedOut: Error, CustomStringConvertible { let description: String }

extension XCTestCase {
    @MainActor
    func waitUntil(_ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line,
                   _ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
        throw TimedOut(description: what)
    }
}
