import CoreGraphics
import LatchCore
import XCTest
@testable import Latch

/// The tap's own callback code, fed synthetic events. The events are created, never posted, and no
/// tap is installed.
final class TapContextTests: XCTestCase {
    private let prompt = CGRect(x: 900, y: 300, width: 260, height: 317)
    private var centre: CGPoint { CGPoint(x: prompt.midX, y: prompt.midY) }

    private func key(_ code: CGKeyCode, pid: Int64 = 0, down: Bool = true) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
        return e
    }

    private func mouse(_ type: CGEventType, at p: CGPoint) -> CGEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!
        e.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        return e
    }

    private func passes(_ context: TapContext, _ event: CGEvent, _ type: CGEventType = .keyDown) -> Bool {
        context.handle(type, event) != nil
    }

    /// Whether a mouse event passes. Compared with nil inside one call: the tap returns an unretained
    /// reference to the event, and handing that to XCTest after the event is freed crashes the test.
    private func admits(_ c: TapContext, _ type: CGEventType, at p: CGPoint) -> Bool {
        let e = mouse(type, at: p)
        return withExtendedLifetime(e) { c.handle(type, e) != nil }
    }

    private func routed(validFor ns: UInt64 = 60_000_000_000) -> PromptRouting {
        PromptRouting(window: prompt, pid: 50, windowNumber: 81, validUntil: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + ns)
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

    /// The deliberate fail-open: a silent main thread opens the tap; the gap is reported when it's back.
    func testASilentMainThreadOpensTheTapAndTheGapIsReported() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.beat()
        XCTAssertFalse(passes(c, key(0)), "fresh heartbeat")
        XCTAssertNil(c.beat(), "no gap to report")
        c.setHeartbeat(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - TapContext.heartbeatLimit - 2_000_000_000)
        XCTAssertTrue(passes(c, key(0)), "no heartbeat for over 10 s: everything passes")
        XCTAssertGreaterThan(c.beat() ?? 0, 10)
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

    // MARK: The prompt (QA L3, round 2)

    /// Stands in for the window list at the moment of a click: the number of the window under it.
    private final class Under: @unchecked Sendable { var window: Int? ; init(_ window: Int?) { self.window = window } }

    /// Round 2, `testRouteAtCallback`: Return and a click passed 100 ms after a sample even with the
    /// prompt gone. Now Return never passes, and a click passes only if the window under the pointer
    /// is the prompt's own window at that moment (round 3: not just its process's).
    func testAClickIsCheckedAgainstTheWindowUnderThePointerNow() {
        let under = Under(81)
        let c = TapContext(windowAt: { _ in under.window })
        c.apply(.prompt, routed())
        c.beat()
        XCTAssertFalse(passes(c, key(36)), "Return: keys reach the prompt only through its own secure input")
        XCTAssertTrue(admits(c, .leftMouseDown, at: centre))
        XCTAssertTrue(admits(c, .leftMouseUp, at: centre))
        under.window = 99   // the prompt went away; another app's window is there now
        XCTAssertFalse(admits(c, .leftMouseDown, at: centre))
        under.window = 80   // the same process's older window (QA L3, round 3)
        XCTAssertFalse(admits(c, .leftMouseDown, at: centre))
        under.window = nil
        XCTAssertFalse(admits(c, .leftMouseDown, at: centre))
    }

    /// QA round 3, `testSameProcessOldWindowAndModifiedClicks`: Shift- and Option-clicks passed. Now a
    /// click with any modifier is dropped.
    func testAClickWithAModifierIsDropped() {
        let c = TapContext(windowAt: { _ in 81 })
        c.apply(.prompt, routed())
        c.beat()
        for flags: CGEventFlags in [.maskShift, .maskAlternate, .maskControl, .maskCommand, [.maskShift, .maskAlternate]] {
            let e = mouse(.leftMouseDown, at: centre)
            e.flags = flags
            XCTAssertFalse(withExtendedLifetime(e) { c.handle(.leftMouseDown, e) != nil }, "\(flags)")
        }
        XCTAssertTrue(admits(c, .leftMouseDown, at: centre), "a plain click still works")
    }

    func testOnlyAPressLetInIsCompleted() {
        let under = Under(99)
        let c = TapContext(windowAt: { _ in under.window })
        c.apply(.prompt, routed())
        c.beat()
        XCTAssertFalse(admits(c, .leftMouseDown, at: centre))
        XCTAssertFalse(admits(c, .leftMouseDragged, at: centre), "a refused press doesn't drag")
        XCTAssertFalse(admits(c, .leftMouseUp, at: centre))
        under.window = 81
        XCTAssertTrue(admits(c, .leftMouseDown, at: centre))
        XCTAssertTrue(admits(c, .leftMouseUp, at: CGPoint(x: 5, y: 5)), "released outside: still completes")
        XCTAssertFalse(admits(c, .leftMouseUp, at: centre), "only once")
    }

    func testAStaleRouteAdmitsNoClick() {
        let c = TapContext(windowAt: { _ in 81 })
        c.apply(.prompt, PromptRouting(window: prompt, pid: 50, windowNumber: 81, validUntil: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - 1))
        c.beat()
        XCTAssertFalse(admits(c, .leftMouseDown, at: centre))
    }

    func testRightClicksNeverReachThePrompt() {
        let c = TapContext(windowAt: { _ in 81 })
        c.apply(.prompt, routed())
        c.beat()
        let right = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: centre, mouseButton: .right)!
        right.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        XCTAssertFalse(withExtendedLifetime(right) { c.handle(.rightMouseDown, right) != nil })
    }

    func testClickUnlocksTurnsAClickIntoEsc() {
        let c = TapContext()
        nonisolated(unsafe) var signals: [InputDecision.Signal] = []
        c.deliver = { s, _ in signals.append(s) }
        c.apply(.blockAll, .none, clickUnlocks: true)
        XCTAssertFalse(admits(c, .leftMouseDown, at: .zero))
        XCTAssertEqual(signals, [.escape])
    }

    // MARK: Debug deadline

    func testTheDebugDeadlineOpensTheTapForGood() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.setDeadline(clock_gettime_nsec_np(CLOCK_MONOTONIC) - 1)
        XCTAssertTrue(passes(c, key(0)))
        for _ in 0..<100 {
            for mode: TapMode in [.passAll, .blockAll, .prompt] {
                c.apply(mode, .none)
                c.beat()
                XCTAssertTrue(passes(c, key(0)), "a later apply can't close it again")
            }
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
