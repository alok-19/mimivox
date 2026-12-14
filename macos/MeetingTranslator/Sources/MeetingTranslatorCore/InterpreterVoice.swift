import Foundation

public enum InterpreterVoice: String, CaseIterable, Sendable {
    case system = "Kyoko"
    case clone = "My voice (local, experimental)"

    static let directory = URL.applicationSupportDirectory
        .appending(path: "MimiVox/InterpreterVoice", directoryHint: .isDirectory)

    @MainActor
    public static var available: [Self] {
        InterpreterVoiceSetup.isInstalled && VoiceReference.exists(at: VoiceReference.active(in: directory))
            ? [.system, .clone] : [.system]
    }
}

@MainActor
final class LocalVoice {
    private let process = Process()
    private let requests = Pipe()
    private let responses = Pipe()
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")

    init(reference: URL? = nil) throws {
        let root = InterpreterVoice.directory
        process.executableURL = root.appending(path: "env/bin/python")
        guard let script = Bundle.module.url(forResource: "interpreter_voice", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let source = reference ?? VoiceReference.active(in: root)
        process.arguments = ["-I", script.path, file.path, root.path, source.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["HF_HUB_OFFLINE": "1"]) { _, new in new }
        process.standardInput = requests
        process.standardOutput = responses
        process.standardError = FileHandle.nullDevice
        let temporary = file
        process.terminationHandler = { _ in try? FileManager.default.removeItem(at: temporary) }
        try process.run()
        _ = fcntl(requests.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func render(_ text: String, to destination: URL) async throws {
        guard process.isRunning else { throw CocoaError(.executableLoad) }
        var data = try JSONEncoder().encode(text)
        data.append(10)
        try requests.fileHandleForWriting.write(contentsOf: data)
        for try await line in responses.fileHandleForReading.bytes.lines {
            try Task.checkCancellation()
            if line == "ready" {
                try FileManager.default.moveItem(at: file, to: destination)
                return
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    func stop() {
        try? requests.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}
