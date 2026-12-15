import Foundation
import Observation

struct EchoRuntime {
    let root: URL
    let resources: URL?

    static var current: Self {
        let root = ProcessInfo.processInfo.environment["MIMIVOX_ECHO_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? URL.applicationSupportDirectory.appending(path: "MimiVox/EchoMLX", directoryHint: .isDirectory)
        let bundle = Bundle.main.resourceURL
        let packaged = bundle.map { FileManager.default.fileExists(atPath: $0.appending(path: "echo_mlx/worker.py").path) } ?? false
        return Self(root: root, resources: packaged ? bundle : nil)
    }

    var python: URL { resources?.appending(path: "python/bin/python3") ?? root.appending(path: "env/bin/python") }
    var code: URL { resources?.appending(path: "echo_mlx") ?? root }

    func process(_ script: String) -> Process {
        let process = Process()
        process.executableURL = python
        process.currentDirectoryURL = root
        process.arguments = ["-I", "-B", "-u", code.appending(path: script).path, root.path]
        return process
    }
}

@MainActor @Observable
public final class EchoSetup {
    public static let shared = EchoSetup()
    private struct Asset: Decodable {
        let path: String
        let bytes: Int64
    }

    private let runtime: EchoRuntime
    private let assets: [Asset]
    private var child: Process?
    private var cancelled = false
    public private(set) var installed = false
    public private(set) var progress = 0.0
    public private(set) var error: String?
    public var downloading: Bool { child != nil }

    public convenience init() { self.init(runtime: .current) }

    init(runtime: EchoRuntime) {
        self.runtime = runtime
        let manifest = runtime.code.appending(path: "weights.json")
        assets = (try? JSONDecoder().decode([Asset].self, from: Data(contentsOf: manifest))) ?? []
        installed = assets.isEmpty
            ? runtime.resources == nil && FileManager.default.isExecutableFile(atPath: runtime.python.path)
            : assets.allSatisfy { size($0.path) == $0.bytes }
    }

    private func size(_ name: String) -> Int64 {
        let url = runtime.root.appending(path: "weights").appending(path: name)
        return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    public func cancel() {
        cancelled = true
        if let child, child.isRunning { child.terminate() }
    }

    public func download() async {
        guard !installed, !downloading else { return }
        error = nil
        cancelled = false
        guard !assets.isEmpty, FileManager.default.isExecutableFile(atPath: runtime.python.path) else {
            error = "Echo is missing from this build. Use the packaged MimiVox app."
            return
        }
        let process = runtime.process("download.py")
        child = process
        defer { child = nil }
        do {
            try FileManager.default.createDirectory(at: runtime.root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let total = assets.reduce(Int64(0)) { $0 + $1.bytes }
            try process.run()
            while process.isRunning {
                let bytes = assets.reduce(Int64(0)) { count, asset in
                    count + min(asset.bytes, max(size(asset.path), size(asset.path + ".part")))
                }
                progress = Double(bytes) / Double(total)
                try await Task.sleep(for: .milliseconds(300))
            }
            guard !cancelled else { return }
            installed = process.terminationStatus == 0 && assets.allSatisfy { size($0.path) == $0.bytes }
            if !installed {
                error = "Download failed. Check your connection and free disk space, then retry."
            }
        } catch is CancellationError {
            cancel()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
