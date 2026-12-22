import MeetingTranslatorCore
import SwiftUI

/// The toolbar's way into interpretation: a button that reads as on while it
/// runs, opening the switch and its settings.
struct InterpretButton: View {
    var interpreter: InterpreterController
    @Binding var showsSettings: Bool
    var recordVoice: () -> Void

    var body: some View {
        Button {
            showsSettings.toggle()
        } label: {
            Label(L10n.text("Interpret"), systemImage: "mic.and.signal.meter")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(interpreter.isRunning ? Color.accentColor : Color.primary)
        }
        .help(L10n.text("Speak Japanese in the meeting: interpret your English"))
        .accessibilityValue(interpreter.statusText)
        .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
            InterpretPanel(interpreter: interpreter, recordVoice: recordVoice)
        }
    }
}

struct InterpretPanel: View {
    @Bindable var interpreter: InterpreterController
    var recordVoice: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(get: { interpreter.isOn }, set: { interpreter.setOn($0) })) {
                Text(L10n.text("Interpret my English into Japanese"))
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            Text(interpreter.statusText)
                .font(.callout)
                .foregroundStyle(interpreter.blocker == nil ? Color.secondary : Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
            if let message = interpreter.message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            engine
            if interpreter.choice == .onDevice && !interpreter.echoInstalled { EchoDownload(interpreter: interpreter) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text(L10n.text("Microphone"))
                    Picker(L10n.text("Microphone"), selection: $interpreter.mic) {
                        Text(L10n.text("Choose input")).tag("")
                        ForEach(interpreter.inputs) { Text($0.name).tag($0.id) }
                    }
                }
                if interpreter.choice == .onDevice {
                    GridRow {
                        Text(L10n.text("Voice"))
                        Picker(L10n.text("Voice"), selection: $interpreter.voice) {
                            ForEach(interpreter.voices, id: \.self) { Text(L10n.text($0.title)).tag($0) }
                        }
                    }
                }
                GridRow {
                    Text(L10n.text("Output"))
                    Picker(L10n.text("Japanese output"), selection: $interpreter.sink) {
                        Text(L10n.text("Choose output")).tag("")
                        ForEach(interpreter.outputs) { Text($0.name).tag($0.id) }
                    }
                }
            }
            .labelsHidden()
            HStack(spacing: 12) {
                if interpreter.choice == .onDevice {
                    Button(L10n.text("Record my voice…"), action: recordVoice)
                        .disabled(interpreter.mic.isEmpty || interpreter.isRunning)
                    if interpreter.voice.previewVoice != nil {
                        Button(L10n.text("Test voice"), systemImage: "play.fill") { interpreter.testVoice() }
                            .disabled(interpreter.sink.isEmpty || interpreter.isRunning || interpreter.previewing)
                    }
                }
                Spacer(minLength: 0)
                Button(L10n.text("Refresh devices"), systemImage: "arrow.clockwise") { interpreter.refreshDevices() }
                    .labelStyle(.iconOnly)
                    .help(L10n.text("Refresh devices"))
            }
            .buttonStyle(.borderless)
            Label(
                L10n.text(
                    interpreter.sendsToBlackHole
                        ? "Select BlackHole 2ch as your call microphone. Voice tests are audible in the call."
                        : "Use headphones to avoid feedback. Choose BlackHole 2ch to send audio to a call."),
                systemImage: interpreter.sendsToBlackHole ? "phone" : "headphones"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            interpreter.refreshDevices()
            interpreter.refreshKey()
        }
    }

    private var engine: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(
                L10n.text("Engine"),
                selection: Binding(get: { interpreter.choice }, set: { interpreter.choose($0) })
            ) {
                Text(L10n.text("On this Mac")).tag(InterpreterEngineChoice.onDevice)
                Text(L10n.text("Online · OpenAI")).tag(InterpreterEngineChoice.online)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(interpreter.offlineLocked && interpreter.choice == .onDevice)
            if interpreter.offlineLocked {
                caption(InterpreterBlocker.offlineLocked.message)
            } else if interpreter.choice == .online {
                caption("Sends your microphone to OpenAI and bills your key about $0.034 per minute.")
            }
            if interpreter.hasKey {
                Button(L10n.text("Remove key")) { interpreter.removeKey() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(L10n.text(text))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct EchoDownload: View {
    var interpreter: InterpreterController

    var body: some View {
        let setup = interpreter.echoSetup
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Download Echo 2B once (3.7 GB). Your voice stays on this Mac."))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if setup.downloading {
                HStack {
                    ProgressView(value: setup.progress)
                    Text(setup.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    Button(L10n.text("Cancel")) { setup.cancel() }
                }
            } else {
                if let error = setup.error {
                    Text(error).font(.callout).foregroundStyle(Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(L10n.text(setup.error == nil ? "Download model" : "Retry download")) {
                    interpreter.downloadEcho()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Below the captions while interpretation is on: what it heard, what it said, and the way out.
struct InterpreterStrip: View {
    var interpreter: InterpreterController
    var columnWidth: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LevelMeter(level: interpreter.level, active: interpreter.isRunning)
                Text(interpreter.statusText)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(interpreter.blocker == nil ? Color.secondary : Palette.warning)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Label(
                    L10n.text(interpreter.choice == .online ? "Online · OpenAI" : "On this Mac"),
                    systemImage: interpreter.choice == .online ? "network" : "lock.fill"
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                Button(L10n.text("Turn Off")) { interpreter.setOn(false) }
                    .controlSize(.small)
                    .fixedSize()
            }
            if !interpreter.english.isEmpty {
                Text(interpreter.english)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.head)
            }
            if !interpreter.japanese.isEmpty {
                Text(interpreter.japanese)
                    .font(.title3)
                    .lineLimit(2)
                    .truncationMode(.head)
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: columnWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interpreter-strip")
    }
}

private struct LevelMeter: View {
    var level: Double
    var active: Bool

    var body: some View {
        let height = min(1, sqrt(max(0, level)))
        HStack(spacing: 2) {
            ForEach(Array([0.55, 1.0, 0.75].enumerated()), id: \.offset) { _, weight in
                Capsule()
                    .fill(active ? Color.accentColor : Color.secondary.opacity(0.45))
                    .frame(width: 3, height: 3 + height * weight * 13)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityElement()
        .accessibilityLabel(L10n.text("Microphone level"))
        .accessibilityValue(Text(level, format: .percent.precision(.fractionLength(0))))
    }
}

/// Shown before online interpretation can be chosen.
struct OnlineApprovalSheet: View {
    var needsKey: Bool
    var cancel: () -> Void
    /// Returns what went wrong, or nil once approved.
    var approve: (String) -> String?
    @State private var key = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "network").font(.title).foregroundStyle(.tint)
                Text(L10n.text("Use online interpretation?")).font(.title2.bold())
            }
            VStack(alignment: .leading, spacing: 10) {
                point(
                    "mic",
                    "While interpretation is on, your microphone audio is sent to OpenAI, which returns the Japanese speech and text.")
                point("creditcard", "OpenAI bills your API key about $0.034 per minute.")
                point("captions.bubble", "Meeting captions stay on this Mac.")
            }
            if needsKey {
                VStack(alignment: .leading, spacing: 6) {
                    SecureField(L10n.text("OpenAI API key"), text: $key)
                        .textFieldStyle(.roundedBorder)
                    Text(L10n.text("Kept in your login Keychain."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L10n.text("Cancel"), action: cancel).keyboardShortcut(.cancelAction)
                Button(L10n.text("Use Online")) { error = approve(key) }
                    .buttonStyle(.borderedProminent)
                    .disabled(needsKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(L10n.text(text)).fixedSize(horizontal: false, vertical: true)
        }
    }
}
