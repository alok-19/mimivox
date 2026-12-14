import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class InterpreterVoiceSetupTests: XCTestCase {
    @MainActor
    func testInstallRetriesIncompleteDownloadAndPreservesRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "voice setup \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let reference = root.appending(path: "ref.wav")
        let original = Data([0, 1, 2])
        try original.write(to: reference)
        let uv = root.appending(path: "uv")
        try writeExecutable(
            #"""
            #!/bin/sh
            set -eu
            case "$1" in
            venv)
                mkdir -p "$4/bin"
                cat > "$4/bin/python" <<'PY'
            #!/bin/sh
            set -eu
            model="$4"
            mkdir -p "$model/speech_tokenizer"
            touch "$model/model.safetensors"
            [ -f "$model/../retry" ] || exit 1
            for file in config.json generation_config.json merges.txt model.safetensors.index.json preprocessor_config.json tokenizer_config.json vocab.json speech_tokenizer/config.json speech_tokenizer/configuration.json speech_tokenizer/model.safetensors speech_tokenizer/preprocessor_config.json; do
                touch "$model/$file"
            done
            PY
                chmod +x "$4/bin/python"
                ;;
            pip) [ "$5" = "mlx-audio==0.6.10" ] ;;
            *) exit 1 ;;
            esac
            """#, to: uv
        )
        let setup = InterpreterVoiceSetup(root: root) { uv }
        do {
            try await setup.install()
            XCTFail("A failed model download must not report success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("download the voice model"))
        }
        XCTAssertFalse(InterpreterVoiceSetup.isInstalled(at: root))
        try Data().write(to: root.appending(path: "retry"))
        try await setup.install()
        XCTAssertTrue(InterpreterVoiceSetup.isInstalled(at: root))
        XCTAssertEqual(try Data(contentsOf: reference), original)

        let offline = InterpreterVoiceSetup(root: root) { nil }
        try await offline.install()
    }

    @MainActor
    func testCancelStopsAnInstallInProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "voice setup \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let uv = root.appending(path: "uv")
        try writeExecutable(
            #"""
            #!/bin/sh
            touch "$4.started"
            exec /bin/sleep 60
            """#, to: uv
        )
        let marker = root.appending(path: "env.started")
        let setup = InterpreterVoiceSetup(root: root) { uv }
        let install = Task { try await setup.install() }
        defer { install.cancel() }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        setup.cancel()
        do {
            try await install.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(InterpreterVoiceSetup.isInstalled(at: root))
    }

    private func writeExecutable(_ script: String, to url: URL) throws {
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}
