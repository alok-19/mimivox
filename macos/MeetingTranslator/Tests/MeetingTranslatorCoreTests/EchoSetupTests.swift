import Foundation
@testable import MeetingTranslatorCore
import XCTest

final class EchoSetupTests: XCTestCase {
    @MainActor
    func testIncompleteInstallCanRetryAndSurvivesRestart() async throws {
        let fm = FileManager.default
        let bundle = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let runtime = EchoRuntime(root: bundle.appending(path: "User Data"), resources: bundle)
        defer { try? fm.removeItem(at: bundle) }
        for dir in [runtime.code, runtime.python.deletingLastPathComponent()] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try #"[{"path":"model","bytes":4}]"#.write(
            to: runtime.code.appending(path: "weights.json"), atomically: true, encoding: .utf8)
        let script = """
        #!/bin/sh
        set -eu
        mkdir -p "$5/weights"
        cd "$5/weights"
        if [ ! -f model.part ]; then
            printf ab > model.part
            exit 1
        fi
        printf cd >> model.part
        mv model.part model
        """
        try script.write(to: runtime.python, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.python.path)
        let setup = EchoSetup(runtime: runtime)
        await setup.download()
        XCTAssertFalse(setup.installed)
        XCTAssertNotNil(setup.error)
        await setup.download()
        XCTAssertNil(setup.error)
        XCTAssertTrue(setup.installed)
        XCTAssertTrue(EchoSetup(runtime: runtime).installed)
    }
}
