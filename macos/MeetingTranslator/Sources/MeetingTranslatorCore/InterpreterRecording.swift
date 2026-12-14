import Foundation

@MainActor
public final class InterpreterRecording {
    public nonisolated static let minimumDuration: Double = 5
    public nonisolated static let maximumDuration: Double = 10

    private let input = InterpreterInput()
    private var draft: InterpreterRecordingDraft?

    public init() {}

    public func start(
        inputID: String,
        onProgress: @escaping @MainActor @Sendable (Double, Double) -> Void
    ) async throws {
        cancel()
        let draft = InterpreterRecordingDraft()
        self.draft = draft
        do {
            try await input.startCapture(
                inputID: inputID, sampleRate: InterpreterRecordingDraft.sampleRate, state: draft,
                consume: { draft, samples, level -> (Double, Double)? in
                    guard let duration = draft.append(samples) else { return nil }
                    return (duration, level)
                },
                receive: { [weak self] duration, level in
                    if duration == Self.maximumDuration { self?.input.stop() }
                    onProgress(duration, level)
                }
            )
        } catch {
            if self.draft === draft { cancel() }
            throw error
        }
    }

    public func finish(to url: URL) throws {
        guard let draft else { throw InterpreterRecordingError.inactive }
        cancel()
        try draft.writeWAV(to: url)
    }

    public func cancel() {
        input.stop()
        draft = nil
    }
}

enum InterpreterRecordingError: LocalizedError, Equatable {
    case inactive
    case short
    case clipping
    case quiet

    var errorDescription: String? {
        switch self {
        case .inactive: "Start a recording first."
        case .short: "Record for at least 5 seconds."
        case .clipping: "The recording is too loud. Move a little farther from the microphone and try again."
        case .quiet: "There isn’t enough clear speech. Move closer to the microphone and read the full line."
        }
    }
}

final class InterpreterRecordingDraft: @unchecked Sendable {
    static let sampleRate = 24_000
    private static let maximumSamples = sampleRate * Int(InterpreterRecording.maximumDuration)
    private static let minimumSamples = sampleRate * Int(InterpreterRecording.minimumDuration)

    private let lock = NSLock()
    private var samples = [Float]()

    init() { samples.reserveCapacity(Self.maximumSamples) }

    @discardableResult
    func append(_ input: UnsafeBufferPointer<Float>) -> Double? {
        lock.withLock {
            let available = Self.maximumSamples - samples.count
            guard available > 0 else { return nil }
            samples.append(contentsOf: input.prefix(available))
            return Double(samples.count) / Double(Self.sampleRate)
        }
    }

    func writeWAV(to url: URL) throws {
        let samples = lock.withLock { self.samples }
        guard samples.count >= Self.minimumSamples else { throw InterpreterRecordingError.short }

        var clipped = 0
        var audibleFrames = 0
        let frameSize = Self.sampleRate / 50
        for start in stride(from: 0, to: samples.count - frameSize + 1, by: frameSize) {
            let frame = samples[start..<(start + frameSize)]
            var sum: Float = 0
            var squares: Float = 0
            for sample in frame {
                guard sample.isFinite else { throw InterpreterRecordingError.clipping }
                if abs(sample) >= 0.99 { clipped += 1 }
                sum += sample
                squares += sample * sample
            }
            let mean = sum / Float(frameSize)
            let rms = sqrt(max(0, squares / Float(frameSize) - mean * mean))
            if rms >= 0.006 { audibleFrames += 1 }
        }
        guard clipped * 200 < samples.count else { throw InterpreterRecordingError.clipping }
        guard audibleFrames >= 75 else { throw InterpreterRecordingError.quiet }

        let payloadBytes = UInt32(samples.count * MemoryLayout<Int16>.stride)
        var wav = Data()
        wav.reserveCapacity(44 + Int(payloadBytes))
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLittleEndian(36 + payloadBytes)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        wav.appendLittleEndian(UInt32(16))
        wav.appendLittleEndian(UInt16(1))
        wav.appendLittleEndian(UInt16(1))
        wav.appendLittleEndian(UInt32(Self.sampleRate))
        wav.appendLittleEndian(UInt32(Self.sampleRate * MemoryLayout<Int16>.stride))
        wav.appendLittleEndian(UInt16(MemoryLayout<Int16>.stride))
        wav.appendLittleEndian(UInt16(Int16.bitWidth))
        wav.append(contentsOf: "data".utf8)
        wav.appendLittleEndian(payloadBytes)
        let pcm = samples.map { sample -> Int16 in
            let finite = sample.isFinite ? sample : 0
            return Int16((max(-1, min(1, finite)) * Float(Int16.max)).rounded()).littleEndian
        }
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
        try wav.write(to: url, options: .atomic)
    }
}

private extension Data {
    mutating func appendLittleEndian<Value: FixedWidthInteger>(_ value: Value) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
