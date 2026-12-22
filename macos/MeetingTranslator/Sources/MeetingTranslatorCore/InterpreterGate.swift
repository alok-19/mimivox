import Foundation

/// The part of a meeting's life that interpretation follows.
public enum InterpreterMeeting: Equatable, Sendable {
    /// No meeting: before Start, or after one ended or failed.
    case none
    case starting
    case captioning
    case paused

    /// - Parameters:
    ///   - state: the helper's session state; nil when there is none to trust.
    ///   - pausing: Pause was requested and the helper has not answered yet.
    ///   - ending: End was requested and the helper has not answered yet.
    public init(state: String?, pausing: Bool = false, ending: Bool = false) {
        switch state {
        case _ where ending: self = .none
        case "preparing", "loading_models": self = .starting
        case "listening", "running", "processing", "degraded": self = pausing ? .paused : .captioning
        case "paused": self = .paused
        default: self = .none
        }
    }
}

public enum InterpreterEngineChoice: String, CaseIterable, Sendable {
    case onDevice = "on-device"
    case online
}

/// Why interpretation cannot run right now.
public enum InterpreterBlocker: Equatable, Sendable, CaseIterable {
    case captionSource
    case languagePair
    case readAloud
    case offlineLocked
    case echoMissing
    case noMicrophone
    case noOutput

    /// English source text; views pass it through `L10n`.
    public var message: String {
        switch self {
        case .captionSource:
            "Set captions to System audio with built-in capture (macOS 14.2 or later)."
        case .languagePair: "Set the meeting language to 日本語 → English."
        case .readAloud: "Turn off Read Aloud in the floating captions."
        case .offlineLocked: "Offline mode is on (MIMIVOX_OFFLINE=1), so online interpretation is off."
        case .echoMissing: "Download the Echo model to interpret on this Mac."
        case .noMicrophone: "Choose a microphone."
        case .noOutput: "Choose an output."
        }
    }
}

/// What interpretation depends on, apart from the meeting's state and the user's switch.
public struct InterpreterConditions: Equatable, Sendable {
    public var capturesSystemAudio: Bool
    public var pair: LanguagePair
    public var readAloud: Bool
    public var engine: InterpreterEngineChoice
    public var offlineLocked: Bool
    public var echoInstalled: Bool
    public var hasMicrophone: Bool
    public var hasOutput: Bool

    public init(
        capturesSystemAudio: Bool, pair: LanguagePair, readAloud: Bool, engine: InterpreterEngineChoice,
        offlineLocked: Bool, echoInstalled: Bool, hasMicrophone: Bool, hasOutput: Bool
    ) {
        self.capturesSystemAudio = capturesSystemAudio
        self.pair = pair
        self.readAloud = readAloud
        self.engine = engine
        self.offlineLocked = offlineLocked
        self.echoInstalled = echoInstalled
        self.hasMicrophone = hasMicrophone
        self.hasOutput = hasOutput
    }

    public var blocker: InterpreterBlocker? {
        if !capturesSystemAudio { return .captionSource }
        if pair != .japaneseToEnglish { return .languagePair }
        if readAloud { return .readAloud }
        if engine == .online && offlineLocked { return .offlineLocked }
        if engine == .onDevice && !echoInstalled { return .echoMissing }
        if !hasMicrophone { return .noMicrophone }
        if !hasOutput { return .noOutput }
        return nil
    }
}

public struct InterpreterDecision: Equatable, Sendable {
    /// The user's intent after this step.
    public var isOn: Bool
    /// Whether the microphone and the engine should be running.
    public var runs: Bool

    /// The switch lasts one meeting: it turns off when the meeting it was on for is over.
    public init(
        isOn: Bool, previous: InterpreterMeeting, meeting: InterpreterMeeting, blocker: InterpreterBlocker?
    ) {
        self.isOn = isOn && !(previous != .none && meeting == .none)
        runs = self.isOn && meeting == .captioning && blocker == nil
    }
}
