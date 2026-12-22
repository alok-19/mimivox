import AVFoundation
import CoreAudio
import Foundation

public struct InterpreterDevice: Identifiable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

@MainActor
public final class InterpreterOutput {
    private enum OutputError: LocalizedError {
        case deviceUnavailable
        case synthesisFailed

        var errorDescription: String? {
            switch self {
            case .deviceUnavailable: L10n.text("The selected speech output is unavailable.")
            case .synthesisFailed: L10n.text("Could not render the Japanese system voice.")
            }
        }
    }

    private final class Speech {
        var process: Process?
        var audio: AVAudioEngine?
        var signal: AsyncStream<Bool>.Continuation?
        var deviceObserver: (any NSObjectProtocol)?

        func stop() {
            if let deviceObserver { NotificationCenter.default.removeObserver(deviceObserver) }
            if let process, process.isRunning { process.terminate() }
            audio?.stop()
            signal?.finish()
        }
    }

    private final class Stream {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        let outputID: String
        var deviceObserver: (any NSObjectProtocol)?
        var broken = false

        init(outputID: String) {
            self.outputID = outputID
        }

        func stop() {
            if let deviceObserver { NotificationCenter.default.removeObserver(deviceObserver) }
            deviceObserver = nil
            player.stop()
            engine.stop()
        }
    }

    private var current: Speech?
    private var stream: Stream?
    private var streamGeneration = 0
    private var pendingStreamBuffers = 0
    private var clone: LocalVoice?

    private let reference: URL?

    public init(reference: URL? = nil) {
        self.reference = reference
    }

    public static func devices() -> [InterpreterDevice] {
        outputDevices().map(\.device).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func monitorDevices() -> [InterpreterDevice] {
        let hardware: Set<UInt32> = [
            kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeHDMI,
            kAudioDeviceTransportTypeDisplayPort
        ]
        var address = property(kAudioHardwarePropertyDefaultOutputDevice)
        var preferred = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &preferred)
        return outputDevices().filter { item in
            var transport: UInt32 = 0
            var key = property(kAudioDevicePropertyTransportType)
            return AudioObjectGetPropertyData(item.objectID, &key, 0, nil, &size, &transport) == noErr
                && hardware.contains(transport)
        }.sorted { $0.objectID == preferred && $1.objectID != preferred }.map(\.device)
    }

    public func speak(_ text: String, outputID: String, voice: InterpreterVoice = .system) async throws {
        if current != nil || stream != nil { stop() }
        try Task.checkCancellation()
        guard let device = Self.outputDevices().first(where: { $0.device.id == outputID }) else {
            throw OutputError.deviceUnavailable
        }

        let speech = Speech()
        current = speech
        defer {
            if current === speech {
                current = nil
                speech.stop()
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input.txt")
        let audio = directory.appendingPathComponent("speech.wav")
        switch voice {
        case .clone:
            if clone == nil { clone = try LocalVoice(reference: reference) }
            try await clone?.render(text, to: audio)
            try requireCurrent(speech)
        case .system:
            // The system synthesizer accepts inline commands. Treat translation output as plain text.
            try text.replacingOccurrences(of: "[[", with: "［［").write(to: input, atomically: true, encoding: .utf8)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-v", "Kyoko", "-f", input.path, "-o", audio.path, "--file-format=WAVE", "--data-format=LEI16@24000"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            let rendered = AsyncStream<Bool>.makeStream()
            speech.signal = rendered.continuation
            process.terminationHandler = { _ in rendered.continuation.finish() }
            speech.process = process
            try process.run()
            for await _ in rendered.stream {}
            try requireCurrent(speech)
            guard !process.isRunning, process.terminationStatus == 0 else { throw OutputError.synthesisFailed }

        }

        try await play(audio, on: device.objectID, speech: speech)
    }

    public func playRecording(_ audio: URL, outputID: String) async throws {
        stop()
        guard let device = Self.outputDevices().first(where: { $0.device.id == outputID }) else {
            throw OutputError.deviceUnavailable
        }
        let speech = Speech()
        current = speech
        defer { if current === speech { stop() } }
        try await play(audio, on: device.objectID, speech: speech)
    }

    private func play(_ audio: URL, on id: AudioObjectID, speech: Speech) async throws {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: audio)
        guard file.length > 0 else { throw OutputError.synthesisFailed }

        let engine = AVAudioEngine()
        speech.audio = engine
        let outputUnit = engine.outputNode.auAudioUnit
        try outputUnit.setDeviceID(id)

        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)

        let played = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        speech.signal = played.continuation
        player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { _ in
            played.continuation.yield(true)
            played.continuation.finish()
        }
        try engine.start()
        guard outputUnit.deviceID == id else { throw OutputError.deviceUnavailable }
        speech.deviceObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { _ in
            played.continuation.yield(false)
            played.continuation.finish()
        }
        player.play()
        var completion = played.stream.makeAsyncIterator()
        let finished = await completion.next()
        player.stop()
        try requireCurrent(speech)
        guard finished == true else { throw OutputError.deviceUnavailable }
    }

    public func enqueuePCM(
        _ pcm: Data,
        outputID: String,
        onStateChange: @escaping @MainActor @Sendable (Bool) -> Void
    ) throws {
        try Task.checkCancellation()
        let sampleCount = pcm.count / MemoryLayout<Float>.stride
        guard sampleCount > 0 else { return }
        if current != nil { stop() }
        if let active = stream, active.broken || active.outputID != outputID {
            stopStream()
        }
        let active: Stream
        if let existing = stream {
            active = existing
        } else {
            guard let device = Self.outputDevices().first(where: { $0.device.id == outputID }) else {
                throw OutputError.deviceUnavailable
            }
            let created = Stream(outputID: outputID)
            let outputUnit = created.engine.outputNode.auAudioUnit
            try outputUnit.setDeviceID(device.objectID)
            created.engine.attach(created.player)
            created.engine.connect(created.player, to: created.engine.mainMixerNode, format: created.format)
            try created.engine.start()
            guard outputUnit.deviceID == device.objectID else {
                created.stop()
                throw OutputError.deviceUnavailable
            }
            let generation = streamGeneration
            created.deviceObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: created.engine, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.streamGeneration == generation else { return }
                    self.stream?.broken = true
                }
            }
            created.player.play()
            stream = created
            active = created
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: active.format, frameCapacity: AVAudioFrameCount(sampleCount)
        ) else {
            throw OutputError.synthesisFailed
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        if let channel = buffer.floatChannelData?[0] {
            pcm.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(channel, base, sampleCount * MemoryLayout<Float>.stride)
            }
        }
        let generation = streamGeneration
        pendingStreamBuffers += 1
        onStateChange(true)
        active.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.pendingStreamBuffers = max(0, self.pendingStreamBuffers - 1)
                if self.pendingStreamBuffers == 0 {
                    onStateChange(false)
                }
            }
        }
    }

    public func stop() {
        clone?.stop()
        clone = nil
        stopStream()
        let speech = current
        current = nil
        speech?.stop()
    }

    private func stopStream() {
        streamGeneration &+= 1
        pendingStreamBuffers = 0
        stream?.stop()
        stream = nil
    }

    private func requireCurrent(_ speech: Speech) throws {
        try Task.checkCancellation()
        guard current === speech else { throw CancellationError() }
    }

    private static func outputDevices() -> [(objectID: AudioObjectID, device: InterpreterDevice)] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = Array(repeating: AudioObjectID(0), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !devices.isEmpty,
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr
        else { return [] }

        return devices.compactMap { device in
            var streams = property(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize) == noErr, streamSize > 0,
                let uid = deviceString(device, kAudioDevicePropertyDeviceUID),
                let name = deviceString(device, kAudioObjectPropertyName)
            else { return nil }
            return (device, InterpreterDevice(id: uid, name: name))
        }
    }

    private static func deviceString(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func property(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
