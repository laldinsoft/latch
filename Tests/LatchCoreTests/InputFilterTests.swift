import XCTest
@testable import LatchCore

final class InputFilterTests: XCTestCase {
    private let allKinds: [InputEvent.Kind] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .mouseDown, .mouseUp,
                                               .mouseDragged, .scroll, .systemDefined, .other]
    private let prompt = CGRect(x: 500, y: 300, width: 400, height: 250)
    private var inside: CGPoint { CGPoint(x: 700, y: 400) }
    private var outside: CGPoint { CGPoint(x: 10, y: 10) }

    private func key(_ code: UInt16, _ kind: InputEvent.Kind = .keyDown, command: Bool = false, control: Bool = false,
                     repeat r: Bool = false, pid: Int32 = 0) -> InputEvent {
        InputEvent(kind: kind, keyCode: code, isRepeat: r, command: command, control: control, sourcePID: pid)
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

    /// Q5: a posted Esc is an ordinary key for the app in front; it never asks for the prompt.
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
                let d = InputFilter.decide(InputEvent(kind: kind, keyCode: code, location: inside), mode: .blockAll)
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
        for kind: InputEvent.Kind in [.keyDown, .mouseDown, .mouseMoved, .mouseDragged, .scroll, .systemDefined, .other] {
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, keyCode: 0), mode: .blockAll), .touched, "\(kind)")
        }
        for kind: InputEvent.Kind in [.keyUp, .flagsChanged, .mouseUp] {
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, keyCode: 0), mode: .blockAll), .drop, "\(kind)")
        }
        XCTAssertEqual(InputFilter.decide(key(0, repeat: true), mode: .blockAll), .drop, "a held key repeats silently")
    }

    // MARK: Prompt up

    private var focused: PromptRouting { PromptRouting(keyboardToPrompt: true, window: prompt) }
    private var unfocused: PromptRouting { PromptRouting(keyboardToPrompt: false, window: prompt) }

    /// QA L4: while another app's secure input hides the keyboard, a physical click asks for the prompt.
    func testAClickUnlocksOnlyWhenAskedTo() {
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseDown), mode: .blockAll), .touched)
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseDown), mode: .blockAll, clickUnlocks: true), .escape)
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseDown, sourcePID: 77), mode: .blockAll, clickUnlocks: true), .pass,
                       "a posted click is still just software input")
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .mouseMoved), mode: .blockAll, clickUnlocks: true), .touched)
    }

    /// QA L3: a routing sample stops counting once it is older than its lifetime.
    func testStaleRoutingCountsAsNone() {
        let r = PromptRouting(keyboardToPrompt: true, window: prompt, validUntil: 1_000)
        XCTAssertEqual(r.current(atUptime: 1_000), r)
        XCTAssertEqual(r.current(atUptime: 1_001), .none)
        XCTAssertEqual(InputFilter.decide(key(36), mode: .prompt, routing: r.current(atUptime: 2_000)), .drop)
        XCTAssertEqual(PromptRouting.lifetime, 400_000_000, "two lookups' time")
    }

    func testPasswordKeysReachAFocusedPromptOnly() {
        for code: UInt16 in [0, 12, 18, 29, 36, 48, 49, 50, 51, 76, 82, 117, 123, 126] {
            XCTAssertEqual(InputFilter.decide(key(code), mode: .prompt, routing: focused), .pass, "\(code)")
            XCTAssertEqual(InputFilter.decide(key(code, .keyUp), mode: .prompt, routing: focused), .pass, "\(code) up")
            XCTAssertEqual(InputFilter.decide(key(code), mode: .prompt, routing: unfocused), .drop, "\(code), prompt not focused")
            XCTAssertEqual(InputFilter.decide(key(code), mode: .prompt, routing: .none), .drop, "\(code), no prompt found")
        }
    }

    /// Q2: ⌘-Tab, ⌘-Space, ⌃-arrows (Spaces), ⌃↑ (Mission Control), ⌘Q, ⌥⌘Esc never get past the tap.
    func testShortcutsNeverReachAnything() {
        for code: UInt16 in [48, 49, 12, 123, 124, 126, 125, 4, 13] {
            XCTAssertEqual(InputFilter.decide(key(code, command: true), mode: .prompt, routing: focused), .drop, "⌘ \(code)")
            XCTAssertEqual(InputFilter.decide(key(code, control: true), mode: .prompt, routing: focused), .drop, "⌃ \(code)")
        }
    }

    func testFunctionMediaAndSystemKeysNeverPass() {
        // F1–F20, Mission Control (160), Launchpad (131), Spotlight / dictation / Do Not Disturb keys on newer
        // keyboards (176–179), Help (114), Home/End/Page (115, 119, 116, 121), volume (72–74).
        let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
                               160, 131, 176, 177, 178, 179, 114, 115, 116, 119, 121, 72, 73, 74]
        for code in codes {
            XCTAssertFalse(PasswordKeys.allows(code), "\(code)")
            XCTAssertEqual(InputFilter.decide(key(code), mode: .prompt, routing: focused), .drop, "\(code)")
        }
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .systemDefined, location: inside), mode: .prompt, routing: focused), .drop)
        XCTAssertEqual(InputFilter.decide(InputEvent(kind: .other, location: inside), mode: .prompt, routing: focused), .drop, "gestures")
    }

    func testEscapeIsLatchsWhileThePromptIsUp() {
        XCTAssertEqual(InputFilter.decide(key(53), mode: .prompt, routing: focused), .escape)
        XCTAssertEqual(InputFilter.decide(key(53), mode: .prompt, routing: .none), .escape)
        XCTAssertEqual(InputFilter.decide(key(53, .keyUp), mode: .prompt, routing: focused), .drop)
        XCTAssertEqual(InputFilter.decide(key(53, repeat: true), mode: .prompt, routing: focused), .drop)
    }

    func testModifiersPassForPasswordsButNotFn() {
        for code: UInt16 in [56, 60, 58, 61, 57, 55, 59] {  // shift, option, caps lock, command, control
            XCTAssertEqual(InputFilter.decide(key(code, .flagsChanged), mode: .prompt, routing: focused), .pass, "\(code)")
            XCTAssertEqual(InputFilter.decide(key(code, .flagsChanged), mode: .prompt, routing: unfocused), .drop, "\(code)")
        }
        XCTAssertEqual(InputFilter.decide(key(63, .flagsChanged), mode: .prompt, routing: focused), .drop, "fn / Globe")
    }

    func testClicksOnlyInsideThePrompt() {
        for kind: InputEvent.Kind in [.mouseMoved, .mouseDown, .mouseUp, .mouseDragged, .scroll] {
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, location: inside), mode: .prompt, routing: unfocused), .pass, "\(kind)")
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, location: outside), mode: .prompt, routing: focused), .drop, "\(kind)")
            XCTAssertEqual(InputFilter.decide(InputEvent(kind: kind, location: inside), mode: .prompt, routing: .none), .drop, "\(kind) no prompt")
        }
        // On the edge: CGRect.contains includes the origin and excludes the far edge.
        XCTAssertTrue(focused.contains(CGPoint(x: 500, y: 300)))
        XCTAssertFalse(focused.contains(CGPoint(x: 900, y: 550)))
    }

    func testNothingTouchesTheMessageWhileThePromptIsUp() {
        for kind in allKinds {
            let d = InputFilter.decide(InputEvent(kind: kind, keyCode: 0, location: outside), mode: .prompt, routing: .none)
            XCTAssertNotEqual(d.signal, .touched, "\(kind)")
        }
    }

    // MARK: Event types

    func testCGEventTypesMapAsDocumented() {
        let map: [UInt32: InputEvent.Kind] = [
            1: .mouseDown, 2: .mouseUp, 3: .mouseDown, 4: .mouseUp, 5: .mouseMoved, 6: .mouseDragged, 7: .mouseDragged,
            10: .keyDown, 11: .keyUp, 12: .flagsChanged, 14: .systemDefined, 22: .scroll, 23: .other, 24: .other,
            25: .mouseDown, 26: .mouseUp, 27: .mouseDragged, 29: .other, 30: .other, 31: .other, 0: .other
        ]
        for (raw, kind) in map { XCTAssertEqual(InputEvent.Kind(cgEventType: raw), kind, "\(raw)") }
    }
}
