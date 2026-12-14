import Foundation

@MainActor
public final class InterpreterVoiceSetup {
    private enum SetupError: LocalizedError {
        case missingUV
        case alreadyInstalling
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .missingUV:
                "Install uv to download the local voice engine. See docs.astral.sh/uv."
            case .alreadyInstalling:
                "The local voice engine is already being installed."
            case .failed(let step):
                "Could not \(step). Check your internet connection and available disk space, then try again."
            }
        }
    }

    private static let modelFiles = [
        "config.json", "generation_config.json", "merges.txt", "model.safetensors",
        "model.safetensors.index.json", "preprocessor_config.json", "tokenizer_config.json", "vocab.json",
        "speech_tokenizer/config.json", "speech_tokenizer/configuration.json",
        "speech_tokenizer/model.safetensors", "speech_tokenizer/preprocessor_config.json",
    ]

    private let root: URL
    private let resolveUV: () -> URL?
    private var installing = false
    private var cancelled = false
    private var process: Process?

    public convenience init() {
        self.init(root: InterpreterVoice.directory, resolveUV: Self.findUV)
    }

    init(root: URL, resolveUV: @escaping () -> URL?) {
        self.root = root
        self.resolveUV = resolveUV
    }

    public static var isInstalled: Bool {
        isInstalled(at: InterpreterVoice.directory)
    }

    static func isInstalled(at root: URL) -> Bool {
        let files = FileManager.default
        return files.isExecutableFile(atPath: root.appending(path: "env/bin/python").path)
            && modelFiles.allSatisfy { files.fileExists(atPath: root.appending(path: "model/\($0)").path) }
    }

    public func install() async throws {
        try Task.checkCancellation()
        guard !Self.isInstalled(at: root) else { return }
        guard !installing else { throw SetupError.alreadyInstalling }
        guard let uv = resolveUV() else { throw SetupError.missingUV }
        installing = true
        cancelled = false
        defer { installing = false }

        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let environment = root.appending(path: "env")
        let python = environment.appending(path: "bin/python")
        if !FileManager.default.isExecutableFile(atPath: python.path) {
            try await run(uv, ["venv", "--python", "3.12", environment.path], step: "set up Python")
        }
        try await run(uv, ["pip", "install", "--python", python.path, "mlx-audio==0.6.10"], step: "install MLX Audio")
        let download = """
            import sys
            from huggingface_hub import snapshot_download
            snapshot_download(
                "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit",
                revision="0d6bb6fe33f92d47a507e23b9148940e8366ab5b", local_dir=sys.argv[1],
            )
            """
        try await run(python, ["-I", "-c", download, root.appending(path: "model").path], step: "download the voice model")
        guard Self.isInstalled(at: root) else { throw SetupError.failed("finish installing the voice engine") }
    }

    public func cancel() {
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    private func run(_ executable: URL, _ arguments: [String], step: String) async throws {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.environment = ProcessInfo.processInfo.environment.merging(["HF_HUB_DISABLE_IMPLICIT_TOKEN": "1"]) {
            _, new in new
        }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        process = child
        defer { process = nil }

        let status: Int32
        do {
            status = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    child.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                    do {
                        try child.run()
                    } catch {
                        child.terminationHandler = nil
                        continuation.resume(throwing: error)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    if self?.process === child { self?.cancel() }
                }
            }
        } catch {
            throw SetupError.failed(step)
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard status == 0 else { throw SetupError.failed(step) }
    }

    private static func findUV() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let search = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/uv" }
        let candidates = [environment["UV_EXECUTABLE"]].compactMap { $0 }
            + [home.appending(path: ".local/bin/uv").path, home.appending(path: ".cargo/bin/uv").path,
               "/opt/homebrew/bin/uv", "/usr/local/bin/uv"] + search
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }
}
