import AVFoundation
import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class EchoInterpreterTests: XCTestCase {
    @MainActor
    func testWorkerReturnsMultipleTurnsAndReportsErrors() async throws {
        let root = try fixture("""
        printf '{"ready":true}\n'
        while IFS= read -r request; do
            case "$request" in
                *'"voice":"invalid"'*) printf '{"error":"Unknown voice"}\n' ;;
                *'"voice":"system"'*) printf '{"english":"Good morning","japanese":"おはよう","wav":""}\n' ;;
                *'"samples":"AQIDBA=="'*) printf '{"english":"Hello","japanese":"こんにちは","wav":"UklGRg=="}\n' ;;
                *) printf '{"error":"Expected audio samples"}\n' ;;
            esac
        done
        """)
        defer { try? FileManager.default.removeItem(at: root) }

        let interpreter = EchoInterpreter(root: root)
        defer { interpreter.stop() }
        try await interpreter.start()
        let samples = Data([1, 2, 3, 4])
        let turn = try await interpreter.interpret(samples, voice: "live")
        XCTAssertEqual(turn.english, "Hello")
        XCTAssertEqual(turn.japanese, "こんにちは")
        XCTAssertEqual(turn.wav, Data("RIFF".utf8))

        do {
            _ = try await interpreter.interpret(samples, voice: "invalid")
            XCTFail("Expected the worker's error.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Unknown voice")
        }

        let system = try await interpreter.interpret(samples, voice: "system")
        XCTAssertEqual(system.japanese, "おはよう")
        XCTAssertTrue(system.wav.isEmpty)
    }

    @MainActor
    func testStreamingWorkerDeliversTextBeforeAudioChunksAndBuildsWAV() async throws {
        let root = try fixture("""
        printf '{"ready":true}\n'
        while IFS= read -r request; do
            printf '{"type":"text","english":"Hello","japanese":"こんにちは"}\n'
            printf '{"type":"audio","pcm":"AAAAgAAAAD8="}\n'
            printf '{"type":"audio","pcm":"AAAAPwAAAEA="}\n'
            printf '{"type":"done"}\n'
        done
        """)
        defer { try? FileManager.default.removeItem(at: root) }

        let interpreter = EchoInterpreter(root: root)
        defer { interpreter.stop() }
        try await interpreter.start()

        var events: [String] = []
        var receivedPCM = Data()
        let nonEmpty = try await interpreter.interpret(
            Data([1, 2, 3, 4]),
            voice: "live",
            onText: { en, ja in
                events.append("text:\(en):\(ja)")
            },
            onAudio: { pcm in
                events.append("audio:\(pcm.count)")
                receivedPCM.append(pcm)
            }
        )
        XCTAssertTrue(nonEmpty)
        XCTAssertEqual(events, ["text:Hello:こんにちは", "audio:8", "audio:8"])
        XCTAssertEqual(receivedPCM.count, 16)

        let turn = try await interpreter.interpret(Data([1, 2, 3, 4]), voice: "live")
        XCTAssertEqual(turn.english, "Hello")
        XCTAssertEqual(turn.japanese, "こんにちは")
        XCTAssertEqual(turn.wav.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(turn.wav.dropFirst(8).prefix(4), Data("WAVE".utf8))
        XCTAssertEqual(turn.wav.count, 44 + 16)
    }

    @MainActor
    func testCancelWhileWorkerStarts() async throws {
        let root = try fixture("""
        IFS= read -r request
        """)
        defer { try? FileManager.default.removeItem(at: root) }

        let interpreter = EchoInterpreter(root: root)
        let start = Task { try await interpreter.start() }
        await Task.yield()
        start.cancel()
        do {
            try await start.value
            XCTFail("Expected the startup task to cancel.")
        } catch is CancellationError {
            return
        }
    }

    @MainActor
    func testStopDuringPendingTurnAllowsRestart() async throws {
        let root = try fixture("""
        printf '{"ready":true}\n'
        IFS= read -r request
        touch received
        IFS= read -r next_request
        """)
        defer { try? FileManager.default.removeItem(at: root) }

        let interpreter = EchoInterpreter(root: root)
        defer { interpreter.stop() }
        try await interpreter.start()
        let pending = Task { try await interpreter.interpret(Data([1, 2, 3, 4]), voice: "live") }
        let received = root.appending(path: "received").path
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: received), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: received))
        interpreter.stop()
        do {
            _ = try await pending.value
            XCTFail("Expected the pending turn to cancel.")
        } catch is CancellationError {
            try await interpreter.start()
        }
    }

    @MainActor
    func testInstalledEchoTranslatesEnglishToJapanese() async throws {
        guard let path = ProcessInfo.processInfo.environment["MIMIVOX_TEST_ECHO_WAV"] else {
            throw XCTSkip("Set MIMIVOX_TEST_ECHO_WAV to the public Echo test fixture to run the model.")
        }
        let sample = URL(fileURLWithPath: path)
        let file = try AVAudioFile(forReading: sample)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        let samples = Data(buffer: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))

        let interpreter = EchoInterpreter()
        defer { interpreter.stop() }
        try await interpreter.start()
        let turn = try await interpreter.interpret(samples, voice: "live")
        XCTAssertTrue(turn.english.localizedCaseInsensitiveContains("second shot"), turn.english)
        XCTAssertTrue(turn.japanese.contains("チャンス"), turn.japanese)
        XCTAssertGreaterThan(turn.wav.count, 24_000)
        XCTAssertEqual(turn.wav.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(turn.wav.dropFirst(8).prefix(4), Data("WAVE".utf8))
    }

    private func fixture(_ source: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let executable = root.appending(path: "env/bin/python")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(("#!/bin/sh\n" + source + "\n").utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data().write(to: root.appending(path: "worker.py"))
        return root
    }
}
