import AVFoundation
import XCTest
@testable import RayBanClaude

/// The crash of build 15 with Apple's real audio engine: AVFAudio raises an Objective-C exception
/// ("Failed to create tap due to format mismatch"), which ends an app that does not catch it.
@MainActor
final class MicrophoneTests: XCTestCase {
    private func engineWithInput() throws -> (engine: AVAudioEngine, rate: Double) {
        let engine = AVAudioEngine()
        let rate = engine.inputNode.inputFormat(forBus: 0).sampleRate
        try XCTSkipIf(rate == 0, "this Mac has no audio input")
        return (engine, rate)
    }

    func testFormatOfTheOldRouteBecomesAnError() throws {
        let (engine, rate) = try engineWithInput()
        let old = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate == 16_000 ? 48_000 : 16_000, channels: 1))
        for _ in 1...20 { // a route change can take several attempts
            XCTAssertThrowsError(try SystemMicrophone.installTap(on: engine, format: old) { _ in }) { error in
                XCTAssertTrue(error.localizedDescription.contains("format mismatch"), error.localizedDescription)
            }
        }
    }

    func testSecondTapBecomesAnError() throws {
        let (engine, _) = try engineWithInput()
        try SystemMicrophone.installTap(on: engine) { _ in }
        XCTAssertThrowsError(try SystemMicrophone.installTap(on: engine) { _ in })
    }

    func testMicrophoneStartsStopsAndStartsAgain() throws {
        _ = try engineWithInput()
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default)
        let microphone = SystemMicrophone()
        for _ in 1...5 {
            try microphone.start { _ in }
            XCTAssertTrue(microphone.isRunning)
            microphone.stop()
            XCTAssertFalse(microphone.isRunning)
        }
    }
}
