import MeetingTranslatorCore
import SwiftUI

@MainActor
@Observable
final class InterpreterSession {
    enum Mode: String, CaseIterable {
        case speak = "Speak"
        case both = "Interpreter"
    }
    enum Voice: String, CaseIterable {
        case live
        case saved
        case system

        var title: String {
            switch self {
            case .live: "My voice (live)"
            case .saved: "My voice (saved sample)"
            case .system: "Kyoko"
            }
        }

        @MainActor var previewVoice: InterpreterVoice? {
            switch self {
            case .live: nil
            case .saved: InterpreterVoiceSetup.isInstalled ? .clone : nil
            case .system: .system
            }
        }
    }
    enum Phase { case idle, preview, starting, listening, stopping }

    private(set) var phase: Phase = .idle
    private(set) var level = 0.0
    private(set) var turn: (english: String, japanese: String)?
    @ObservationIgnored private var lastAudio = ContinuousClock.now
    private(set) var detecting = false
    private(set) var translating = false
    private(set) var speaking = false
    var message: String?
    private let input = InterpreterInput()
    private let output = InterpreterOutput()
    private let echo = EchoInterpreter()
    private var job: Task<Void, Never>?
    private var playback: Task<Void, Never>?

    func start(_ store: TranslatorStore, mode: Mode, mic: String, sink: String, voice: Voice) {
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
                try await echo.start()
                try Task.checkCancellation()
                try await run(store, mic: mic, sink: sink, voice: voice)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
            phase = .stopping
            input.stop()
            echo.stop()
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
        echo.stop()
    }

    private enum PlaybackItem: Sendable {
        case pcm(Data)
        case system(String)
    }

    private func run(_ store: TranslatorStore, mic: String, sink: String, voice: Voice) async throws {
        let clips = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(5))
        let speech = AsyncStream<PlaybackItem>.makeStream(bufferingPolicy: .bufferingOldest(64))
        defer {
            clips.continuation.finish()
            speech.continuation.finish()
        }
        let frames = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(25))
        defer {
            frames.continuation.finish()
            detecting = false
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
                    if let clip, case .dropped = clips.continuation.yield(clip) {
                        throw Failure("Translation fell behind. Restart Interpreter and repeat the last sentence.")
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
                for await item in speech.stream {
                    try Task.checkCancellation()
                    switch item {
                    case .pcm(let pcm):
                        try output.enqueuePCM(pcm, outputID: sink) { active in
                            self.speaking = active
                        }
                    case .system(let text):
                        speaking = true
                        try await output.speak(text, outputID: sink, voice: .system)
                        speaking = false
                    }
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
            var sawEnglish = false
            var sawJapanese = false
            var dropped = false
            let nonEmpty = try await echo.interpret(
                clip,
                voice: voice.rawValue,
                onText: { english, japanese in
                    sawEnglish = !english.isEmpty
                    sawJapanese = !japanese.isEmpty
                    guard sawEnglish, sawJapanese else { return }
                    message = nil
                    turn = (english, japanese)
                    if voice == .system {
                        if case .dropped = speech.continuation.yield(.system(japanese)) {
                            dropped = true
                        }
                    }
                },
                onAudio: { pcm in
                    if case .dropped = speech.continuation.yield(.pcm(pcm)) {
                        dropped = true
                    }
                }
            )
            translating = false
            try Task.checkCancellation()
            if dropped {
                throw Failure("Speech playback fell behind. Start again and repeat the last sentences.")
            }
            if !nonEmpty {
                if !sawEnglish {
                    message = "Speech detected, but no words recognized. Try again closer to the microphone."
                } else {
                    message = "No Japanese translation. Please repeat the sentence."
                }
            }
        }
    }
}

struct InterpreterView: View {
    @EnvironmentObject private var store: TranslatorStore
    @State private var session = InterpreterSession()
    @State private var recordingVoice = false
    @AppStorage("interpreter.echoVoice") private var voice = InterpreterSession.Voice.live
    @State private var voices: [InterpreterSession.Voice] = [.live, .system]
    @State private var mode = InterpreterSession.Mode.speak
    @State private var inputs: [InterpreterMic] = []
    @State private var outputs: [InterpreterDevice] = []
    @AppStorage("interpreter.input") private var mic = ""
    @AppStorage("interpreter.output") private var sink = ""

    private var running: Bool { session.phase != .idle }
    private var status: String {
        switch session.phase {
        case .idle:
            if store.status == nil { return "Connecting…" }
            if mic.isEmpty { return "Choose a microphone" }
            if sink.isEmpty { return "Choose an output" }
            return "Ready"
        case .preview: return "Testing voice…"
        case .starting: return "Starting…"
        case .stopping: return "Stopping…"
        case .listening:
            if session.detecting { return "Hearing speech…" }
            if session.speaking { return "Speaking Japanese" }
            return session.translating ? "Translating…" : "Listening for English"
        }
    }

    @State private var setup = EchoSetup.shared
    @State private var levels = Array(repeating: 0.0, count: 48)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var blackHole: Bool {
        outputs.first(where: { $0.id == sink })?.name == "BlackHole 2ch"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Picker("Mode", selection: $mode) {
                        Text("Speak").tag(InterpreterSession.Mode.speak)
                        Text("Speak + captions").tag(InterpreterSession.Mode.both)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize().disabled(running)
                    Spacer()
                    Label("On device", systemImage: "lock.fill")
                        .font(.callout).foregroundStyle(.secondary)
                        .help("Speech is processed locally on this Mac.")
                }

                if !setup.installed { installation }

                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 0) {
                        transcript("English", icon: "mic.fill", text: session.turn?.english,
                                   hint: running ? "Speak, then pause." : "Your speech will appear here.")
                        transcript("Japanese", icon: "speaker.wave.2.fill", text: session.turn?.japanese,
                                   hint: "Your translation will appear here.", highlighted: true)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .overlay {
                        Image(systemName: "arrow.right")
                            .font(.body.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(.regularMaterial, in: Circle())
                            .accessibilityHidden(true)
                    }
                    Divider()
                    controls.padding(16)
                }
                .background(.background, in: panel)
                .clipShape(panel)
                .overlay(panel.stroke(.primary.opacity(0.12), lineWidth: 1))
                .shadow(color: .black.opacity(0.04), radius: 5, y: 2)

                if !running && store.isSessionActive {
                    Label("End the current Live session before starting.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if let message = session.message {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if mode == .both {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Incoming captions", systemImage: "captions.bubble").font(.headline)
                        let text = running ? store.live.rows.suffix(4).compactMap { $0.english?.text }.joined(separator: "\n") : ""
                        Text(text.isEmpty ? "Incoming Japanese audio will appear here in English." : text)
                            .foregroundStyle(text.isEmpty ? .secondary : .primary).textSelection(.enabled)
                        Text("Both directions stop when you leave. Live history settings apply to captions.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.45), in: panel)
                }
                settings
            }
            .padding(24)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: session.level) { _, level in
            levels.removeFirst()
            levels.append(min(1, sqrt(max(0, level))))
        }
        .onChange(of: running) { _, active in
            if !active { levels = Array(repeating: 0, count: levels.count) }
        }
        .sheet(isPresented: $recordingVoice) {
            VoiceRecorderSheet(mic: mic, microphoneName: inputs.first { $0.id == mic }?.name ?? "Microphone") {
                refresh()
                if voices.contains(.saved) { voice = .saved }
            }
        }
        .onAppear(perform: refresh)
        .onDisappear { session.stop() }
        .onChange(of: store.isSessionActive) { _, active in
            if mode == .both && !active && session.phase == .listening { session.stop() }
            if mode == .speak && active && session.phase == .listening { session.stop() }
        }
    }

    private var panel: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    private func transcript(_ title: String, icon: String, text: String?, hint: String, highlighted: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(highlighted ? Color.accentColor : .primary)
            if let text, !text.isEmpty {
                Text(text).font(.system(size: 21, weight: .medium)).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else {
                Text(hint).font(.system(size: 17)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24).frame(maxWidth: .infinity, minHeight: 152, maxHeight: .infinity, alignment: .topLeading)
        .background { Rectangle().fill(highlighted ? Color.accentColor.opacity(0.065) : .clear) }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            if running {
                Button("Stop", systemImage: "stop.fill") { session.stop() }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                    .disabled(session.phase == .stopping)
            } else {
                Button("Start", systemImage: "mic.fill") {
                    session.start(store, mode: mode, mic: mic, sink: sink, voice: voice)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!setup.installed || mic.isEmpty || sink.isEmpty || store.status == nil || store.isSessionActive)
            }
            Text(!setup.installed ? "Setup required" : status)
                .font(.body.weight(.medium)).foregroundStyle(.secondary).layoutPriority(1)
            Spacer(minLength: 0)
            GeometryReader { box in
                HStack(spacing: 0) {
                    ForEach(levels.indices, id: \.self) { i in
                        Capsule().fill(running ? Color.accentColor : Color.secondary.opacity(0.45))
                            .frame(width: max(1, box.size.width / 86), height: 3 + levels[i] * 27)
                            .frame(maxWidth: .infinity)
                    }
                }.frame(height: 30)
            }
            .frame(maxWidth: 210, minHeight: 30, maxHeight: 30)
            .animation(reduceMotion ? nil : .linear(duration: 0.075), value: levels)
            .accessibilityElement().accessibilityLabel("Microphone level")
            .accessibilityValue(Text(session.level, format: .percent.precision(.fractionLength(0))))
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Audio").font(.headline)
                Spacer()
                Button("Refresh devices", systemImage: "arrow.clockwise", action: refresh)
                    .buttonStyle(.borderless).font(.callout)
            }
            VStack(spacing: 0) {
                deviceRow("Microphone", "mic") {
                    Picker("Microphone", selection: $mic) {
                        Text("Choose input").tag("")
                        ForEach(inputs) { Text($0.name).tag($0.id) }
                    }.labelsHidden()
                }
                Divider()
                deviceRow("Voice", "waveform") {
                    Picker("Voice", selection: $voice) {
                        ForEach(voices, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden()
                }
                Divider()
                deviceRow("Output", "speaker.wave.2") {
                    Picker("Japanese output", selection: $sink) {
                        Text("Choose output").tag("")
                        ForEach(outputs) { Text($0.name).tag($0.id) }
                    }.labelsHidden()
                }
            }
            .padding(.horizontal, 14)
            .background(.quaternary.opacity(0.45), in: panel)
            .overlay(panel.stroke(.primary.opacity(0.07)))
            HStack(spacing: 16) {
                Button("Record my voice…", systemImage: "waveform.badge.plus") {
                    recordingVoice = true
                }.disabled(mic.isEmpty || store.isSessionActive)
                if let preview = voice.previewVoice {
                    Button("Test voice", systemImage: "play.fill") { session.preview(sink: sink, voice: preview) }
                        .disabled(sink.isEmpty)
                }
            }.buttonStyle(.borderless)
            Label(blackHole
                  ? "Select BlackHole 2ch as your call microphone. Voice tests are audible in the call."
                  : "Use headphones to avoid feedback. Choose BlackHole 2ch to send audio to a call.",
                  systemImage: blackHole ? "phone" : "headphones")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.disabled(running)
    }

    private func deviceRow<Content: View>(_ title: String, _ icon: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            Text(title)
            Spacer(minLength: 4)
            content().pickerStyle(.menu).buttonStyle(.borderless).lineLimit(1)
        }.frame(minHeight: 42)
    }

    private var installation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Set up on-device translation", systemImage: "arrow.down.circle").font(.headline)
            Text("Download Echo 2B once (3.7 GB). Your voice stays on this Mac.")
                .foregroundStyle(.secondary)
            if setup.downloading {
                HStack {
                    ProgressView(value: setup.progress)
                    Text(setup.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    Button("Cancel") { setup.cancel() }
                }
            } else {
                if let error = setup.error { Text(error).foregroundStyle(.orange) }
                Button(setup.error == nil ? "Download model" : "Retry download") {
                    Task { await setup.download() }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08), in: panel)
    }

    private func refresh() {
        voices = InterpreterVoice.available.contains(.clone) ? [.live, .saved, .system] : [.live, .system]
        if !voices.contains(voice) { voice = .live }
        inputs = InterpreterInput.devices()
        outputs = InterpreterOutput.devices()
        if !inputs.contains(where: { $0.id == mic }) { mic = inputs.first?.id ?? "" }
        if !sink.isEmpty && !outputs.contains(where: { $0.id == sink }) {
            sink = ""
        }
    }
}
