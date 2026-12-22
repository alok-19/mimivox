import Foundation
import MeetingTranslatorCore
import Observation

/// Interpretation inside a live meeting: the user's switch, the choices that
/// shape a run, and the run itself. `TranslatorStore` owns it, so it keeps
/// going when the Live page is not on screen. `reconcile` is the only place
/// that starts or stops a run.
@MainActor
@Observable
final class InterpreterController {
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

    enum Phase { case idle, starting, listening }

    private enum DefaultsKey {
        static let mic = "interpreter.input"
        static let sink = "interpreter.output"
        static let voice = "interpreter.echoVoice"
        static let engine = "interpreter.engine"
    }

    /// Everything a run is built from. A change to any of it restarts the run.
    private struct Plan: Equatable {
        var choice: InterpreterEngineChoice
        var mic: String
        var sink: String
        /// Nil online, where the service picks the voice.
        var voice: Voice?
    }

    private enum Engine {
        case onDevice(Voice)
        case online(apiKey: String)
    }

    /// The sheet that has to be approved before audio may leave the Mac.
    struct Approval: Identifiable {
        let id = UUID()
        let needsKey: Bool
    }

    /// One run's own microphone, speaker and engine, so a run that is winding
    /// down can never stop its successor's.
    @MainActor private final class Run {
        let plan: Plan
        let input = InterpreterInput()
        let output = InterpreterOutput()
        let echo = EchoInterpreter()
        let online = OnlineInterpreter()
        var task: Task<Void, Never>?

        init(plan: Plan) { self.plan = plan }

        func stop() {
            task?.cancel()
            input.stop()
            output.stop()
            echo.stop()
            online.stop()
        }
    }

    private(set) var isOn = false
    private(set) var phase: Phase = .idle
    private(set) var meeting: InterpreterMeeting = .none
    private(set) var blocker: InterpreterBlocker?
    private(set) var level = 0.0
    private(set) var english = ""
    private(set) var japanese = ""
    private(set) var detecting = false
    private(set) var translating = false
    private(set) var speaking = false
    private(set) var previewing = false
    private(set) var message: String?
    private(set) var inputs: [InterpreterMic] = []
    private(set) var outputs: [InterpreterDevice] = []
    private(set) var voices: [Voice] = [.live, .system]
    /// Online only ever becomes the choice through `approve`.
    private(set) var choice: InterpreterEngineChoice
    private(set) var hasKey = false
    private(set) var offlineLocked = false
    var approval: Approval?

    var mic: String {
        didSet { choiceChanged(mic, forKey: DefaultsKey.mic) }
    }
    var sink: String {
        didSet { choiceChanged(sink, forKey: DefaultsKey.sink) }
    }
    var voice: Voice {
        didSet { choiceChanged(voice.rawValue, forKey: DefaultsKey.voice) }
    }

    let echoSetup = EchoSetup.shared

    @ObservationIgnored private weak var store: TranslatorStore?
    @ObservationIgnored private var run: Run?
    @ObservationIgnored private var turnsOnWhenApproved = false
    @ObservationIgnored private var preview: (task: Task<Void, Never>, output: InterpreterOutput)?
    @ObservationIgnored private var lastAudio = ContinuousClock.now
    /// Set by the snapshot tool, which must not read this Mac's devices or models.
    @ObservationIgnored private var fixtureEchoInstalled: Bool?

    init() {
        let defaults = UserDefaults.standard
        mic = defaults.string(forKey: DefaultsKey.mic) ?? ""
        sink = defaults.string(forKey: DefaultsKey.sink) ?? ""
        voice = defaults.string(forKey: DefaultsKey.voice).flatMap(Voice.init(rawValue:)) ?? .live
        choice = defaults.string(forKey: DefaultsKey.engine).flatMap(InterpreterEngineChoice.init(rawValue:))
            ?? .onDevice
    }

    func attach(to store: TranslatorStore) {
        self.store = store
    }

    private var isFixture: Bool { fixtureEchoInstalled != nil }
    var echoInstalled: Bool { fixtureEchoInstalled ?? echoSetup.installed }
    var isRunning: Bool { phase != .idle }

    var microphoneName: String {
        inputs.first { $0.id == mic }?.name ?? L10n.text("Microphone")
    }

    var sendsToBlackHole: Bool {
        outputs.first { $0.id == sink }?.name == "BlackHole 2ch"
    }

    /// One line on what interpretation is doing, or why it is not.
    var statusText: String {
        if previewing { return L10n.text("Testing voice…") }
        if let blocker { return L10n.text(blocker.message) }
        if !isOn { return L10n.text("Off") }
        switch meeting {
        case .none, .starting: return L10n.text("Starts when the meeting is listening.")
        case .paused: return L10n.text("Paused with the meeting.")
        case .captioning: break
        }
        if phase != .listening { return L10n.text("Starting…") }
        if detecting { return L10n.text("Hearing speech…") }
        if speaking { return L10n.text("Speaking Japanese") }
        return L10n.text(translating ? "Translating…" : "Listening for English")
    }

    func setOn(_ on: Bool) {
        guard on != isOn else { return }
        if on {
            refreshDevices()
            message = nil
            english = ""
            japanese = ""
            refreshKey()
            if choice == .online && !hasKey && !offlineLocked {
                turnsOnWhenApproved = true
                approval = Approval(needsKey: true)
                return
            }
        }
        isOn = on
        reconcile()
    }

    /// Makes the run match the meeting, the switch and the choices.
    func reconcile() {
        guard let store, !store.isSnapshotFixture else { return }
        let previous = meeting
        meeting = InterpreterMeeting(
            state: store.helperFailed || store.status?.health.stopped == true ? nil : store.status?.state,
            pausing: store.activeLiveCommand == .pause,
            ending: store.activeLiveCommand == .end
        )
        offlineLocked = store.privacyStatus.offlineLocked
        blocker = conditions(in: store).blocker
        let decision = InterpreterDecision(isOn: isOn, previous: previous, meeting: meeting, blocker: blocker)
        isOn = decision.isOn
        let plan = decision.runs
            ? Plan(choice: choice, mic: mic, sink: sink, voice: choice == .onDevice ? voice : nil) : nil
        guard run?.plan != plan else { return }
        endRun()
        if let plan { begin(plan, store: store) }
    }

    private func conditions(in store: TranslatorStore) -> InterpreterConditions {
        InterpreterConditions(
            capturesSystemAudio: store.interpreterHearsSystemAudio,
            pair: store.settings.languagePair,
            readAloud: store.readAloud.isEnabled,
            engine: choice,
            offlineLocked: store.privacyStatus.offlineLocked,
            echoInstalled: echoInstalled,
            hasMicrophone: !mic.isEmpty,
            hasOutput: !sink.isEmpty
        )
    }

    private func choiceChanged(_ value: String, forKey key: String) {
        guard !isFixture else { return }
        UserDefaults.standard.set(value, forKey: key)
        reconcile()
    }

    func refreshDevices() {
        guard !isFixture else { return }
        voices = InterpreterVoice.available.contains(.clone) ? [.live, .saved, .system] : [.live, .system]
        if !voices.contains(voice) { voice = .live }
        inputs = InterpreterInput.devices()
        outputs = InterpreterOutput.devices()
        if !inputs.contains(where: { $0.id == mic }) { mic = inputs.first?.id ?? "" }
        if !sink.isEmpty && !outputs.contains(where: { $0.id == sink }) { sink = "" }
        reconcile()
    }

    // MARK: Engine choice

    func refreshKey() {
        guard !isFixture else { return }
        hasKey = OpenAIKey.read() != nil
    }

    func choose(_ next: InterpreterEngineChoice) {
        guard next != choice else { return }
        switch next {
        case .onDevice:
            use(.onDevice)
        case .online:
            guard !offlineLocked else { return }
            refreshKey()
            turnsOnWhenApproved = false
            approval = Approval(needsKey: !hasKey)
        }
    }

    /// Returns what went wrong, or nil once online is the choice.
    func approve(key: String) -> String? {
        if approval?.needsKey == true {
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !key.contains(where: \.isWhitespace) else {
                return L10n.text("That does not look like an API key.")
            }
            guard OpenAIKey.save(key) else { return L10n.text("Could not save the key in the Keychain.") }
        }
        hasKey = true
        approval = nil
        use(.online)
        if turnsOnWhenApproved { setOn(true) }
        turnsOnWhenApproved = false
        return nil
    }

    func cancelApproval() {
        approval = nil
        turnsOnWhenApproved = false
        // Without a key the online choice cannot run, so it does not stay selected.
        if !hasKey { use(.onDevice) }
    }

    func removeKey() {
        guard OpenAIKey.delete() else {
            message = L10n.text("Could not remove the key from the Keychain.")
            return
        }
        hasKey = false
        use(.onDevice)
    }

    private func use(_ next: InterpreterEngineChoice) {
        choice = next
        message = nil
        UserDefaults.standard.set(next.rawValue, forKey: DefaultsKey.engine)
        reconcile()
    }

    func voiceRecorded() {
        refreshDevices()
        if voices.contains(.saved) { voice = .saved }
    }

    func downloadEcho() {
        Task {
            await echoSetup.download()
            reconcile()
        }
    }

    func testVoice() {
        guard run == nil, preview == nil, let preset = voice.previewVoice else { return }
        previewing = true
        message = nil
        let output = InterpreterOutput()
        let sink = sink
        preview = (
            Task {
                do {
                    try await output.speak("こんにちは。声は聞こえますか？", outputID: sink, voice: preset)
                } catch {
                    if !Task.isCancelled { message = error.localizedDescription }
                }
                guard !Task.isCancelled else { return }
                endPreview()
            }, output
        )
    }

    private func endPreview() {
        preview?.task.cancel()
        preview?.output.stop()
        preview = nil
        previewing = false
    }

    private func begin(_ plan: Plan, store: TranslatorStore) {
        endPreview()
        let engine: Engine
        if let voice = plan.voice {
            engine = .onDevice(voice)
        } else if let apiKey = OpenAIKey.read() {
            engine = .online(apiKey: apiKey)
        } else {
            // The key was removed outside MimiVox: ask again instead of failing.
            isOn = false
            hasKey = false
            turnsOnWhenApproved = true
            approval = Approval(needsKey: true)
            return
        }
        let run = Run(plan: plan)
        self.run = run
        phase = .starting
        message = nil
        run.task = Task {
            do {
                switch engine {
                case .onDevice(let voice): try await interpretOnDevice(run, voice: voice, store: store)
                case .online(let apiKey): try await interpretOnline(run, apiKey: apiKey)
                }
            } catch {
                if !Task.isCancelled { fail(run, error.localizedDescription) }
            }
        }
    }

    private func endRun() {
        run?.stop()
        run = nil
        phase = .idle
        level = 0
        detecting = false
        translating = false
        speaking = false
    }

    /// An interpreter failure turns interpretation off and leaves the meeting captioning.
    private func fail(_ failed: Run, _ text: String) {
        guard run === failed else { return }
        endRun()
        isOn = false
        message = text
        store?.post(.error(text, command: "Interpret"))
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        @MainActor init(_ description: String) { errorDescription = L10n.text(description) }
    }

    private func requireCurrent(_ expected: Run) throws {
        try Task.checkCancellation()
        guard run === expected else { throw CancellationError() }
    }

    /// Fails the run if the microphone stops delivering audio.
    private func watchMicrophone(_ run: Run) -> Task<Void, any Error> {
        lastAudio = .now
        return Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                if lastAudio.duration(to: .now) > .seconds(3) {
                    fail(run, L10n.text("No microphone audio. Check the selected input and turn interpretation on again."))
                    return
                }
            }
        }
    }

    private func heard(_ run: Run, level: Double) {
        guard self.run === run else { return }
        self.level = level
        lastAudio = .now
    }

    private enum PlaybackItem: Sendable {
        case pcm(Data)
        case system(String)
    }

    /// The online engine: stream the microphone up as it is, and play what comes back.
    private func interpretOnline(_ run: Run, apiKey: String) async throws {
        let events = try await run.online.start(apiKey: apiKey)
        try requireCurrent(run)
        try await run.input.startPCM16(
            inputID: run.plan.mic, onLevel: { [weak self] in self?.heard(run, level: $0) }
        ) { chunk in
            run.online.send(chunk)
        }
        try requireCurrent(run)
        phase = .listening
        let watchdog = watchMicrophone(run)
        defer { watchdog.cancel() }
        var said = TranscriptTail()
        var translated = TranscriptTail()
        for try await event in events {
            try requireCurrent(run)
            switch event {
            case .english(let delta):
                said.append(delta)
                english = said.text
                message = nil
            case .japanese(let delta):
                translated.append(delta)
                japanese = translated.text
                message = nil
            case .audio(let samples):
                try run.output.enqueuePCM(samples, outputID: run.plan.sink) { active in
                    if self.run === run { self.speaking = active }
                }
            case .warning(let text):
                message = text
            }
        }
    }

    /// The on-device engine: cut the microphone into turns, translate each with Echo, speak it.
    private func interpretOnDevice(_ run: Run, voice: Voice, store: TranslatorStore) async throws {
        try await run.echo.start()
        try requireCurrent(run)
        let clips = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(5))
        let speech = AsyncStream<PlaybackItem>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let frames = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(25))
        defer {
            clips.continuation.finish()
            speech.continuation.finish()
            frames.continuation.finish()
        }
        try await run.input.start(
            inputID: run.plan.mic, onLevel: { [weak self] in self?.heard(run, level: $0) }
        ) { [weak self] data in
            if case .dropped = frames.continuation.yield(data) {
                self?.fail(run, L10n.text("The microphone stream fell behind. Turn interpretation on again."))
            }
        }
        try requireCurrent(run)
        phase = .listening
        let watchdog = watchMicrophone(run)
        defer { watchdog.cancel() }
        let detection = Task {
            let stream = UUID()
            var turns = InterpreterTurns()
            do {
                for await samples in frames.stream {
                    try requireCurrent(run)
                    let scores = try await store.speechActivity(samples, stream: stream)
                    try requireCurrent(run)
                    let clip = turns.append(samples, scores: scores)
                    detecting = turns.detecting
                    if let clip, case .dropped = clips.continuation.yield(clip) {
                        throw Failure(
                            "Translation fell behind. Turn interpretation on again and repeat the last sentence.")
                    }
                }
            } catch {
                if !Task.isCancelled { fail(run, error.localizedDescription) }
            }
        }
        defer { detection.cancel() }
        let playback = Task {
            do {
                for await item in speech.stream {
                    try requireCurrent(run)
                    switch item {
                    case .pcm(let pcm):
                        try run.output.enqueuePCM(pcm, outputID: run.plan.sink) { active in
                            if self.run === run { self.speaking = active }
                        }
                    case .system(let text):
                        speaking = true
                        try await run.output.speak(text, outputID: run.plan.sink, voice: .system)
                        try requireCurrent(run)
                        speaking = false
                    }
                }
            } catch {
                if !Task.isCancelled { fail(run, error.localizedDescription) }
            }
        }
        defer { playback.cancel() }
        for await clip in clips.stream {
            try requireCurrent(run)
            translating = true
            var sawEnglish = false
            var sawJapanese = false
            var dropped = false
            let nonEmpty = try await run.echo.interpret(
                clip,
                voice: voice.rawValue,
                onText: { english, japanese in
                    sawEnglish = !english.isEmpty
                    sawJapanese = !japanese.isEmpty
                    guard sawEnglish, sawJapanese else { return }
                    message = nil
                    self.english = english
                    self.japanese = japanese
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
            try requireCurrent(run)
            translating = false
            if dropped {
                throw Failure("Speech playback fell behind. Turn interpretation on again and repeat the last sentences.")
            }
            if !nonEmpty {
                message = L10n.text(
                    sawEnglish
                        ? "No Japanese translation. Please repeat the sentence."
                        : "Speech detected, but no words recognized. Try again closer to the microphone.")
            }
        }
    }
}

/// Canned interpretation state for the UI snapshot tool. Nothing here opens a device.
struct InterpreterFixture {
    var isOn = false
    var running = false
    var meeting: InterpreterMeeting = .captioning
    var blocker: InterpreterBlocker?
    var english = ""
    var japanese = ""
    var level = 0.0
    var echoInstalled = true
    var choice: InterpreterEngineChoice = .onDevice
    var hasKey = false
    var offlineLocked = false
}

extension InterpreterController {
    func apply(_ fixture: InterpreterFixture) {
        fixtureEchoInstalled = fixture.echoInstalled
        inputs = [InterpreterMic(id: "mic-1", name: "MacBook Pro Microphone")]
        outputs = [InterpreterDevice(id: "out-1", name: "AirPods Pro")]
        voices = [.live, .saved, .system]
        mic = "mic-1"
        sink = "out-1"
        voice = .live
        choice = fixture.choice
        hasKey = fixture.hasKey
        offlineLocked = fixture.offlineLocked
        isOn = fixture.isOn
        phase = fixture.running ? .listening : .idle
        meeting = fixture.meeting
        blocker = fixture.blocker
        english = fixture.english
        japanese = fixture.japanese
        level = fixture.level
        speaking = fixture.running
    }
}
