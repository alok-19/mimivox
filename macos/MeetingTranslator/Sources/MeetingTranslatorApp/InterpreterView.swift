import MeetingTranslatorCore
import SwiftUI

@MainActor
@Observable
final class InterpreterSession {
    enum Mode: String, CaseIterable {
        case speak = "Speak"
        case both = "Interpreter"
    }
    enum Phase { case idle, preview, starting, listening, stopping }

    private(set) var phase: Phase = .idle
    private(set) var level = 0.0
    private(set) var turn: MeetingTranslatorAPIClient.InterpretedTurn?
    @ObservationIgnored private var lastAudio = ContinuousClock.now
    private(set) var detecting = false
    private(set) var partial = ""
    private var previewTask: Task<Void, Never>?
    private(set) var translating = false
    private(set) var speaking = false
    var message: String?
    private let input = InterpreterInput()
    private let output = InterpreterOutput()
    private var job: Task<Void, Never>?
    private var playback: Task<Void, Never>?

    func start(_ store: TranslatorStore, mode: Mode, mic: String, sink: String, voice: InterpreterVoice) {
        guard phase == .idle else { return }
        phase = .starting
        message = nil
        turn = nil
        job = Task {
            var ownedSession: String?
            do {
                if mode == .both {
                    guard #available(macOS 14.2, *) else {
                        throw Failure("Incoming captions require macOS 14.2 or later.")
                    }
                    guard store.canStartSession, store.settings.systemAudioDevice.isEmpty else {
                        throw Failure("End any live session and select native system audio in Settings.")
                    }
                    if store.readAloud.isEnabled {
                        throw Failure("Turn off Read Aloud in Live before using Interpreter.")
                    }
                    try Task.checkCancellation()
                    let started = await Task {
                        await store.startLiveSession(source: .systemAudio, pair: .japaneseToEnglish)
                    }.value
                    guard let id = started else {
                        throw Failure("Could not start incoming captions. Check Live and system audio access.")
                    }
                    ownedSession = id
                }
                try Task.checkCancellation()
                try await run(store, mic: mic, sink: sink, voice: voice)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
            phase = .stopping
            input.stop()
            playback?.cancel()
            output.stop()
            if let ownedSession, store.status?.sessionID == ownedSession, store.isSessionActive {
                await Task { await store.stopSession() }.value
            }
            level = 0
            speaking = false
            translating = false
            playback = nil
            job = nil
            phase = .idle
        }
    }

    func preview(sink: String, voice: InterpreterVoice) {
        guard phase == .idle else { return }
        phase = .preview
        message = nil
        job = Task {
            do {
                try await output.speak("こんにちは。声は聞こえますか？", outputID: sink, voice: voice)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
            output.stop()
            job = nil
            phase = .idle
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    func stop() {
        guard phase != .idle else { return }
        phase = .stopping
        job?.cancel()
        playback?.cancel()
        input.stop()
        output.stop()
    }

    private func run(_ store: TranslatorStore, mic: String, sink: String, voice: InterpreterVoice) async throws {
        let clips = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(5))
        let speech = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(5))
        defer {
            clips.continuation.finish()
            speech.continuation.finish()
        }
        let frames = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(25))
        defer {
            frames.continuation.finish()
            previewTask?.cancel()
            previewTask = nil
            detecting = false
            partial = ""
        }
        try await input.start(inputID: mic, onLevel: { [weak self] in self?.level = $0 }) { [weak self] data in
            self?.lastAudio = .now
            if case .dropped = frames.continuation.yield(data) {
                self?.message = "The microphone stream fell behind. Restart Interpreter."
                self?.stop()
            }
        }
        try Task.checkCancellation()
        phase = .listening
        lastAudio = .now
        let watchdog = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                if lastAudio.duration(to: .now) > .seconds(3) {
                    message = "No microphone audio. Check the selected input and start again."
                    stop()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        let detection = Task {
            let stream = UUID()
            var turns = InterpreterTurns()
            do {
                for await samples in frames.stream {
                    try Task.checkCancellation()
                    let scores = try await store.speechActivity(samples, stream: stream)
                    try Task.checkCancellation()
                    let clip = turns.append(samples, scores: scores)
                    detecting = turns.detecting
                    if let clip {
                        previewTask?.cancel()
                        previewTask = nil
                        if case .dropped = clips.continuation.yield(clip) {
                            throw Failure("Translation fell behind. Restart Interpreter and repeat the last sentence.")
                        }
                    } else if let draft = turns.preview, previewTask == nil, !translating {
                        previewTask = Task {
                            let result = try? await store.interpret(draft, preview: true)
                            guard !Task.isCancelled else { return }
                            if let result, !result.english.isEmpty { partial = result.english }
                            previewTask = nil
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    message = error.localizedDescription
                    stop()
                }
            }
        }
        defer { detection.cancel() }
        playback = Task {
            do {
                for await line in speech.stream {
                    try Task.checkCancellation()
                    speaking = true
                    try await output.speak(line, outputID: sink, voice: voice)
                    speaking = false
                }
            } catch {
                if !Task.isCancelled {
                    message = error.localizedDescription
                    stop()
                }
            }
        }
        for await clip in clips.stream {
            try Task.checkCancellation()
            translating = true
            let result = try await store.interpret(clip)
            translating = false
            try Task.checkCancellation()
            partial = ""
            guard !result.english.isEmpty else {
                message = "Speech detected, but no words recognized. Try again closer to the microphone."
                continue
            }
            message = nil
            turn = result
            guard !result.japanese.isEmpty else {
                throw Failure("No Japanese translation. Please repeat the sentence.")
            }
            if case .dropped = speech.continuation.yield(result.japanese) {
                throw Failure("Speech playback fell behind. Start again and repeat the last sentences.")
            }
        }
    }
}

struct InterpreterView: View {
    @EnvironmentObject private var store: TranslatorStore
    @State private var session = InterpreterSession()
    @State private var recordingVoice = false
    @AppStorage("interpreter.voice") private var voice = InterpreterVoice.system
    @State private var voices = InterpreterVoice.available
    @State private var mode = InterpreterSession.Mode.speak
    @State private var inputs: [InterpreterMic] = []
    @State private var outputs: [InterpreterDevice] = []
    @AppStorage("interpreter.input") private var mic = ""
    @AppStorage("interpreter.output") private var sink = ""

    private var running: Bool { session.phase != .idle }
    private var status: String {
        switch session.phase {
        case .idle: return "Ready"
        case .preview: return "Testing voice…"
        case .starting: return "Starting…"
        case .stopping: return "Stopping…"
        case .listening:
            if session.detecting { return "Hearing speech…" }
            if session.speaking { return "Speaking Japanese" }
            return session.translating ? "Translating…" : "Listening for English"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("Mode", selection: $mode) {
                    ForEach(InterpreterSession.Mode.allCases, id: \.self) { Text($0.rawValue) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 320).disabled(running)
                Text(mode == .both
                     ? "Speak English and see English captions for incoming Japanese audio."
                     : "Speak English to send business-casual Japanese to your audio output.")
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Microphone", selection: $mic) {
                            Text("Choose input").tag("")
                            ForEach(inputs) { Text($0.name).tag($0.id) }
                        }
                        HStack {
                            Picker("Voice", selection: $voice) {
                                ForEach(voices, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            Button("Record my voice…", systemImage: "waveform.badge.plus") {
                                recordingVoice = true
                            }.disabled(mic.isEmpty || store.isSessionActive)
                        }
                        Picker("Japanese output", selection: $sink) {
                            Text("Choose output").tag("")
                            ForEach(outputs) { Text($0.name).tag($0.id) }
                        }
                        HStack {
                            Text(outputs.first(where: { $0.id == sink })?.name == "BlackHole 2ch"
                                 ? "Select BlackHole 2ch as the microphone in your call. Test voice also goes to the call."
                                 : "Use headphones to prevent feedback. Choose BlackHole 2ch to send speech to a call.")
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh devices", systemImage: "arrow.clockwise", action: refresh)
                        }
                    }.padding(10)
                }.disabled(running)
                HStack(spacing: 12) {
                    if running {
                        Button("Stop", role: .destructive) { session.stop() }
                            .disabled(session.phase == .stopping)
                    } else {
                        Button("Start", systemImage: "mic.fill") {
                            session.start(store, mode: mode, mic: mic, sink: sink, voice: voice)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(mic.isEmpty || sink.isEmpty || store.status == nil || store.isSessionActive)
                    }
                    if !running {
                        Button("Test voice") { session.preview(sink: sink, voice: voice) }
                            .disabled(sink.isEmpty)
                            .help("Play a Japanese sentence through the selected output.")
                    }
                    Text(status)
                    ProgressView(value: min(1, max(0, session.level))).frame(maxWidth: 150)
                        .accessibilityLabel("Microphone level")
                }
                if !running && store.isSessionActive {
                    Text("End the current Live session before starting.").foregroundStyle(.secondary)
                }
                if let message = session.message {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                line("Your English", session.partial.isEmpty ? session.turn?.english : session.partial)
                line("Spoken Japanese", session.partial.isEmpty ? session.turn?.japanese : nil)
                if mode == .both {
                    Divider()
                    line("Incoming captions", running ? store.live.rows.suffix(4).compactMap { $0.english?.text }.joined(separator: "\n") : nil)
                    Text("Interpreter starts a Live session. Leaving this view stops both directions. Live history settings apply.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.padding(24).frame(maxWidth: 850, alignment: .leading)
        }
        .sheet(isPresented: $recordingVoice) {
            VoiceRecorderSheet(mic: mic, microphoneName: inputs.first { $0.id == mic }?.name ?? "Microphone") {
                refresh()
                voice = .clone
            }
        }
        .onAppear(perform: refresh)
        .onDisappear { session.stop() }
        .onChange(of: store.isSessionActive) { _, active in
            if mode == .both && !active && session.phase == .listening { session.stop() }
            if mode == .speak && active && session.phase == .listening { session.stop() }
        }
    }

    private func line(_ title: String, _ text: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).foregroundStyle(.secondary)
            Text(text?.isEmpty == false ? text ?? "" : "…").font(.title3).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func refresh() {
        voices = InterpreterVoice.available
        if !voices.contains(voice) { voice = .system }
        inputs = InterpreterInput.devices()
        outputs = InterpreterOutput.devices()
        if !inputs.contains(where: { $0.id == mic }) { mic = inputs.first?.id ?? "" }
        if !outputs.contains(where: { $0.id == sink }) {
            sink = outputs.first(where: { $0.name == "BlackHole 2ch" })?.id ?? ""
        }
    }
}
