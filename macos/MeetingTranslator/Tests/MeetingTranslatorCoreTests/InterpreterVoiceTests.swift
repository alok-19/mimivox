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
    func testQueuedPCMChunksPlayToTheEndBeforeInactive() async throws {
        guard let device = InterpreterOutput.monitorDevices().first else {
            throw XCTSkip("No hardware output device.")
        }
        let output = InterpreterOutput()
        defer { output.stop() }
        let seconds = 0.5
        let silence = Data(count: Int(24_000 * seconds) * MemoryLayout<Float>.stride)
        let inactive = expectation(description: "playback finished")
        var queued: ContinuousClock.Instant?
        var remaining = Duration.zero
        let onState: @MainActor @Sendable (Bool) -> Void = { active in
            guard !active, let queued else { return }
            remaining = queued.duration(to: .now)
            inactive.fulfill()
        }
        try output.enqueuePCM(silence, outputID: device.id, onStateChange: onState)
        try output.enqueuePCM(silence, outputID: device.id, onStateChange: onState)
        // Timed from here, so the time a restarted audio engine takes does not count as playback.
        queued = .now
        await fulfillment(of: [inactive], timeout: 5)
        XCTAssertGreaterThan(remaining, .seconds(seconds * 2 * 0.9), "A queued chunk was cut off.")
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
