import CoreGraphics
import LatchCore
import XCTest
@testable import Latch

/// The tap's own callback code, fed synthetic events. The events are created, never posted, and no
/// tap is installed.
final class TapContextTests: XCTestCase {
    private func key(_ code: CGKeyCode, pid: Int64 = 0) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        e.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
        return e
    }

    private func passes(_ context: TapContext, _ event: CGEvent) -> Bool {
        context.handle(.keyDown, event) != nil
    }

    func testLockedDropsHardwareAndPassesSoftware() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        XCTAssertFalse(passes(c, key(0)))
        XCTAssertTrue(passes(c, key(0, pid: 4242)))
        c.apply(.passAll, .none)
        XCTAssertTrue(passes(c, key(0)))
    }

    func testEscapeIsSignalledToTheMainThread() {
        let c = TapContext()
        nonisolated(unsafe) var signals: [InputDecision.Signal] = []
        c.deliver = { signals.append($0) }
        c.apply(.blockAll, .none)
        XCTAssertFalse(passes(c, key(53)))
        XCTAssertFalse(passes(c, key(0)))
        XCTAssertFalse(passes(c, key(1)))
        XCTAssertEqual(signals, [.escape, .touched], "the second touch waits for the first to be handled")
        c.touchHandled()
        XCTAssertFalse(passes(c, key(2)))
        XCTAssertEqual(signals, [.escape, .touched, .touched])
    }

    /// Review finding 2: a hung main thread must not keep the Mac locked.
    func testASilentMainThreadOpensTheTap() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        XCTAssertFalse(passes(c, key(0)), "fresh heartbeat")
        c.setHeartbeat(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - TapContext.heartbeatLimit - 1_000_000_000)
        XCTAssertTrue(passes(c, key(0)), "no heartbeat for over 10 s: everything passes")
        c.beat()
        XCTAssertFalse(passes(c, key(0)), "the main thread is back: blocking again")
    }

    func testTheDebugDeadlineOpensTheTapForGood() {
        let c = TapContext()
        c.apply(.blockAll, .none)
        c.setDeadline(clock_gettime_nsec_np(CLOCK_MONOTONIC) - 1)
        XCTAssertTrue(passes(c, key(0)))
        c.apply(.blockAll, .none)
        XCTAssertTrue(passes(c, key(0)), "a later apply can't close it again")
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
