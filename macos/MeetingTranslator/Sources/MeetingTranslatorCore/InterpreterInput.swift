import AVFoundation
import CoreAudio
import Foundation

public struct InterpreterMic: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

@MainActor
public final class InterpreterInput {
    private var engine: AVAudioEngine?
    private var generation = UUID()

    public init() {}

    public static func devices() -> [InterpreterMic] {
        microphoneDevices().map(\.mic)
    }

    public func start(
        inputID: String,
        onLevel: @escaping @MainActor @Sendable (Double) -> Void,
        onFrames: @escaping @MainActor @Sendable (Data) -> Void
    ) async throws {
        try await startCapture(
            inputID: inputID, sampleRate: 16_000, state: InterpreterFrames(),
            consume: { buffer, samples, level in (level, buffer.append(samples)) },
            receive: { level, batches in
                onLevel(level)
                for batch in batches { onFrames(batch) }
            }
        )
    }

    /// 24 kHz PCM16 in 200 ms chunks, silence included, for the online engine.
    public func startPCM16(
        inputID: String,
        onLevel: @escaping @MainActor @Sendable (Double) -> Void,
        onChunk: @escaping @MainActor @Sendable (Data) -> Void
    ) async throws {
        try await startCapture(
            inputID: inputID, sampleRate: 24_000, state: PCM16Batcher(),
            consume: { batcher, samples, level in (level, batcher.append(samples)) },
            receive: { level, chunks in
                onLevel(level)
                for chunk in chunks { onChunk(chunk) }
            }
        )
    }

    func startCapture<State: Sendable, Event: Sendable>(
        inputID: String, sampleRate: Int, state: State,
        consume: @escaping @Sendable (inout State, UnsafeBufferPointer<Float>, Double) -> Event?,
        receive: @escaping @MainActor @Sendable (Event) -> Void
    ) async throws {
        stop()
        let generation = generation
        guard await Self.hasMicrophoneAccess() else { throw InputError.permission }
        try Task.checkCancellation()
        guard self.generation == generation else { throw CancellationError() }
        guard let device = Self.microphoneDevices().first(where: { $0.mic.id == inputID }) else {
            throw InputError.unavailable
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let unit = input.auAudioUnit
        try unit.setDeviceID(device.objectID)

        try Self.installTap(on: input, sampleRate: sampleRate, state: state, consume: consume) { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                receive(event)
            }
        }
        do {
            engine.prepare()
            try engine.start()
            guard unit.deviceID == device.objectID else { throw InputError.unavailable }
            self.engine = engine
        } catch {
            engine.stop()
            input.removeTap(onBus: 0)
            self.generation = UUID()
            throw error
        }
    }

    public func stop() {
        generation = UUID()
        guard let engine else { return }
        self.engine = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    nonisolated private static func installTap<State: Sendable, Event: Sendable>(
        on input: AVAudioInputNode, sampleRate: Int, state: State,
        consume: @escaping @Sendable (inout State, UnsafeBufferPointer<Float>, Double) -> Event?,
        emit: @escaping @Sendable (Event) -> Void
    ) throws {
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
            let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(sampleRate), channels: 1, interleaved: false
            ),
            let converter = AVAudioConverter(from: format, to: target)
        else { throw InputError.unavailable }

        let ratio = target.sampleRate / format.sampleRate
        var state = state
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { pcm, _ in
            let capacity = AVAudioFrameCount((Double(pcm.frameLength) * ratio).rounded(.up)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var supplied = false
            let status = converter.convert(to: converted, error: nil) { _, status in
                status.pointee = supplied ? .noDataNow : .haveData
                if supplied { return nil }
                supplied = true
                return pcm
            }
            guard status != .error, converted.frameLength > 0,
                let channel = converted.floatChannelData?[0]
            else { return }

            let samples = UnsafeBufferPointer(start: channel, count: Int(converted.frameLength))
            let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
            let level = min(1, max(0, Double(rms) * 8))
            if let event = consume(&state, samples, level) { emit(event) }
        }
    }

    private static func hasMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    private static func microphoneDevices() -> [(mic: InterpreterMic, objectID: AudioDeviceID)] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !devices.isEmpty,
            devices.withUnsafeMutableBytes({ bytes in
                AudioObjectGetPropertyData(system, &address, 0, nil, &size, bytes.baseAddress!)
            }) == noErr
        else { return [] }

        address = property(kAudioHardwarePropertyDefaultInputDevice)
        var defaultID = kAudioObjectUnknown
        var defaultSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(system, &address, 0, nil, &defaultSize, &defaultID)
        return devices.compactMap { id -> (mic: InterpreterMic, objectID: AudioDeviceID)? in
            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamsSize) == noErr,
                streamsSize > 0,
                let uid = stringProperty(kAudioDevicePropertyDeviceUID, on: id),
                let name = stringProperty(kAudioObjectPropertyName, on: id),
                !uid.localizedCaseInsensitiveContains("blackhole"),
                !name.localizedCaseInsensitiveContains("blackhole")
            else { return nil }
            return (InterpreterMic(id: uid, name: name), id)
        }.sorted { lhs, rhs in
            let lhsDefault = lhs.objectID == defaultID
            let rhsDefault = rhs.objectID == defaultID
            if lhsDefault != rhsDefault { return lhsDefault }
            return lhs.mic.name.localizedStandardCompare(rhs.mic.name) == .orderedAscending
        }
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, on id: AudioObjectID) -> String? {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private enum InputError: LocalizedError {
        case permission
        case unavailable

        var errorDescription: String? {
            switch self {
            case .permission:
                "Allow microphone access for MimiVox in System Settings → Privacy & Security → Microphone."
            case .unavailable:
                "The selected microphone is unavailable."
            }
        }
    }
}

struct InterpreterFrames: Sendable {
    private var pending = Data()

    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> [Data] {
        pending.append(Data(buffer: samples))
        var batches: [Data] = []
        while pending.count >= InterpreterTurns.batchBytes {
            batches.append(Data(pending.prefix(InterpreterTurns.batchBytes)))
            pending.removeFirst(InterpreterTurns.batchBytes)
        }
        return batches
    }
}

public struct InterpreterTurns {
    private static let frameBytes = 512 * MemoryLayout<Float>.stride
    static let batchBytes = 3 * frameBytes
    private static let shortSilenceFrames = 13
    private static let clauseSilenceFrames = 5
    private static let clauseMinFrames = 78
    private static let maxTurnFrames = 189
    private var audio = Data()
    private var onset = 0
    private var quiet = 0
    private var voiced = 0
    public var detecting: Bool { voiced > 0 }

    public init() {}

    public mutating func append(_ frames: Data, scores: [Double]) -> Data? {
        precondition(frames.count == Self.batchBytes && scores.count == 3)
        var result: Data?
        for (index, score) in scores.enumerated() {
            let start = frames.startIndex + index * Self.frameBytes
            audio.append(frames[start..<(start + Self.frameBytes)])
            if !detecting {
                if audio.count > 10 * Self.frameBytes { audio.removeFirst(Self.frameBytes) }
                onset = score >= 0.35 ? onset + 1 : 0
                if onset == 2 { voiced = onset }
                continue
            }
            if score >= 0.25 {
                quiet = 0
                voiced += 1
            } else {
                quiet += 1
            }
            let count = audio.count / Self.frameBytes
            let silenceLimit = count >= Self.clauseMinFrames ? Self.clauseSilenceFrames : Self.shortSilenceFrames
            if quiet >= silenceLimit || count >= Self.maxTurnFrames {
                if voiced >= 4 {
                    result = Data(audio.dropLast(max(0, quiet - 4) * Self.frameBytes))
                }
                self = Self()
            }
        }
        return result
    }
}
