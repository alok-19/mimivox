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

    private struct StreamReply: Decodable {
        let type: String?
        let english: String?
        let japanese: String?
        let wav: Data?
        let pcm: Data?
        let empty: Bool?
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
                    throw WorkerError(error: "The Echo MLX worker exited. Turn interpretation on again.")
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
            throw WorkerError(error: "Echo MLX is not installed. Download it from Interpret in Live and try again.")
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
        var english = ""
        var japanese = ""
        var legacyWav: Data?
        var pcm = Data()
        let nonEmpty = try await runInterpret(
            samples,
            voice: voice,
            onText: { en, ja in
                english = en
                japanese = ja
            },
            onAudio: { chunk in
                pcm.append(chunk)
            },
            onLegacyWav: { wav in
                legacyWav = wav
            }
        )
        guard nonEmpty else { return EchoTurn(english: "", japanese: "", wav: Data()) }
        let wav = legacyWav ?? (pcm.isEmpty ? Data() : Self.floatWAV(pcm: pcm, sampleRate: 24_000))
        return EchoTurn(english: english, japanese: japanese, wav: wav)
    }

    @discardableResult
    public func interpret(
        _ samples: Data,
        voice: String,
        onText: @MainActor @Sendable (String, String) -> Void,
        onAudio: @MainActor @Sendable (Data) -> Void
    ) async throws -> Bool {
        try await runInterpret(
            samples,
            voice: voice,
            onText: onText,
            onAudio: onAudio,
            onLegacyWav: { _ in }
        )
    }

    private func runInterpret(
        _ samples: Data,
        voice: String,
        onText: @MainActor @Sendable (String, String) -> Void,
        onAudio: @MainActor @Sendable (Data) -> Void,
        onLegacyWav: @MainActor @Sendable (Data) -> Void
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard let worker, worker.ready else { throw WorkerError(error: "Start Echo MLX before translating.") }
        guard !worker.inFlight else { throw WorkerError(error: "Echo MLX is already translating.") }
        worker.inFlight = true
        defer { worker.inFlight = false }
        do {
            let nonEmpty = try await withTaskCancellationHandler {
                try await worker.send(Request(samples: samples, voice: voice))
                while true {
                    let reply = try await worker.receive(StreamReply.self)
                    try Task.checkCancellation()
                    guard self.worker === worker else { throw CancellationError() }
                    switch reply.type {
                    case "text":
                        onText(reply.english ?? "", reply.japanese ?? "")
                    case "audio":
                        if let chunk = reply.pcm, !chunk.isEmpty {
                            onAudio(chunk)
                        }
                    case "done":
                        return !(reply.empty ?? false)
                    case nil:
                        let en = reply.english ?? ""
                        let ja = reply.japanese ?? ""
                        if !en.isEmpty || !ja.isEmpty {
                            onText(en, ja)
                        }
                        if let wav = reply.wav {
                            onLegacyWav(wav)
                        }
                        return !en.isEmpty && !ja.isEmpty
                    default:
                        break
                    }
                }
            } onCancel: {
                Task { @MainActor in self.stop(worker) }
            }
            try Task.checkCancellation()
            guard self.worker === worker else { throw CancellationError() }
            return nonEmpty
        } catch {
            try Task.checkCancellation()
            guard self.worker === worker else { throw CancellationError() }
            throw error
        }
    }

    private static func floatWAV(pcm: Data, sampleRate: UInt32) -> Data {
        let dataSize = UInt32(pcm.count)
        let riffSize = UInt32(36) + dataSize
        var header = Data()
        header.reserveCapacity(44 + pcm.count)
        header.append(contentsOf: "RIFF".utf8)
        appendLE(&header, riffSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(&header, UInt32(16))       // PCM fmt chunk size
        appendLE(&header, UInt16(3))        // IEEE float
        appendLE(&header, UInt16(1))        // mono
        appendLE(&header, sampleRate)
        appendLE(&header, sampleRate * 4)   // byte rate
        appendLE(&header, UInt16(4))        // block align
        appendLE(&header, UInt16(32))       // bits per sample
        header.append(contentsOf: "data".utf8)
        appendLE(&header, dataSize)
        header.append(pcm)
        return header
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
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
