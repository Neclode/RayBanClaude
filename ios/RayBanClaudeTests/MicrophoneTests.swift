import AVFoundation
import XCTest
@testable import RayBanClaude

/// The crash of build 15 with Apple's real audio engine: AVFAudio raises an Objective-C exception,
/// which ends an app that does not catch it.
@MainActor
final class MicrophoneTests: XCTestCase {
    func testExceptionFromTheAudioEngineBecomesAnError() throws {
        let node = AVAudioEngine().mainMixerNode
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        try SystemMicrophone.installTap(on: node, format: format) { _ in }
        // A second tap on the same bus is one of the mistakes AVFAudio answers with an exception
        XCTAssertThrowsError(try SystemMicrophone.installTap(on: node, format: format) { _ in }) { error in
            print("[Test] caught: \(error.localizedDescription)")
        }
    }

    func testFormatOfTheOldRouteBecomesAnError() throws {
        let engine = AVAudioEngine()
        let current = engine.inputNode.inputFormat(forBus: 0)
        try XCTSkipIf(current.sampleRate == 0, "this Mac has no audio input")
        let old = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: current.sampleRate == 16_000 ? 48_000 : 16_000, channels: 1))
        XCTAssertThrowsError(try SystemMicrophone.installTap(on: engine.inputNode, format: old) { _ in }) { error in
            print("[Test] caught: \(error.localizedDescription)")
        }
    }
}
