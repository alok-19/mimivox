import MeetingTranslatorCore
import SwiftUI

struct VoiceRecorderSheet: View {
    private enum Phase {
        case setup, installing, ready, starting, recording, review, listening, synthesizing
    }

    let mic: String
    let microphoneName: String
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = InterpreterVoiceSetup.isInstalled ? .ready : .setup
    @State private var installer = InterpreterVoiceSetup()
    @State private var recording = InterpreterRecording()
    @State private var draft: VoiceReference?
    @State private var player: InterpreterOutput?
    @State private var task: Task<Void, Never>?
    @State private var elapsed = 0.0
    @State private var levels = Array(repeating: 0.0, count: 100)
    @State private var japanese = true
    @State private var transcript = ""
    @State private var error: String?
    @State private var speakers: [InterpreterDevice] = []
    @State private var monitor = ""

    private var script: String {
        japanese
            ? "お疲れさまです。さっき資料を見ました。あとで少しお話しできますか？"
            : "Hey, I just looked through the notes you sent me. Do you have a few minutes to chat later today?"
    }

    private var reviewing: Bool {
        phase == .review || phase == .listening || phase == .synthesizing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "waveform.badge.mic").font(.title).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("My voice").font(.title2.bold())
                    Label(microphoneName, systemImage: "mic").foregroundStyle(.secondary)
                }
                Spacer()
                Label("On this Mac", systemImage: "lock").foregroundStyle(.secondary)
            }
            if phase == .setup || phase == .installing {
                Text("Download the local voice model and its audio tools once. Your recording stays on this Mac.")
                if phase == .installing {
                    HStack { ProgressView().controlSize(.small); Text("Preparing the voice model…") }
                }
            } else {
                if reviewing {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("What you said").font(.headline)
                        TextField("Exact transcript", text: $transcript, axis: .vertical)
                            .lineLimit(2...4).textFieldStyle(.roundedBorder).disabled(phase != .review)
                        Text("Edit the text if you said something different.").foregroundStyle(.secondary)
                    }
                } else {
                    prompt
                }
                waveform
                if reviewing { playback }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                actions
            }
        }
        .padding(24)
        .frame(width: 510)
        .onAppear {
            speakers = InterpreterOutput.monitorDevices()
            monitor = speakers.first?.id ?? ""
        }
        .onDisappear {
            task?.cancel()
            installer.cancel()
            recording.cancel()
            player?.stop()
            draft?.discard()
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Read aloud").font(.headline)
                Spacer()
                Picker("Script", selection: $japanese) {
                    Text("Japanese").tag(true)
                    Text("English").tag(false)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 166).disabled(phase != .ready)
            }
            Text(script).font(.title3.weight(.medium)).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
            if japanese {
                Text("Otsukaresama desu. Sakki shiryō o mimashita. Ato de sukoshi ohanashi dekimasu ka?")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var waveform: some View {
        VStack(spacing: 8) {
            Canvas { context, size in
                let step = size.width / CGFloat(levels.count)
                for (index, level) in levels.enumerated() {
                    let height = max(3, size.height * sqrt(min(1, level)))
                    let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2,
                                      width: step * 0.64, height: height)
                    let color: Color = Double(index) < elapsed * 10
                        ? (phase == .recording ? .red : .accentColor) : .secondary.opacity(0.3)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(color))
                }
            }.frame(height: 52).accessibilityHidden(true)
            HStack {
                Text(reviewing ? "Your recording" : "Speak naturally for 5 to 10 seconds.")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(elapsed, specifier: "%.1f") / 10 s").monospacedDigit()
            }.font(.callout)
        }.padding(14).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
    }

    private var playback: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Listen on", selection: $monitor) {
                if speakers.isEmpty { Text("Connect headphones or speakers").tag("") }
                ForEach(speakers) { Text($0.name).tag($0.id) }
            }.disabled(phase != .review)
            if phase == .review {
                HStack {
                    Button("Play recording", systemImage: "play.fill") { play(clone: false) }
                    Button("Preview Japanese", systemImage: "waveform") { play(clone: true) }
                        .disabled(emptyTranscript)
                }.disabled(monitor.isEmpty)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(phase == .listening ? "Playing recording…" : "Previewing your Japanese voice…")
                    Spacer()
                    Button("Stop") {
                        task?.cancel()
                        player?.stop()
                        phase = .review
                    }
                }
            }
        }
    }

    private var emptyTranscript: Bool {
        transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder private var actions: some View {
        switch phase {
        case .setup:
            Button("Download voice model", action: install).buttonStyle(.borderedProminent)
        case .ready:
            Button("Record", systemImage: "record.circle", action: start)
                .buttonStyle(.borderedProminent).tint(.red)
        case .recording:
            Button("Stop recording", systemImage: "stop.fill", action: finish)
                .buttonStyle(.borderedProminent)
        case .review:
            Button("Record again", action: start)
            Button("Use this voice", action: save).disabled(emptyTranscript).buttonStyle(.borderedProminent)
        case .installing, .starting, .listening, .synthesizing:
            EmptyView()
        }
    }

    private func install() {
        error = nil
        phase = .installing
        task = Task {
            do {
                try await installer.install()
                phase = .ready
            } catch {
                self.error = error.localizedDescription
                phase = .setup
            }
        }
    }

    private func start() {
        draft?.discard()
        draft = nil
        elapsed = 0
        levels = Array(repeating: 0, count: 100)
        error = nil
        phase = .starting
        task = Task {
            do {
                draft = try VoiceReference()
                try await recording.start(inputID: mic) { seconds, level in
                    guard phase == .recording else { return }
                    elapsed = seconds
                    let slot = min(99, Int(seconds * 10))
                    levels[slot] = max(levels[slot], level)
                    if seconds >= InterpreterRecording.maximumDuration { finish() }
                }
                phase = .recording
            } catch {
                self.error = error.localizedDescription
                phase = .ready
            }
        }
    }

    private func finish() {
        guard phase == .recording, let draft else { return }
        do {
            try recording.finish(to: draft.audio)
            transcript = script
            phase = .review
        } catch {
            self.error = error.localizedDescription
            phase = .ready
        }
    }

    private func play(clone: Bool) {
        guard let draft else { return }
        let output = InterpreterOutput(reference: draft.directory)
        player = output
        error = nil
        phase = clone ? .synthesizing : .listening
        task = Task {
            defer { output.stop() }
            do {
                if clone {
                    try draft.prepare(transcript: transcript)
                    try await output.speak("こんにちは。今、少しお時間ありますか？", outputID: monitor, voice: .clone)
                } else {
                    try await output.playRecording(draft.audio, outputID: monitor)
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            if !Task.isCancelled { phase = .review }
        }
    }

    private func save() {
        guard let draft else { return }
        do {
            try draft.prepare(transcript: transcript)
            try draft.save()
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
