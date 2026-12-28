import XCTest
@testable import RayBanClaude

/// The whole app logic against the real channel server (channel/test/sim-rig.ts plays Claude):
/// wake word → question → PC → reply → listening again. Only microphone, voice and Bluetooth are simulated.
@MainActor
final class SessionLoopTests: XCTestCase {
    private var world: FakeAudioWorld!
    private var app: SessionViewModel!
    private static let control = "http://localhost:18902"

    override func setUp() async throws {
        world = FakeAudioWorld()
        try await start()
    }

    override func tearDown() async throws {
        app?.disconnect()
        app = nil
    }

    // MARK: Helpers

    @discardableResult
    private func rig(_ path: String, _ body: [String: Any]? = nil) async throws -> Any {
        var request = URLRequest(url: URL(string: Self.control + path)!)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    }

    private func start(grace: Double = 20, speakingBase: Double = 15, pause: Double = 0.1) async throws {
        world.mustStayAwake = false // disconnecting on purpose may let the app sleep
        app?.disconnect()
        try await rig("/settings", ["dropGraceSeconds": grace]) // the PC decides, its settings arrive on connect
        var config = ClaudeConfig()
        config.gatewayHost = "localhost"
        config.gatewayPort = 18901
        config.channelToken = try await rig("/token") as? String ?? ""
        config.speechPauseThreshold = pause
        app = SessionViewModel(config: config, speechManager: SpeechManager(hardware: world.hardware, speakingBase: speakingBase), tuning: AppTuning())
        await app.connect()
        try await waitUntil("connected and in standby") { self.app.state == .standby && self.world.microphone.isRunning }
        world.mustStayAwake = true
    }

    /// Says it with the wake word, or without while the app is waiting for a follow-up
    private func ask(_ question: String) async throws {
        try await waitUntil("somebody listens to “\(question)”") {
            switch self.app.speechManager.listenMode {
            case .command: return self.world.say(question)
            case .standby: return self.world.say("Hey Claude, \(question)")
            default: return false
            }
        }
    }

    private func answered(_ question: String, timeout: TimeInterval = 8) async throws {
        try await waitUntil("answer to “\(question)”", timeout: timeout) {
            self.world.texts.contains { $0.contains("Answer to:") && $0.contains(question) } && !self.app.speechManager.isSpeaking
        }
    }

    private func heardByClaude(_ question: String) async throws -> Int {
        ((try await rig("/heard") as? [String]) ?? []).filter { $0.contains(question) }.count
    }

    private var said: [String] { world.texts }

    // MARK: Tests

    func testFiftyQuestionsInARow() async throws {
        for number in 1...50 {
            try await ask("question number \(number) please")
            try await answered("question number \(number) please")
        }
        XCTAssertEqual(world.spoken.count, 50)
        XCTAssertTrue(world.spoken.allSatisfy(\.audible))
        XCTAssertEqual(world.gaps, [], "the app would have been suspended in a pocket")
        XCTAssertGreaterThan(world.microphone.failedStarts, 50, "the route changes were not simulated")
    }

    func testConnectionDropsWhileClaudeIsThinking() async throws {
        try await ask("slowly think about drops")
        try await waitUntil("question arrived") { try await self.heardByClaude("slowly think about drops") == 1 }
        try await rig("/drop?ms=1500", [:])
        try await answered("slowly think about drops", timeout: 12)
        XCTAssertFalse(said.contains(SessionViewModel.unreachableAnnouncement))
        XCTAssertEqual(said.filter { $0.contains("slowly think about drops") }.count, 1)
        XCTAssertEqual(world.gaps, [])
    }

    func testQuestionAskedDuringADrop() async throws {
        try await rig("/drop?ms=2500", [:])
        try await waitUntil("app noticed the drop") { !self.app.isConnected }
        try await ask("anything new from the gap")
        try await answered("anything new from the gap", timeout: 15)
        let count = try await heardByClaude("anything new from the gap")
        XCTAssertEqual(count, 1)
        XCTAssertFalse(said.contains(SessionViewModel.unreachableAnnouncement))
    }

    func testLongOutageIsSaidOnceAndTheAppStaysAwakeAndComesBack() async throws {
        try await start(grace: 1)
        try await rig("/drop?ms=5000", [:])
        try await waitUntil("outage announced") { self.said.contains(SessionViewModel.unreachableAnnouncement) }
        try await waitUntil("announcement over") { !self.app.speechManager.isSpeaking }
        XCTAssertTrue(world.awake.isOn)
        XCTAssertEqual(world.awake.stopsAfter, 600)
        try await waitUntil("standby after the outage", timeout: 20) { self.app.state == .standby && self.world.microphone.isRunning }
        try await ask("back again")
        try await answered("back again")
        XCTAssertEqual(said.filter { $0 == SessionViewModel.unreachableAnnouncement }.count, 1)
        XCTAssertEqual(world.gaps, [])
    }

    func testOutageDuringRepliesLetsThemFinishAndKeepsTheAppAwake() async throws {
        try await start(grace: 1)
        world.replyDuration = 1.5
        try await rig("/say", ["text": "First part."])
        try await rig("/say", ["text": "Second part."])
        try await waitUntil("speaking") { self.app.speechManager.isSpeaking }
        try await rig("/drop?ms=7000", [:])
        let expected = ["First part.", "Second part.", SessionViewModel.unreachableAnnouncement]
        try await waitUntil("all spoken", timeout: 12) { self.said == expected && !self.app.speechManager.isSpeaking }
        XCTAssertTrue(world.awake.isOn)
        world.replyDuration = 0.03
        try await waitUntil("standby after the outage", timeout: 20) { self.app.state == .standby && self.world.microphone.isRunning }
        XCTAssertEqual(said, expected)
        XCTAssertEqual(world.gaps, [])
    }

    func testAnswersFinishedWhileThePhoneWasAwayAreAllSpoken() async throws {
        world.replyDuration = 0.3
        try await rig("/drop?ms=2000", [:])
        try await waitUntil("app noticed the drop") { !self.app.isConnected }
        try await rig("/say", ["text": "The tests are green."])
        try await rig("/say", ["text": "The build is done."])
        try await waitUntil("both spoken", timeout: 15) { self.said.count == 2 && !self.app.speechManager.isSpeaking }
        XCTAssertEqual(said, ["The tests are green.", "The build is done."])
        XCTAssertTrue(world.spoken.allSatisfy(\.audible))
    }

    func testApprovalAskedDuringADropIsReadOutAndConfirmed() async throws {
        try await rig("/drop?ms=2000", [:])
        try await waitUntil("app noticed the drop") { !self.app.isConnected }
        try await rig("/ask", ["id": "tbxkw", "text": "Delete the build folder."])
        try await waitUntil("read out", timeout: 15) { self.said.contains { $0.hasPrefix("Delete the build folder.") } }
        try await waitUntil("listening for confirm") { self.app.speechManager.listenMode == .command && self.world.say("confirm") }
        try await waitUntil("allowed") { (try await self.rig("/verdicts") as? [String: String])?["tbxkw"] == "allow" }
    }

    func testAnApprovalThatWasNotReadOutYetCannotBeConfirmed() async throws {
        try await start(pause: 1.5)
        try await waitUntil("listening") { self.world.say("Hey Claude, confirm") } // the user is in mid-sentence …
        try await rig("/ask", ["id": "tbxkz", "text": "Push to GitHub."])          // … when the request arrives
        try await waitUntil("read out") { self.said.contains { $0.hasPrefix("Push to GitHub.") } }
        let early = (try await rig("/verdicts") as? [String: String])?["tbxkz"]
        XCTAssertNil(early, "answered before it was read out")
        try await waitUntil("listening for confirm") { self.app.speechManager.listenMode == .command && self.world.say("no thanks") }
        try await waitUntil("denied") { (try await self.rig("/verdicts") as? [String: String])?["tbxkz"] == "deny" }
    }

    func testPhoneCallDuringAReply() async throws {
        world.replyDuration = 2
        try await rig("/say", ["text": "This gets interrupted."])
        try await waitUntil("speaking") { self.app.speechManager.isSpeaking }
        world.mustStayAwake = false // the phone app has the audio now
        NotificationCenter.default.post(name: .audioInterruptionBegan, object: nil)
        try await waitUntil("quiet") { !self.app.speechManager.isSpeaking }
        world.replyDuration = 0.03
        NotificationCenter.default.post(name: .audioInterruptionEnded, object: nil)
        try await waitUntil("said again") { self.said == ["This gets interrupted.", "This gets interrupted."] && !self.app.speechManager.isSpeaking }
        try await ask("after the call")
        try await answered("after the call")
    }

    func testGlassesDisappearInTheMiddleOfAReply() async throws {
        try await start(speakingBase: 0.5)
        world.voiceHangs = true
        try await rig("/say", ["text": "Cut off."])
        try await waitUntil("speaking") { self.app.speechManager.isSpeaking }
        world.glassesConnected = false
        try await waitUntil("not stuck on speaking", timeout: 10) { !self.app.speechManager.isSpeaking }
        world.voiceHangs = false
        try await ask("still there without glasses")
        try await answered("still there without glasses")
    }

    func testSoundMethodIsSwitchedFromThePC() async throws {
        for sound in SoundMethod.allCases.reversed() {
            try await rig("/settings", ["sound": sound.rawValue])
            try await waitUntil("\(sound) arrived") { self.app.tuning.sound == sound && self.world.audio.sound == sound }
            try await ask("sound check \(sound.rawValue)")
            try await answered("sound check \(sound.rawValue)")
        }
        XCTAssertEqual(world.gaps, [])
    }

    func testLogReachesThePCWithoutTheWordsOfTheUser() async throws {
        try await ask("my secret pineapple")
        try await answered("my secret pineapple")
        try await waitUntil("log on the PC") { (try await self.rig("/app-log") as? String)?.contains("ask: 19 characters") == true }
        let log = try await rig("/app-log") as? String ?? ""
        XCTAssertFalse(log.contains("pineapple"))
    }
}
