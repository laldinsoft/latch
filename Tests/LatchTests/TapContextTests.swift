import CoreGraphics
import LatchCore
import XCTest
@testable import Latch

/// The tap's own callback code, fed synthetic events. The events are created, never posted, and no
/// tap is installed.
final class TapContextTests: XCTestCase {
    private func key(_ code: CGKeyCode, pid: Int64 = 0, down: Bool = true, mark: Int64 = 0) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
        e.setIntegerValueField(.eventSourceUserData, value: mark)
        return e
    }

    private func passes(_ context: TapContext, _ event: CGEvent, _ type: CGEventType = .keyDown) -> Bool {
        context.handle(type, event) != nil
    }

    func testLockedDropsHardwareAndPassesSoftware() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        XCTAssertFalse(passes(c, key(0)))
        for pid: Int64 in [-1, 1, 4242, Int64(Int32.max)] { XCTAssertTrue(passes(c, key(0, pid: pid)), "\(pid)") }
        c.apply(.passAll, .none)
        XCTAssertTrue(passes(c, key(0)))
    }

    func testSignalsCarryTheGenerationTheyWereCapturedIn() {
        let c = TapContext()
        nonisolated(unsafe) var signals: [(InputDecision.Signal, Int)] = []
        c.deliver = { signals.append(($0, $1)) }
        c.apply(.blockAll, .none, generation: 7)
        XCTAssertFalse(passes(c, key(53)))
        XCTAssertFalse(passes(c, key(0)))
        XCTAssertFalse(passes(c, key(1)))
        XCTAssertEqual(signals.map(\.0), [.escape, .touched], "the second touch waits for the first to be handled")
        XCTAssertEqual(signals.map(\.1), [7, 7])
        c.touchHandled()
        c.apply(.blockAll, .none, generation: 8)
        XCTAssertFalse(passes(c, key(2)))
        XCTAssertEqual(signals.last?.1, 8)
    }

    /// Review finding 2, kept on purpose (QA L5): a silent main thread opens the tap; now the gap is
    /// reported when the main thread is back.
    func testASilentMainThreadOpensTheTapAndTheGapIsReported() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.beat()
        XCTAssertFalse(passes(c, key(0)), "fresh heartbeat")
        XCTAssertNil(c.beat(), "no gap to report")
        c.setHeartbeat(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - TapContext.heartbeatLimit - 2_000_000_000)
        XCTAssertTrue(passes(c, key(0)), "no heartbeat for over 10 s: everything passes")
        let gap = c.beat()
        XCTAssertNotNil(gap)
        XCTAssertGreaterThan(gap ?? 0, 10)
        XCTAssertFalse(passes(c, key(0)), "the main thread is back: blocking again")
        XCTAssertNil(c.beat())
    }

    func testAStaleHeartbeatWhileUnlockedIsntAGap() {
        let c = TapContext()
        c.apply(.passAll, .none)
        c.setHeartbeat(1)
        XCTAssertTrue(passes(c, key(0)))
        XCTAssertNil(c.beat())
    }

    /// QA L4: Latch's marked test events are seen and dropped, in every mode, and nothing else is
    /// mistaken for them.
    func testCoverageProbesAreSeenAndDropped() {
        let c = TapContext()
        for mode: TapMode in [.passAll, .blockAll, .prompt] {
            c.apply(mode, .none)
            c.startProbe(42)
            XCTAssertEqual(c.probeResult(42), Coverage(keyboard: false, mouse: false))
            XCTAssertFalse(passes(c, key(90, pid: 999, down: true, mark: 42)), "dropped even though software posted it")
            XCTAssertFalse(passes(c, key(90, pid: 999, down: false, mark: 42), .keyUp))
            let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
            move.setIntegerValueField(.eventSourceUserData, value: 42)
            XCTAssertNil(c.handle(.mouseMoved, move))
            XCTAssertEqual(c.probeResult(42), .full, "\(mode)")
            XCTAssertEqual(c.probeResult(41), Coverage(keyboard: false, mouse: false), "another token")
        }
        c.apply(.passAll, .none)
        XCTAssertTrue(passes(c, key(90, mark: 43)), "an unknown mark is an ordinary event")
    }

    /// Review round 2: a probe that arrives after a newer check started is still dropped.
    func testALateProbeFromAnEarlierCheckIsStillDropped() {
        let c = TapContext()
        c.apply(.passAll, .none)
        c.startProbe(1)
        c.startProbe(2)
        XCTAssertFalse(passes(c, key(90, pid: 999, mark: 1)), "never reaches the front app")
        XCTAssertFalse(c.probeResult(2).keyboard, "and doesn't count for the new check")
    }

    func testOnlyAKeyDownAndUpTogetherCountForTheKeyboard() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.startProbe(5)
        _ = passes(c, key(90, down: true, mark: 5))
        XCTAssertFalse(c.probeResult(5).keyboard)
    }

    /// QA L3: a routing sample past its time admits nothing.
    func testAStaleRouteAdmitsNothingInTheTap() {
        let c = TapContext()
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        c.apply(.prompt, PromptRouting(keyboardToPrompt: true, window: nil, validUntil: now + 60_000_000_000))
        c.beat()
        XCTAssertTrue(passes(c, key(0)), "a fresh route lets password keys through")
        c.apply(.prompt, PromptRouting(keyboardToPrompt: true, window: nil, validUntil: now - 1))
        XCTAssertFalse(passes(c, key(0)), "a stale one doesn't")
    }

    func testClickUnlocksTurnsAClickIntoEsc() {
        let c = TapContext()
        nonisolated(unsafe) var signals: [InputDecision.Signal] = []
        c.deliver = { s, _ in signals.append(s) }
        c.apply(.blockAll, .none, clickUnlocks: true)
        let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
        click.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        XCTAssertNil(c.handle(.leftMouseDown, click))
        XCTAssertEqual(signals, [.escape])
    }

    func testTheDebugDeadlineOpensTheTapForGood() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.setDeadline(clock_gettime_nsec_np(CLOCK_MONOTONIC) - 1)
        XCTAssertTrue(passes(c, key(0)))
        for mode: TapMode in [.passAll, .blockAll, .prompt] {
            c.apply(mode, .none)
            c.beat()
            XCTAssertTrue(passes(c, key(0)), "a later apply can't close it again")
        }
    }

    func testForceOpen() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.forceOpen()
        XCTAssertTrue(passes(c, key(0)))
        c.apply(.prompt, .none)
        XCTAssertTrue(passes(c, key(0)))
    }
}
