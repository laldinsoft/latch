import XCTest
@testable import LatchCore

final class InputFilterTests: XCTestCase {
    private let allKinds: [InputEvent.Kind] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .mouseDown, .mouseUp,
                                               .mouseDragged, .otherMouse, .scroll, .systemDefined, .other]
    private let prompt = CGRect(x: 500, y: 300, width: 400, height: 250)
    private var inside: CGPoint { CGPoint(x: 700, y: 400) }
    private var outside: CGPoint { CGPoint(x: 10, y: 10) }
    private var routed: PromptRouting { PromptRouting(window: prompt, pid: 50) }
    private let onPrompt: (CGPoint) -> Bool = { _ in true }
    private let offPrompt: (CGPoint) -> Bool = { _ in false }

    private func key(_ code: UInt16, _ kind: InputEvent.Kind = .keyDown, command: Bool = false, control: Bool = false,
                     repeat r: Bool = false, pid: Int32 = 0) -> InputEvent {
        InputEvent(kind: kind, keyCode: code, isRepeat: r, command: command, control: control, sourcePID: pid)
    }

    private func click(_ kind: InputEvent.Kind = .mouseDown, at p: CGPoint? = nil, command: Bool = false) -> InputEvent {
        InputEvent(kind: kind, command: command, location: p ?? inside)
    }

    // MARK: Software input

    func testSoftwareInputAlwaysPasses() {
        for mode: TapMode in [.passAll, .blockAll, .prompt] {
            for kind in allKinds {
                let e = InputEvent(kind: kind, keyCode: 53, sourcePID: 4242, location: outside)
                XCTAssertEqual(InputFilter.decide(e, mode: mode), .pass, "\(mode) \(kind)")
            }
        }
    }

    /// A posted Esc is an ordinary key for the app in front; it never asks for the prompt.
    func testPostedEscapeDoesNotOpenThePrompt() {
        XCTAssertEqual(InputFilter.decide(key(53, pid: 99), mode: .blockAll), .pass)
    }

    // MARK: Locked

    func testUnlockedPassesEverything() {
        for kind in allKinds { XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind), mode: .passAll), .pass) }
    }

    func testLockedDropsEveryPhysicalEvent() {
        for kind in allKinds {
            for code: UInt16 in [0, 36, 48, 49, 53, 55, 63, 122, 160] {
                let d = InputFilter.decide(InputEvent(kind: kind, keyCode: code, location: inside), mode: .blockAll,
                                           routing: routed, pressInProgress: true, promptUnderPointer: onPrompt)
                XCTAssertFalse(d.pass, "\(kind) \(code)")
            }
        }
    }

    func testLockedEscapeAsksForThePromptOnce() {
        XCTAssertEqual(InputFilter.decide(key(53), mode: .blockAll), .escape)
        XCTAssertEqual(InputFilter.decide(key(53, command: true), mode: .blockAll), .escape)
        XCTAssertEqual(InputFilter.decide(key(53, repeat: true), mode: .blockAll), .drop, "auto-repeat")
        XCTAssertEqual(InputFilter.decide(key(53, .keyUp), mode: .blockAll), .drop)
    }

    func testLockedTouchesShowTheMessage() {
        for kind: InputEvent.Kind in [.keyDown, .mouseDown, .mouseMoved, .mouseDragged, .otherMouse, .scroll, .systemDefined, .other] {
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, keyCode: 0), mode: .blockAll), .touched, "\(kind)")
        }
        for kind: InputEvent.Kind in [.keyUp, .flagsChanged, .mouseUp] {
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, keyCode: 0), mode: .blockAll), .drop, "\(kind)")
        }
        XCTAssertEqual(InputFilter.decide(key(0, repeat: true), mode: .blockAll), .drop, "a held key repeats silently")
    }

    /// While another app's secure input hides the keyboard, a physical click asks for the prompt.
    func testAClickUnlocksOnlyWhenAskedTo() {
        XCTAssertEqual(InputFilter.decide(click(), mode: .blockAll), .touched)
        XCTAssertEqual(InputFilter.decide(click(), mode: .blockAll, clickUnlocks: true), .escape)
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseDown, sourcePID: 77), mode: .blockAll, clickUnlocks: true), .pass,
                       "a posted click is still just software input")
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseMoved), mode: .blockAll, clickUnlocks: true), .touched)
    }

    // MARK: Prompt up (QA L3, round 2)

    /// No key reaches anything while the prompt is up: typing reaches it through its own secure input,
    /// which the tap never sees.
    func testNoKeyPassesWhileThePromptIsUp() {
        for code: UInt16 in [0, 12, 36, 48, 49, 51, 76, 117, 123, 122, 160, 179] {
            for kind: InputEvent.Kind in [.keyDown, .keyUp] {
                let d = InputFilter.decide(key(code, kind), mode: .prompt, routing: routed, promptUnderPointer: onPrompt)
                XCTAssertFalse(d.pass, "\(code) \(kind)")
            }
        }
        for code: UInt16 in [48, 49, 12, 123] {
            XCTAssertFalse(InputFilter.decide(key(code, command: true), mode: .prompt, routing: routed).pass, "⌘ \(code)")
        }
    }

    func testEscapeIsLatchsWhileThePromptIsUp() {
        XCTAssertEqual(InputFilter.decide(key(53), mode: .prompt, routing: routed), .escape)
        XCTAssertEqual(InputFilter.decide(key(53), mode: .prompt), .escape)
        XCTAssertEqual(InputFilter.decide(key(53, .keyUp), mode: .prompt), .drop)
        XCTAssertEqual(InputFilter.decide(key(53, repeat: true), mode: .prompt), .drop)
    }

    func testModifiersAloneMayPassButNotFn() {
        for code: UInt16 in [56, 60, 58, 61, 57] {
            XCTAssertEqual(InputFilter.decide(key(code, .flagsChanged), mode: .prompt), .pass, "\(code)")
        }
        XCTAssertEqual(InputFilter.decide(key(63, .flagsChanged), mode: .prompt), .drop, "fn / Globe")
    }

    /// A plain left click passes only inside the prompt's window and only if, at that moment, the
    /// window under the pointer is the prompt's.
    func testClicksOnlyOnThePromptItself() {
        XCTAssertEqual(InputFilter.decide(click(), mode: .prompt, routing: routed, promptUnderPointer: onPrompt), .pass)
        XCTAssertEqual(InputFilter.decide(click(), mode: .prompt, routing: routed, promptUnderPointer: offPrompt), .drop,
                       "something else is under the pointer now")
        XCTAssertEqual(InputFilter.decide(click(at: outside), mode: .prompt, routing: routed, promptUnderPointer: onPrompt), .drop)
        XCTAssertEqual(InputFilter.decide(click(), mode: .prompt, routing: .none, promptUnderPointer: onPrompt), .drop, "no prompt known")
        XCTAssertEqual(InputFilter.decide(click(command: true), mode: .prompt, routing: routed, promptUnderPointer: onPrompt), .drop,
                       "no modified clicks")
        for kind: InputEvent.Kind in [.otherMouse, .scroll, .systemDefined, .other] {
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, location: inside), mode: .prompt, routing: routed,
                                              promptUnderPointer: onPrompt), .drop, "\(kind)")
        }
    }

    func testOnlyAClickLetInCompletes() {
        for kind: InputEvent.Kind in [.mouseUp, .mouseDragged] {
            XCTAssertEqual(InputFilter.decide(click(kind), mode: .prompt, routing: routed, pressInProgress: true), .pass, "\(kind)")
            XCTAssertEqual(InputFilter.decide(click(kind, at: outside), mode: .prompt, routing: routed, pressInProgress: true), .pass,
                           "\(kind) outside, finishing the click")
            XCTAssertEqual(InputFilter.decide(click(kind), mode: .prompt, routing: routed, pressInProgress: false), .drop, "\(kind)")
        }
    }

    func testThePointerMovesOnlyOverThePrompt() {
        XCTAssertEqual(InputFilter.decide(click(.mouseMoved), mode: .prompt, routing: routed), .pass)
        XCTAssertEqual(InputFilter.decide(click(.mouseMoved, at: outside), mode: .prompt, routing: routed), .drop)
    }

    func testNothingTouchesTheMessageWhileThePromptIsUp() {
        for kind in allKinds {
            let d = InputFilter.decide(InputEvent(kind: kind, keyCode: 0, location: outside), mode: .prompt, routing: .none)
            XCTAssertNotEqual(d.signal, .touched, "\(kind)")
        }
    }

    /// A routing sample stops counting once it is older than its lifetime.
    func testStaleRoutingCountsAsNone() {
        let r = PromptRouting(window: prompt, pid: 50, validUntil: 1_000)
        XCTAssertEqual(r.current(atUptime: 1_000), r)
        XCTAssertEqual(r.current(atUptime: 1_001), .none)
        XCTAssertEqual(InputFilter.decide(click(), mode: .prompt, routing: r.current(atUptime: 2_000), promptUnderPointer: onPrompt), .drop)
        XCTAssertEqual(PromptRouting.lifetime, 400_000_000, "two lookups' time")
    }

    // MARK: Event types

    func testCGEventTypesMapAsDocumented() {
        let map: [UInt32: InputEvent.Kind] = [
            1: .mouseDown, 2: .mouseUp, 3: .otherMouse, 4: .otherMouse, 5: .mouseMoved, 6: .mouseDragged, 7: .otherMouse,
            10: .keyDown, 11: .keyUp, 12: .flagsChanged, 14: .systemDefined, 22: .scroll, 23: .other, 24: .other,
            25: .otherMouse, 26: .otherMouse, 27: .otherMouse, 29: .other, 30: .other, 31: .other, 0: .other
        ]
        for (raw, kind) in map { XCTAssertEqual(InputEvent.Kind(cgEventType: raw), kind, "\(raw)") }
    }

    // MARK: The tap's reported mask (QA L4, round 2)

    func testCoverageIsReadFromTheMask() {
        XCTAssertEqual(Coverage(mask: ~UInt64(0)), .full)
        let keysOnly = Coverage.keyboardTypes.reduce(UInt64(0)) { $0 | (1 << UInt64($1)) }
        XCTAssertEqual(Coverage(mask: keysOnly), Coverage(keyboard: true, mouse: false))
        let mouseOnly = Coverage.mouseTypes.reduce(UInt64(0)) { $0 | (1 << UInt64($1)) }
        XCTAssertEqual(Coverage(mask: mouseOnly), Coverage(keyboard: false, mouse: true))
        XCTAssertEqual(Coverage(mask: ~UInt64(0) & ~(UInt64(1) << 22)).mouse, false, "no scroll wheel")
        XCTAssertEqual(Coverage(mask: ~UInt64(0) & ~(UInt64(1) << 12)).keyboard, false, "no modifier keys")
    }
}
