import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class InterpreterInputTests: XCTestCase {
    func testKeepsOnsetAndWaitsThroughShortPause() {
        var detector = InterpreterTurns()
        let first = silence(0.4) + tone(0.4) + silence(0.35) + tone(0.4)
        XCTAssertTrue(feed(first, to: &detector).isEmpty)

        let turns = feed(silence(0.65), to: &detector)
        XCTAssertEqual(turns.count, 1)
        guard let turn = turns.first else { return }
        let audio = turn.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let expectedLength = Int((0.24 + 0.4 + 0.35 + 0.4 + 0.24) * 16_000)
        XCTAssertLessThan(abs(audio.count - expectedLength), 641)
        let onset = audio.firstIndex { abs($0) > 0.01 }
        XCTAssertNotNil(onset)
        XCTAssertGreaterThan(onset ?? 0, 3_000)
        XCTAssertTrue(feed(silence(1), to: &detector).isEmpty)
    }

    func testDiscardsBriefSoundAndBoundsContinuousSpeech() {
        var detector = InterpreterTurns()
        XCTAssertTrue(feed(tone(0.06) + silence(1), to: &detector).isEmpty)
        let turns = feed(tone(20), to: &detector)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns.first?.count, 18 * 16_000 * MemoryLayout<Float>.size)
        XCTAssertEqual(feed(silence(1), to: &detector).count, 1)
    }

    private func feed(_ audio: [Float], to detector: inout InterpreterTurns) -> [Data] {
        audio.withUnsafeBufferPointer { buffer in
            stride(from: 0, to: buffer.count, by: 523).flatMap { start in
                detector.append(UnsafeBufferPointer(
                    rebasing: buffer[start..<min(buffer.count, start + 523)]
                ))
            }
        }
    }

    private func silence(_ seconds: Double) -> [Float] {
        Array(repeating: 0, count: Int(16_000 * seconds))
    }

    private func tone(_ seconds: Double) -> [Float] {
        (0..<Int(16_000 * seconds)).map { 0.03 * Float(sin(2 * Double.pi * 170 * Double($0) / 16_000)) }
    }
}
