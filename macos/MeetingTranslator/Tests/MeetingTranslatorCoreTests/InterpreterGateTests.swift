import MeetingTranslatorCore
import XCTest

final class InterpreterGateTests: XCTestCase {
    private let ready = InterpreterConditions(
        capturesSystemAudio: true, pair: .japaneseToEnglish, readAloud: false, engine: .onDevice,
        offlineLocked: false, echoInstalled: true, hasMicrophone: true, hasOutput: true
    )

    private func decide(
        _ isOn: Bool, _ previous: InterpreterMeeting, _ meeting: InterpreterMeeting,
        _ blocker: InterpreterBlocker? = nil
    ) -> [Bool] {
        let decision = InterpreterDecision(isOn: isOn, previous: previous, meeting: meeting, blocker: blocker)
        return [decision.isOn, decision.runs]
    }

    func testRunsOnlyWhenOnCaptioningAndUnblocked() {
        for isOn in [false, true] {
            for meeting in [InterpreterMeeting.none, .starting, .captioning, .paused] {
                for blocker in [nil, InterpreterBlocker.readAloud] {
                    XCTAssertEqual(
                        decide(isOn, meeting, meeting, blocker),
                        [isOn, isOn && meeting == .captioning && blocker == nil])
                }
            }
        }
    }

    func testTurnedOnBeforeStartBeginsWhenTheMeetingListens() {
        XCTAssertEqual(decide(true, .none, .none), [true, false])
        XCTAssertEqual(decide(true, .none, .starting), [true, false])
        XCTAssertEqual(decide(true, .starting, .captioning), [true, true])
    }

    func testPauseStopsTheRunAndKeepsTheSwitch() {
        XCTAssertEqual(decide(true, .captioning, .paused), [true, false])
        XCTAssertEqual(decide(true, .paused, .captioning), [true, true])
    }

    func testEndOrFailureTurnsTheSwitchOff() {
        for previous in [InterpreterMeeting.starting, .captioning, .paused] {
            XCTAssertEqual(decide(true, previous, .none), [false, false])
        }
    }

    func testMeetingFollowsTheHelperStateAndPendingCommands() {
        XCTAssertEqual(InterpreterMeeting(state: "loading_models"), .starting)
        for state in ["listening", "running", "processing", "degraded"] {
            XCTAssertEqual(InterpreterMeeting(state: state), .captioning, state)
            XCTAssertEqual(InterpreterMeeting(state: state, pausing: true), .paused, state)
            XCTAssertEqual(InterpreterMeeting(state: state, ending: true), .none, state)
        }
        XCTAssertEqual(InterpreterMeeting(state: "paused"), .paused)
        for state in ["idle", "stopping", "completed", "failed", nil] {
            XCTAssertEqual(InterpreterMeeting(state: state), .none, state ?? "nil")
        }
    }

    func testEachConditionBlocks() {
        XCTAssertNil(ready.blocker)
        func blocker(_ change: (inout InterpreterConditions) -> Void) -> InterpreterBlocker? {
            var conditions = ready
            change(&conditions)
            return conditions.blocker
        }
        XCTAssertEqual(blocker { $0.capturesSystemAudio = false }, .captionSource)
        XCTAssertEqual(blocker { $0.pair = LanguagePair.supported[1] }, .languagePair)
        XCTAssertEqual(blocker { $0.readAloud = true }, .readAloud)
        XCTAssertEqual(blocker { $0.echoInstalled = false }, .echoMissing)
        XCTAssertEqual(blocker { $0.hasMicrophone = false }, .noMicrophone)
        XCTAssertEqual(blocker { $0.hasOutput = false }, .noOutput)
    }

    func testOfflineLockAndEchoEachBlockOnlyTheirOwnEngine() {
        var locked = ready
        locked.offlineLocked = true
        XCTAssertNil(locked.blocker)
        locked.engine = .online
        XCTAssertEqual(locked.blocker, .offlineLocked)

        var online = ready
        online.engine = .online
        online.echoInstalled = false
        XCTAssertNil(online.blocker)
    }
}
