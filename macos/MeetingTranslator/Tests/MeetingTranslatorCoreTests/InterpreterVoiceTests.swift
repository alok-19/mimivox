import AVFoundation
@testable import MeetingTranslatorCore
import XCTest

final class InterpreterVoiceTests: XCTestCase {
    @MainActor
    func testMissingRouteDoesNotPlayOnDefaultDevice() async {
        let output = InterpreterOutput()
        do {
            try await output.speak("こんにちは。", outputID: "nonexistent-\(UUID())")
            XCTFail("A missing output device must not play speech.")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    @MainActor
    func testStreamingPCMRejectsMissingRoute() {
        let output = InterpreterOutput()
        let pcm = Data(count: 480 * MemoryLayout<Float>.stride)
        XCTAssertThrowsError(try output.enqueuePCM(pcm, outputID: "nonexistent-\(UUID())") { _ in })
    }

    @MainActor
    func testLocalVoiceRendersConsecutiveTurns() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MIMIVOX_TEST_CLONE"] == "1")
        let voice = try LocalVoice()
        defer { voice.stop() }
        for text in ["聞こえますか？", "今日の会議は午後三時からです。"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try await voice.render(text, to: url)
            let file = try AVAudioFile(forReading: url)
            XCTAssertGreaterThan(file.length, 0)
        }
    }
}
