import AVFoundation
import CoreAudio
import Foundation

public struct InterpreterMic: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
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
        onTurn: @escaping @MainActor @Sendable (Data) -> Void
    ) async throws {
        try await startCapture(
            inputID: inputID, sampleRate: InterpreterTurns.sampleRate, state: InterpreterTurns(),
            consume: { detector, samples, level in (level, detector.append(samples)) },
            receive: { level, turns in
                onLevel(level)
                for turn in turns { onTurn(turn) }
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

struct InterpreterTurns: Sendable {
    static let sampleRate = 16_000
    private static let frameSize = sampleRate / 50
    private static let preRollFrames = 15
    private static let endpointFrames = 32
    private static let trailingFrames = 12
    private static let maxTurnFrames = 18 * 50

    private struct Turn {
        var samples: [Float]
        var speechFrames: Int
        var quietFrames = 0
    }

    private var pending: [Float] = []
    private var recent: [[Float]] = []
    private var loudFrames = 0
    private var noiseFloor: Float = 0.001
    private var active: Turn?

    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> [Data] {
        var turns: [Data] = []
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + Self.frameSize - pending.count)
            pending.append(contentsOf: samples[offset..<end])
            offset = end
            if pending.count == Self.frameSize {
                if let turn = analyze(pending) { turns.append(turn) }
                pending.removeAll(keepingCapacity: true)
            }
        }
        return turns
    }

    private mutating func analyze(_ frame: [Float]) -> Data? {
        let meanSquare = frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count)
        let mean = frame.reduce(Float(0), +) / Float(frame.count)
        let level = sqrt(max(0, meanSquare - mean * mean))
        if active == nil {
            recent.append(frame)
            if recent.count > Self.preRollFrames { recent.removeFirst() }
            if level >= max(0.004, noiseFloor * 3) {
                loudFrames += 1
            } else {
                loudFrames = 0
                noiseFloor += (level - noiseFloor) * 0.05
            }
            guard loudFrames >= 3 else { return nil }
            active = Turn(samples: recent.flatMap { $0 }, speechFrames: loudFrames)
            recent.removeAll(keepingCapacity: true)
            loudFrames = 0
            return nil
        }

        active?.samples.append(contentsOf: frame)
        if level >= max(0.003, noiseFloor * 2) {
            active?.speechFrames += 1
            active?.quietFrames = 0
        } else {
            active?.quietFrames += 1
        }

        guard let turn = active,
            turn.quietFrames >= Self.endpointFrames || turn.samples.count >= Self.maxTurnFrames * Self.frameSize
        else { return nil }

        active = nil
        guard turn.speechFrames >= 6 else { return nil }
        let trim = max(0, turn.quietFrames - Self.trailingFrames) * Self.frameSize
        let end = turn.samples.count - trim
        return turn.samples.withUnsafeBufferPointer { buffer in
            Data(buffer: UnsafeBufferPointer(start: buffer.baseAddress, count: end))
        }
    }
}
