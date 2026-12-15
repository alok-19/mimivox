import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class InterpreterInputTests: XCTestCase {
    func testArbitraryTapSizesPreserveSamples() {
        let audio = (0..<4608).map(Float.init)
        var buffer = InterpreterFrames()
        let frames = audio.withUnsafeBufferPointer { data in
            stride(from: 0, to: data.count, by: 523).flatMap { i in
                buffer.append(UnsafeBufferPointer(rebasing: data[i..<min(i+523, data.count)]))
            }
        }
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames.reduce(Data(), +), audio.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    func testQuietWordsFollowedByLoudRoomNoise() {
        var turns = InterpreterTurns()
        let quiet = block(0.0001)
        let noise = block(0.009)
        let silent = [0.01, 0.02, 0.01]
        let spoken = [0.81, 0.9, 0.93]
        for _ in 0..<10 { XCTAssertNil(turns.append(noise, scores: silent)) }
        XCTAssertFalse(turns.detecting)
        for _ in 0..<5 { XCTAssertNil(turns.append(quiet, scores: spoken)) }
        XCTAssertTrue(turns.detecting)
        for _ in 0..<3 { XCTAssertNil(turns.append(noise, scores: silent)) }
        for _ in 0..<5 { XCTAssertNil(turns.append(quiet, scores: spoken)) }
        for _ in 0..<4 { XCTAssertNil(turns.append(noise, scores: silent)) }
        let result = turns.append(noise, scores: silent)
        XCTAssertNotNil(result)
        XCTAssertFalse(turns.detecting)
        XCTAssertNil(turns.append(noise, scores: silent))
    }

    func testLongTurnsAreBounded() {
        var turns = InterpreterTurns()
        let audio = block(0.04)
        for _ in 0..<62 {
            XCTAssertNil(turns.append(audio, scores: [1, 1, 1]))
        }
        XCTAssertEqual(turns.append(audio, scores: [1, 1, 1])?.count, 189 * 512 * 4)
    }

    func testLongSpeechSplitsOnBriefClausePause() {
        var turns = InterpreterTurns()
        let spoken = [0.85, 0.9, 0.88]
        let silent = [0.01, 0.02, 0.01]
        for _ in 0..<26 {
            XCTAssertNil(turns.append(block(0.04), scores: spoken))
        }
        XCTAssertNil(turns.append(block(0.001), scores: silent))
        let split = turns.append(block(0.001), scores: silent)
        XCTAssertNotNil(split)
        XCTAssertFalse(turns.detecting)
    }

    private func block(_ value: Float) -> Data {
        Array(repeating: value, count: 1536).withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
