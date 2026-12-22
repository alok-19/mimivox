import Foundation

public enum OnlineInterpreterError: LocalizedError, Equatable {
    case rejectedKey
    case noAccess
    case limited
    case connection
    case timedOut
    case tooSlow
    case ended
    case lost
    /// The service's own words, with anything key-shaped removed.
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .rejectedKey: L10n.text("OpenAI rejected the API key. Remove the key and enter it again.")
        case .noAccess: L10n.text("This OpenAI key has no access to online interpretation.")
        case .limited: L10n.text("OpenAI reports a rate or quota limit. Check your plan and billing.")
        case .connection: L10n.text("Could not connect to OpenAI. Check your internet connection.")
        case .timedOut: L10n.text("OpenAI did not answer in time. Check your internet connection.")
        case .tooSlow: L10n.text("The connection is too slow for online interpretation.")
        case .ended: L10n.text("OpenAI ended the online session. Turn interpretation on again.")
        case .lost: L10n.text("The connection to OpenAI was lost. Turn interpretation on again.")
        case .server(let message): message
        }
    }
}

/// Speech-to-speech translation into Japanese over OpenAI's Realtime
/// translation WebSocket. Audio goes up as one continuous stream, silence
/// included; transcripts and Japanese speech come back as they are produced.
@MainActor
public final class OnlineInterpreter {
    public enum Event: Equatable, Sendable {
        case english(String)
        case japanese(String)
        /// Float32 mono at 24 kHz, as `InterpreterOutput.enqueuePCM` takes it.
        case audio(Data)
        /// The service reported an error and kept the session open.
        case warning(String)
    }

    public static let endpoint = URL(
        string: "wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate")!
    /// About five seconds of 24 kHz PCM16 may wait to be sent.
    static let maxQueuedBytes = 5 * 24_000 * MemoryLayout<Int16>.size

    private static let sessionUpdate = """
        {"type":"session.update","session":{"audio":{"input":{"transcription":{"model":"gpt-realtime-whisper"},\
        "noise_reduction":{"type":"near_field"}},"output":{"language":"ja"}}}}
        """

    @MainActor
    private final class Connection {
        let session: URLSession
        let socket: URLSessionWebSocketTask
        let outbound = AsyncStream<Data>.makeStream()
        let events = AsyncThrowingStream<Event, any Error>.makeStream()
        var apiKey: String
        var queuedBytes = 0
        var ready = false
        var timedOut = false
        var tasks: [Task<Void, Never>] = []

        init(endpoint: URL, apiKey: String) {
            var request = URLRequest(url: endpoint)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            session = URLSession(configuration: .ephemeral)
            socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 8 << 20
            self.apiKey = apiKey
        }

        func close() {
            tasks.forEach { $0.cancel() }
            outbound.continuation.finish()
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
    }

    private let endpoint: URL
    private let timeout: Duration
    private var connection: Connection?

    public init(endpoint: URL = OnlineInterpreter.endpoint, timeout: Duration = .seconds(15)) {
        self.endpoint = endpoint
        self.timeout = timeout
    }

    /// Returns once the service has accepted the session settings. The stream
    /// ends with an error if the session stops for any reason but `stop()`.
    public func start(apiKey: String) async throws -> AsyncThrowingStream<Event, any Error> {
        stop()
        try Task.checkCancellation()
        let connection = Connection(endpoint: endpoint, apiKey: apiKey)
        self.connection = connection
        connection.socket.resume()
        let deadline = Task { [timeout] in
            try await Task.sleep(for: timeout)
            connection.timedOut = true
            connection.socket.cancel()
        }
        defer { deadline.cancel() }
        do {
            let socket = connection.socket
            try await withTaskCancellationHandler {
                try await wait(for: .created, on: connection)
                try await socket.send(.string(Self.sessionUpdate))
                try await wait(for: .updated, on: connection)
            } onCancel: {
                socket.cancel()
            }
            try Task.checkCancellation()
            guard self.connection === connection else { throw CancellationError() }
        } catch {
            guard self.connection === connection, !Task.isCancelled else { throw CancellationError() }
            self.connection = nil
            connection.close()
            if connection.timedOut { throw OnlineInterpreterError.timedOut }
            if let error = error as? OnlineInterpreterError { throw error }
            throw Self.handshakeError(connection.socket.response)
        }
        connection.ready = true
        connection.tasks = [
            Task { await upload(connection) },
            Task { await download(connection) },
        ]
        return connection.events.stream
    }

    /// Queues 24 kHz mono PCM16. Ignored until `start` has returned.
    public func send(_ pcm16: Data) {
        guard let connection, connection.ready else { return }
        guard connection.queuedBytes + pcm16.count <= Self.maxQueuedBytes else {
            fail(connection, .tooSlow)
            return
        }
        connection.queuedBytes += pcm16.count
        connection.outbound.continuation.yield(pcm16)
    }

    public func stop() {
        guard let connection else { return }
        self.connection = nil
        connection.events.continuation.finish()
        connection.close()
    }

    private func fail(_ failed: Connection, _ error: OnlineInterpreterError) {
        guard connection === failed else { return }
        connection = nil
        failed.events.continuation.finish(throwing: error)
        failed.close()
    }

    private func wait(for expected: OnlineServerEvent, on connection: Connection) async throws {
        while true {
            let event = OnlineServerEvent(try await connection.socket.receive())
            if event == expected { return }
            switch event {
            case .error(let message):
                throw OnlineInterpreterError.server(Self.redact(message, apiKey: connection.apiKey))
            case .closed: throw OnlineInterpreterError.ended
            default: continue
            }
        }
    }

    private func upload(_ connection: Connection) async {
        do {
            for await chunk in connection.outbound.stream {
                try await connection.socket.send(
                    .string(#"{"type":"session.input_audio_buffer.append","audio":"\#(chunk.base64EncodedString())"}"#))
                connection.queuedBytes -= chunk.count
            }
        } catch {
            fail(connection, .lost)
        }
    }

    private func download(_ connection: Connection) async {
        let events = connection.events.continuation
        do {
            while true {
                switch OnlineServerEvent(try await connection.socket.receive()) {
                case .english(let delta): events.yield(.english(delta))
                case .japanese(let delta): events.yield(.japanese(delta))
                case .audio(let samples): events.yield(.audio(samples))
                case .error(let message):
                    events.yield(.warning(Self.redact(message, apiKey: connection.apiKey)))
                case .closed:
                    fail(connection, .ended)
                    return
                case .created, .updated, .ignored: continue
                }
            }
        } catch {
            fail(connection, .lost)
        }
    }

    private static func handshakeError(_ response: URLResponse?) -> OnlineInterpreterError {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 401: .rejectedKey
        case 403: .noAccess
        case 429: .limited
        default: .connection
        }
    }

    /// The service quotes a rejected key back, partly masked. None of it is kept.
    static func redact(_ message: String, apiKey: String) -> String {
        let text = apiKey.isEmpty ? message : message.replacingOccurrences(of: apiKey, with: "…")
        return text.replacingOccurrences(of: #"sk-[A-Za-z0-9_\-\*\.]+"#, with: "sk-…", options: .regularExpression)
    }
}

/// A server message, parsed once where it arrives.
enum OnlineServerEvent: Equatable {
    case created
    case updated
    case english(String)
    case japanese(String)
    case audio(Data)
    case error(String)
    case closed
    case ignored

    private struct Wire: Decodable {
        struct Failure: Decodable {
            let message: String
        }
        let type: String
        let delta: String?
        let error: Failure?
    }

    init(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: data = Data()
        }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else {
            self = .ignored
            return
        }
        switch (wire.type, wire.delta) {
        case ("session.created", _): self = .created
        case ("session.updated", _): self = .updated
        case ("session.closed", _): self = .closed
        case ("session.input_transcript.delta", let delta?): self = .english(delta)
        case ("session.output_transcript.delta", let delta?): self = .japanese(delta)
        case ("session.output_audio.delta", let delta?):
            guard let pcm = Data(base64Encoded: delta) else {
                self = .ignored
                return
            }
            self = .audio(Self.floats(pcm16: pcm))
        case ("error", _): self = .error(wire.error?.message ?? L10n.text("OpenAI reported an error."))
        default: self = .ignored
        }
    }

    private static func floats(pcm16: Data) -> Data {
        let samples = pcm16.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { index in
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
            }
        }
        return samples.withUnsafeBytes { Data($0) }
    }
}

/// Cuts microphone samples into the 200 ms PCM16 chunks the service takes.
public struct PCM16Batcher: Sendable {
    public static let chunkBytes = 4_800 * MemoryLayout<Int16>.size
    private var pending = Data()

    public init() {}

    public mutating func append(_ samples: UnsafeBufferPointer<Float>) -> [Data] {
        for sample in samples {
            let clamped = sample.isFinite ? min(1, max(-1, sample)) : 0
            withUnsafeBytes(of: Int16((clamped * 32_767).rounded()).littleEndian) { pending.append(contentsOf: $0) }
        }
        var chunks: [Data] = []
        while pending.count >= Self.chunkBytes {
            chunks.append(Data(pending.prefix(Self.chunkBytes)))
            pending.removeFirst(Self.chunkBytes)
        }
        return chunks
    }
}

/// The end of a transcript that arrives as deltas with no turn boundaries.
public struct TranscriptTail: Sendable {
    public private(set) var text = ""
    private let limit: Int

    public init(limit: Int = 160) {
        self.limit = limit
    }

    /// Drops whole sentences from the front while the text is long. Text with no
    /// sentence end is cut at three times the limit.
    public mutating func append(_ delta: String) {
        text += delta
        while text.count > limit, let rest = afterFirstSentence() {
            text = String(rest)
        }
        if text.count > limit * 3 { text = String(text.suffix(limit * 3)) }
    }

    private func afterFirstSentence() -> Substring? {
        for index in text.indices {
            let character = text[index]
            let next = text.index(after: index)
            // "3.5" is not a sentence end, so ASCII marks need a space after them.
            let ends = "。？！".contains(character)
                || (".?!".contains(character) && next < text.endIndex && text[next].isWhitespace)
            guard ends else { continue }
            let rest = text[next...].drop(while: \.isWhitespace)
            return rest.isEmpty ? nil : rest
        }
        return nil
    }
}
