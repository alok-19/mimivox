import AVFoundation
import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class InterpreterRecordingTests: XCTestCase {
    func testCapsRecordingAndWritesMonoPCM16() throws {
        let draft = InterpreterRecordingDraft()
        let input = tone(seconds: 11)
        XCTAssertEqual(input.withUnsafeBufferPointer { draft.append($0) }, 10)
        XCTAssertNil(input.withUnsafeBufferPointer { draft.append($0) })

        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try draft.writeWAV(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 24_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.fileFormat.commonFormat, .pcmFormatInt16)
        XCTAssertEqual(file.length, 240_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(channel[23], input[23], accuracy: 0.0001)
    }

    func testRejectsReferenceWithoutEnoughAudibleSpeech() throws {
        try checkRejected(.short, input: tone(seconds: 4))
        try checkRejected(.quiet, input: [Float](repeating: 0, count: 120_000))
        try checkRejected(.quiet, input: tone(seconds: 1) + [Float](repeating: 0, count: 96_000))
        try checkRejected(.clipping, input: [Float](repeating: 1, count: 120_000))
    }

    private func checkRejected(_ error: InterpreterRecordingError, input: [Float]) throws {
        let draft = InterpreterRecordingDraft()
        input.withUnsafeBufferPointer { draft.append($0) }
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try draft.writeWAV(to: url)) {
            XCTAssertEqual($0 as? InterpreterRecordingError, error)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    private func temporaryWAV() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    }

    private func tone(seconds: Int) -> [Float] {
        (0..<(24_000 * seconds)).map { 0.15 * sin(Float($0) * .pi * 2 * 220 / 24_000) }
    }
}
