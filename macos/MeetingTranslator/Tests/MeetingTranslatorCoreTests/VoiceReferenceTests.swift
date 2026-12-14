import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class VoiceReferenceTests: XCTestCase {
    func testCancelAndFailedSavePreservePreviousPair() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        func pair(_ expected: String) throws {
            let folder = VoiceReference.active(in: root)
            XCTAssertEqual(try String(contentsOf: folder.appending(path: "ref.txt"), encoding: .utf8), expected)
            XCTAssertEqual(try Data(contentsOf: folder.appending(path: "ref.wav")), Data(expected.utf8))
        }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for path in ["ref.txt", "ref.wav"] {
            try Data("original".utf8).write(to: root.appending(path: path))
        }
        let incomplete = try VoiceReference(root: root)
        try incomplete.prepare(transcript: "missing audio")
        XCTAssertThrowsError(try incomplete.save())
        incomplete.discard()
        try pair("original")

        for text in ["first", "second"] {
            let draft = try VoiceReference(root: root)
            try Data(text.utf8).write(to: draft.audio)
            try draft.prepare(transcript: text)
            try draft.save()
            draft.discard()
            try pair(text)
        }
        let cancelled = try VoiceReference(root: root)
        try Data("different".utf8).write(to: cancelled.audio)
        try cancelled.prepare(transcript: "different")
        cancelled.discard()
        try pair("second")
    }

    @MainActor
    func testPreviewWithNoSavedVoiceInDraftRoot() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MIMIVOX_TEST_CLONE"] == "1")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = try VoiceReference(root: root)
        let source = VoiceReference.active(in: InterpreterVoice.directory)
        try FileManager.default.copyItem(at: source.appending(path: "ref.wav"), to: draft.audio)
        try draft.prepare(transcript: String(contentsOf: source.appending(path: "ref.txt"), encoding: .utf8))
        let output = root.appending(path: "preview.wav")
        let voice = try LocalVoice(reference: draft.directory)
        defer { voice.stop() }
        try await voice.render("こんにちは。今、少しお時間ありますか？", to: output)
        XCTAssertGreaterThan(try Data(contentsOf: output).count, 44)
        XCTAssertFalse(VoiceReference.exists(at: root))
    }
}
