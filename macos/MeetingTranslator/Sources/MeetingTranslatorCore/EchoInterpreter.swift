import Foundation

public struct EchoTurn: Decodable, Sendable {
    public let english: String
    public let japanese: String
    public let wav: Data
}

@MainActor
public final class EchoInterpreter {
    private struct Request: Encodable, Sendable {
        let samples: Data
        let voice: String
    }

    private struct WorkerError: LocalizedError, Decodable {
        let error: String
        var errorDescription: String? { error }
    }

    private struct Ready: Decodable {
        let ready: Bool
    }

    @MainActor
    private final class Worker {
        private let process: Process
        private let stdin = Pipe()
        private let stdout = Pipe()
        private let replies = AsyncStream<Data>.makeStream()
        private var pending = Data()
        var ready = false
        var inFlight = false

        init(runtime: EchoRuntime) throws {
            process = runtime.process("worker.py")
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.standardError
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            let continuation = replies.continuation
            stdout.fileHandleForReading.readabilityHandler = { handle in
                let bytes = handle.availableData
                if bytes.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(bytes)
                }
            }
            do {
                try process.run()
            } catch {
                stop()
                throw error
            }
        }

        func send(_ request: Request) async throws {
            let input = stdin.fileHandleForWriting
            try await Task.detached(priority: .userInitiated) {
                var json = try JSONEncoder().encode(request)
                json.append(0x0a)
                try input.write(contentsOf: json)
            }.value
        }

        func receive<T: Decodable & Sendable>(_ type: T.Type) async throws -> T {
            var chunks = replies.stream.makeAsyncIterator()
            var newline = pending.firstIndex(of: 0x0a)
            while newline == nil {
                guard let chunk = await chunks.next() else {
                    try Task.checkCancellation()
                    throw WorkerError(error: "The Echo MLX worker exited. Start Interpreter again.")
                }
                let offset = pending.endIndex
                pending.append(chunk)
                newline = pending[offset...].firstIndex(of: 0x0a)
            }
            guard let newline else { throw CancellationError() }
            let line = Data(pending.prefix(upTo: newline))
            pending.removeSubrange(...newline)
            return try await Task.detached(priority: .userInitiated) {
                let decoder = JSONDecoder()
                if let error = try? decoder.decode(WorkerError.self, from: line) {
                    throw error
                }
                return try decoder.decode(type, from: line)
            }.value
        }

        func stop() {
            replies.continuation.finish()
            stdout.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
        }
    }

    private let runtime: EchoRuntime
    private var worker: Worker?

    public init() { runtime = .current }
    init(root: URL) { runtime = EchoRuntime(root: root, resources: nil) }

    public func start() async throws {
        try Task.checkCancellation()
        if let worker {
            guard worker.ready else { throw WorkerError(error: "Echo MLX is already starting.") }
            return
        }
        guard FileManager.default.isExecutableFile(atPath: runtime.python.path),
              FileManager.default.isReadableFile(atPath: runtime.code.appending(path: "worker.py").path) else {
            throw WorkerError(error: "Echo MLX is not installed. Download it in Interpreter and try again.")
        }
        let worker = try Worker(runtime: runtime)
        self.worker = worker
        do {
            let ready = try await withTaskCancellationHandler {
                try await worker.receive(Ready.self)
            } onCancel: {
                Task { @MainActor in self.stop(worker) }
            }
            try Task.checkCancellation()
            guard ready.ready, self.worker === worker else { throw CancellationError() }
            worker.ready = true
        } catch {
            stop(worker)
            throw error
        }
    }

    public func interpret(_ samples: Data, voice: String) async throws -> EchoTurn {
        try Task.checkCancellation()
        guard let worker, worker.ready else { throw WorkerError(error: "Start Echo MLX before translating.") }
        guard !worker.inFlight else { throw WorkerError(error: "Echo MLX is already translating.") }
        worker.inFlight = true
        defer { worker.inFlight = false }
        do {
            let turn = try await withTaskCancellationHandler {
                try await worker.send(Request(samples: samples, voice: voice))
                return try await worker.receive(EchoTurn.self)
            } onCancel: {
                Task { @MainActor in self.stop(worker) }
            }
            try Task.checkCancellation()
            guard self.worker === worker else { throw CancellationError() }
            return turn
        } catch {
            try Task.checkCancellation()
            guard self.worker === worker else { throw CancellationError() }
            throw error
        }
    }

    public func stop() {
        if let worker { stop(worker) }
    }

    private func stop(_ worker: Worker) {
        guard self.worker === worker else { return }
        self.worker = nil
        worker.stop()
    }
}
