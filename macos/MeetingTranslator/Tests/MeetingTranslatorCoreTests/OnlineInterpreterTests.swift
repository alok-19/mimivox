import AVFoundation
@testable import MeetingTranslatorCore
import Network
import XCTest

private final class Headers: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    subscript(_ name: String) -> String? {
        get { lock.withLock { values[name.lowercased()] } }
        set { lock.withLock { values[name.lowercased()] = newValue } }
    }
}

/// A stand-in for the translation service on 127.0.0.1.
private final class FakeServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-realtime-server")
    private let lock = NSLock()
    private var connection: NWConnection?
    private let headers = Headers()
    private var upgraded = false
    private let inbox = AsyncStream<String>.makeStream()
    private var messages: AsyncStream<String>.Iterator

    /// - Parameter refusal: an HTTP status line to answer with instead of upgrading.
    init(refusal: String? = nil) throws {
        messages = inbox.stream.makeAsyncIterator()
        // A message that never comes fails the test instead of hanging it.
        queue.asyncAfter(deadline: .now() + 10) { [inbox] in inbox.continuation.finish() }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let options = NWProtocolWebSocket.Options()
        if refusal == nil { parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0) }
        // Set before the listener copies the options.
        options.setClientRequestHandler(queue) { [headers] _, request in
            for header in request { headers[header.name] = header.value }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            lock.withLock { self.connection = connection }
            connection.stateUpdateHandler = { [weak self] state in
                guard case .ready = state, let self else { return }
                lock.withLock { self.upgraded = true }
            }
            connection.start(queue: queue)
            if let refusal {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                    let reply = "HTTP/1.1 \(refusal)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
            } else {
                read(connection)
            }
        }
    }

    func start() async throws -> URL {
        let ready = AsyncStream<Bool>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.continuation.yield(true) }
        }
        listener.start(queue: queue)
        var iterator = ready.stream.makeAsyncIterator()
        _ = await iterator.next()
        let port = try XCTUnwrap(listener.port).rawValue
        return try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/v1/realtime/translations?model=test"))
    }

    private func read(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, !data.isEmpty { inbox.continuation.yield(String(decoding: data, as: UTF8.self)) }
            read(connection)
        }
    }

    func next() async -> String? { await messages.next() }

    func header(_ name: String) -> String? { headers[name] }

    var connected: Bool { lock.withLock { upgraded } }

    func send(_ text: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        lock.withLock { connection }?.send(
            content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
    }

    func disconnect() {
        lock.withLock { connection }?.cancel()
    }

    func stop() {
        disconnect()
        listener.cancel()
        inbox.continuation.finish()
    }
}

private let created = #"{"type":"session.created","session":{"id":"s"}}"#
private let updated = #"{"type":"session.updated","session":{"id":"s"}}"#

@MainActor
final class OnlineInterpreterTests: XCTestCase {
    private var server: FakeServer!

    private func connected() async throws -> (OnlineInterpreter, AsyncThrowingStream<OnlineInterpreter.Event, any Error>) {
        server = try FakeServer()
        let interpreter = OnlineInterpreter(endpoint: try await server.start(), timeout: .seconds(5))
        let start = Task { try await interpreter.start(apiKey: "test-key") }
        await waitForConnection()
        server.send(created)
        _ = await server.next()
        server.send(updated)
        return (interpreter, try await start.value)
    }

    private func waitForConnection() async {
        for _ in 0..<500 where !server.connected {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    override func tearDown() async throws {
        server?.stop()
        server = nil
    }

    func testHandshakeSendsSettingsAfterCreatedAndAudioAfterUpdated() async throws {
        server = try FakeServer()
        let interpreter = OnlineInterpreter(endpoint: try await server.start(), timeout: .seconds(5))
        defer { interpreter.stop() }
        var returned = false
        let start = Task {
            let events = try await interpreter.start(apiKey: "test-key")
            returned = true
            return events
        }
        await waitForConnection()
        XCTAssertEqual(server.header("Authorization"), "Bearer test-key")
        interpreter.send(Data([1, 0]))
        server.send(created)

        let update = try await XCTUnwrapAsync(await server.next())
        let expected = #"{"type":"session.update","session":{"audio":{"input":{"transcription":{"model":"gpt-realtime-whisper"},"noise_reduction":{"type":"near_field"}},"output":{"language":"ja"}}}}"#
        XCTAssertEqual(try json(update), try json(expected))
        interpreter.send(Data([2, 0]))
        XCTAssertFalse(returned, "start returned before the service accepted the settings")
        server.send(updated)
        _ = try await start.value

        interpreter.send(Data([3, 0, 4, 0]))
        let append = try await XCTUnwrapAsync(await server.next())
        XCTAssertEqual(
            try json(append),
            try json(#"{"type":"session.input_audio_buffer.append","audio":"AwAEAA=="}"#),
            "Only audio sent after session.updated reaches the service.")
    }

    func testTranscriptsAndAudioBecomeEventsAndErrorsBecomeWarnings() async throws {
        let (interpreter, events) = try await connected()
        defer { interpreter.stop() }
        server.send(#"{"type":"session.input_transcript.delta","delta":"Hel"}"#)
        server.send(#"{"type":"something.new","delta":"ignored"}"#)
        server.send(#"{"type":"session.output_transcript.delta","delta":"こん"}"#)
        // PCM16 0, -32768, 16384 as little-endian bytes.
        server.send(#"{"type":"session.output_audio.delta","delta":"AAAAgABA"}"#)
        server.send(#"{"type":"error","error":{"message":"Slow down, sk-abc***xyz","type":"x","code":null}}"#)
        server.send(#"{"type":"session.input_transcript.delta","delta":"lo"}"#)

        var iterator = events.makeAsyncIterator()
        var received: [OnlineInterpreter.Event] = []
        for _ in 0..<5 { received.append(try await XCTUnwrapAsync(await iterator.next())) }
        let samples: [Float] = [0, -1, 0.5]
        XCTAssertEqual(
            received,
            [
                .english("Hel"), .japanese("こん"), .audio(samples.withUnsafeBytes { Data($0) }),
                .warning("Slow down, sk-…"), .english("lo"),
            ])
    }

    func testErrorDuringSetupFailsStartWithoutTheKey() async throws {
        server = try FakeServer()
        let interpreter = OnlineInterpreter(endpoint: try await server.start(), timeout: .seconds(5))
        let start = Task { try await interpreter.start(apiKey: "test-key") }
        await waitForConnection()
        server.send(created)
        _ = await server.next()
        server.send(#"{"type":"error","error":{"message":"Bad session for test-key","type":"x"}}"#)
        await assertStartFails(start, with: .server("Bad session for …"))
    }

    func testUnexpectedCloseEndsTheStreamWithAnError() async throws {
        let (interpreter, events) = try await connected()
        defer { interpreter.stop() }
        server.disconnect()
        await assertEnds(events, with: .lost)
    }

    func testSessionClosedByTheServiceIsAnError() async throws {
        let (interpreter, events) = try await connected()
        defer { interpreter.stop() }
        server.send(#"{"type":"session.closed"}"#)
        await assertEnds(events, with: .ended)
    }

    func testStopEndsTheStreamWithoutAnError() async throws {
        let (interpreter, events) = try await connected()
        interpreter.stop()
        for try await event in events { XCTFail("Unexpected \(event)") }
    }

    func testBackedUpAudioFailsInsteadOfBeingDropped() async throws {
        let (interpreter, events) = try await connected()
        defer { interpreter.stop() }
        // Nothing is uploaded until this task suspends, so these all wait in the queue.
        for _ in 0..<26 { interpreter.send(Data(count: PCM16Batcher.chunkBytes)) }
        await assertEnds(events, with: .tooSlow)
    }

    func testRejectedKeyIsReported() async throws {
        for (status, expected) in [
            ("401 Unauthorized", OnlineInterpreterError.rejectedKey), ("403 Forbidden", .noAccess),
            ("429 Too Many Requests", .limited), ("500 Internal Server Error", .connection),
        ] {
            server = try FakeServer(refusal: status)
            let interpreter = OnlineInterpreter(endpoint: try await server.start(), timeout: .seconds(5))
            await assertStartFails(Task { try await interpreter.start(apiKey: "test-key") }, with: expected)
            server.stop()
        }
    }

    func testSilentServiceTimesOut() async throws {
        server = try FakeServer()
        let interpreter = OnlineInterpreter(endpoint: try await server.start(), timeout: .milliseconds(300))
        await assertStartFails(Task { try await interpreter.start(apiKey: "test-key") }, with: .timedOut)
    }

    func testStopDuringStartCancels() async throws {
        server = try FakeServer()
        let interpreter = OnlineInterpreter(endpoint: try await server.start(), timeout: .seconds(5))
        let start = Task { try await interpreter.start(apiKey: "test-key") }
        await waitForConnection()
        interpreter.stop()
        do {
            _ = try await start.value
            XCTFail("Expected cancellation.")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testBatcherEmitsClampedTwoHundredMillisecondChunks() {
        var batcher = PCM16Batcher()
        func append(_ samples: [Float]) -> [Data] { samples.withUnsafeBufferPointer { batcher.append($0) } }
        XCTAssertTrue(append([2, -2, .nan, 0.5]).isEmpty)
        XCTAssertTrue(append(Array(repeating: 0, count: 4_795)).isEmpty)
        let chunks = append(Array(repeating: 0, count: 4_801))
        XCTAssertEqual(chunks.map(\.count), [9_600, 9_600])
        let first = chunks[0].withUnsafeBytes { Array($0.bindMemory(to: Int16.self).prefix(4)) }
        XCTAssertEqual(first, [32_767, -32_767, 0, 16_384])
    }

    func testTranscriptKeepsRecentSentences() {
        var tail = TranscriptTail(limit: 20)
        tail.append("It costs 3.")
        tail.append("5 dollars")
        XCTAssertEqual(tail.text, "It costs 3.5 dollars")
        tail.append(". Next one")
        XCTAssertEqual(tail.text, "Next one")
        tail.append(" is here.")
        XCTAssertEqual(tail.text, "Next one is here.")

        var japanese = TranscriptTail(limit: 6)
        japanese.append("こんにちは。")
        japanese.append("元気ですか？")
        XCTAssertEqual(japanese.text, "元気ですか？")

        var unbroken = TranscriptTail(limit: 4)
        unbroken.append("abcdefghijklmnop")
        XCTAssertEqual(unbroken.text, "efghijklmnop")
    }

    /// Opt-in and billed: talks to the real service with a WAV of English speech.
    func testLiveServiceTranslatesEnglishSpeech() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let key = environment["MIMIVOX_TEST_OPENAI_KEY"], let path = environment["MIMIVOX_TEST_ONLINE_WAV"] else {
            throw XCTSkip("Set MIMIVOX_TEST_OPENAI_KEY and MIMIVOX_TEST_ONLINE_WAV to call OpenAI.")
        }
        let chunks = try pcm16Chunks(of: URL(fileURLWithPath: path))
        let interpreter = OnlineInterpreter()
        defer { interpreter.stop() }
        let events = try await interpreter.start(apiKey: key)
        let feed = Task {
            // Trailing silence lets the service finish the last sentence.
            for chunk in chunks + Array(repeating: Data(count: PCM16Batcher.chunkBytes), count: 50) {
                interpreter.send(chunk)
                try await Task.sleep(for: .milliseconds(200))
            }
            interpreter.stop()
        }
        defer { feed.cancel() }
        var japanese = ""
        var audioBytes = 0
        for try await event in events {
            if case .japanese(let delta) = event { japanese += delta }
            if case .audio(let samples) = event { audioBytes += samples.count }
        }
        XCTAssertFalse(japanese.isEmpty)
        XCTAssertGreaterThan(audioBytes, 0)
    }

    private func pcm16Chunks(of url: URL) throws -> [Data] {
        let file = try AVAudioFile(forReading: url)
        let source = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: source)
        let target = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))
        let converter = try XCTUnwrap(AVAudioConverter(from: file.processingFormat, to: target))
        let capacity = AVAudioFrameCount(Double(file.length) * 24_000 / file.processingFormat.sampleRate) + 4_800
        let converted = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity))
        var supplied = false
        _ = converter.convert(to: converted, error: nil) { _, status in
            status.pointee = supplied ? .endOfStream : .haveData
            defer { supplied = true }
            return supplied ? nil : source
        }
        var batcher = PCM16Batcher()
        let channel = try XCTUnwrap(converted.floatChannelData)[0]
        return batcher.append(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }

    private func json(_ text: String) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
    }

    private func XCTUnwrapAsync<T>(_ value: T?, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, line: line)
    }

    private func assertStartFails(
        _ start: Task<AsyncThrowingStream<OnlineInterpreter.Event, any Error>, any Error>,
        with expected: OnlineInterpreterError, line: UInt = #line
    ) async {
        do {
            _ = try await start.value
            XCTFail("Expected \(expected).", line: line)
        } catch {
            XCTAssertEqual(error as? OnlineInterpreterError, expected, "\(error)", line: line)
        }
    }

    private func assertEnds(
        _ events: AsyncThrowingStream<OnlineInterpreter.Event, any Error>,
        with expected: OnlineInterpreterError, line: UInt = #line
    ) async {
        do {
            for try await _ in events {}
            XCTFail("Expected \(expected).", line: line)
        } catch {
            XCTAssertEqual(error as? OnlineInterpreterError, expected, "\(error)", line: line)
        }
    }
}
