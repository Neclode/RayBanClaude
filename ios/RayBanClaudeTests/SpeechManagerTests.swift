import XCTest
@testable import RayBanClaude

@MainActor
final class SpeechManagerTests: XCTestCase {
    private var world: FakeAudioWorld!
    private var speech: SpeechManager!

    override func setUp() async throws {
        world = FakeAudioWorld()
        speech = SpeechManager(hardware: world.hardware, speakingBase: 0.3)
        speech.wakeWordEnabled = true
    }

    private func standby() async throws {
        speech.enterStandby()
        try await waitUntil("standby") { self.speech.listenMode == .standby && self.world.microphone.isRunning }
        world.mustStayAwake = true
    }

    func testReplyIsAudibleAndListeningComesBackWithoutAGap() async throws {
        try await standby()
        var finished = false
        speech.onSpeechFinished = { [weak speech] in
            finished = true
            speech?.enterStandby()
        }
        speech.speak("The build is green.")
        try await waitUntil("listening after the reply") { finished && self.world.microphone.isRunning && self.speech.listenMode == .standby }
        XCTAssertEqual(world.spoken.map(\.audible), [true])
        XCTAssertGreaterThan(world.microphone.failedStarts, 0, "the route change was not simulated")
        XCTAssertEqual(world.gaps, [])
        XCTAssertFalse(world.awake.isOn, "the recorder has to end once the microphone runs")
    }

    func testFollowUpQuestionSurvivesTheRouteChange() async throws {
        try await standby()
        speech.setPauseThreshold(0.05)
        var heard: String?
        speech.onSpeechPause = { heard = $0 }
        speech.onSpeechFinished = { [weak speech] in try? speech?.startListening(mode: .command, noSpeechTimeout: 5) }
        speech.speak("Done.")
        try await waitUntil("follow-up listening") { self.speech.listenMode == .command && self.world.say("and the tests") }
        try await waitUntil("follow-up heard") { heard == "and the tests" }
        XCTAssertEqual(world.gaps, [])
    }

    func testRouteThatNeverSettlesEndsListeningInsteadOfHanging() async throws {
        world.failuresPerSwitch = 1000
        var stopped = false
        speech.onListeningStopped = { _ in stopped = true }
        try speech.startListening(mode: .command, noSpeechTimeout: 5)
        try await waitUntil("listening given up") { stopped }
        XCTAssertNil(speech.listenMode)
    }

    func testReplyWhoseEndIsNeverReportedDoesNotBlockTheApp() async throws {
        try await standby()
        world.voiceHangs = true
        speech.onSpeechFinished = { [weak speech] in speech?.enterStandby() }
        speech.speak("Hm")
        try await waitUntil("standby after a hanging reply") { !self.speech.isSpeaking && self.world.microphone.isRunning }
    }

    func testStopByVoiceWorksWithThePhoneMicrophone() async throws {
        for sound in [SoundMethod.musicPhoneMic, .phoneMic] {
            world = FakeAudioWorld()
            world.audio.sound = sound
            world.replyDuration = 5
            speech = SpeechManager(hardware: world.hardware)
            speech.wakeWordEnabled = true
            try await standby()
            var stopped = false
            speech.onBargeInStop = { stopped = true }
            speech.speak("A long explanation follows here.")
            try await waitUntil("\(sound): listening for stop") { self.speech.listenMode == .bargeIn && self.world.say("stop") }
            try await waitUntil("\(sound): stopped") { stopped && !self.speech.isSpeaking }
            XCTAssertEqual(world.spoken.map(\.audible), [true], "\(sound)")
            XCTAssertEqual(world.gaps, [], "\(sound)")
        }
    }

    func testPhoneMicrophoneNeverSwitchesTheConnection() async throws {
        world.audio.sound = .phoneMic
        try await standby()
        let failed = world.microphone.failedStarts
        speech.onSpeechFinished = { [weak speech] in speech?.enterStandby() }
        speech.speak("One.")
        try await waitUntil("standby") { !self.speech.isSpeaking && self.speech.listenMode == .standby }
        XCTAssertEqual(world.microphone.failedStarts, failed)
        XCTAssertEqual(world.gaps, [])
    }
}
