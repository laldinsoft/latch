import CoreGraphics
import Foundation

/// What the event tap does with input from the physical keyboard, trackpad and mouse.
/// Input that software posts always passes.
public enum TapMode: Equatable, Sendable {
    /// Unlocked, or the Mac's own lock screen is up, or another user has the screen.
    case passAll
    /// Locked: drop everything; Esc asks for the prompt.
    case blockAll
    /// The unlock prompt is up: only clicks on the prompt itself reach it.
    case prompt
}

/// Where the unlock prompt is, looked up a few times a second while it shows: at most one window
/// (with two, or none, no click passes). The tap checks again at the moment of each click that the
/// window under the pointer is this process's (QA L3, round 2), so a sample that has gone stale can
/// only ever let a click through to the prompt itself.
public struct PromptRouting: Equatable, Sendable {
    /// The one prompt window, in the same global coordinates as event locations (origin at the top
    /// left of the main display).
    public var window: CGRect?
    /// The process that owns it.
    public var pid: Int32?
    /// Its window number: a click passes only if this very window is under the pointer (QA L3,
    /// round 3), not just any window of the same process.
    public var windowNumber: Int?
    /// Uptime (CLOCK_UPTIME_RAW, ns) after which this routing is stale and counts as `.none`.
    public var validUntil: UInt64

    public init(window: CGRect? = nil, pid: Int32? = nil, windowNumber: Int? = nil, validUntil: UInt64 = .max) {
        self.window = window
        self.pid = pid
        self.windowNumber = windowNumber
        self.validUntil = validUntil
    }

    public static let none = PromptRouting()

    public var isEmpty: Bool { window == nil }

    public func contains(_ point: CGPoint) -> Bool { window?.contains(point) ?? false }

    /// This routing, or `.none` once it is older than its validity.
    public func current(atUptime now: UInt64) -> PromptRouting { now <= validUntil ? self : .none }

    /// A sample is valid for two lookups' time.
    public static let lifetime: UInt64 = 2 * UInt64(LockTiming.routingInterval * 1_000_000_000)
}

/// One event as the tap sees it, reduced to what the decision needs.
public struct InputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case keyDown, keyUp, flagsChanged
        case mouseMoved
        /// The left (primary) button.
        case mouseDown, mouseUp, mouseDragged
        /// The right and other buttons, down, up or dragged.
        case otherMouse
        case scroll
        /// NX_SYSDEFINED: media, brightness, volume, keyboard light, eject and power keys.
        case systemDefined
        /// Gestures, tablet and anything else.
        case other

        /// From a `CGEventType` raw value.
        public init(cgEventType raw: UInt32) {
            switch raw {
            case 10: self = .keyDown
            case 11: self = .keyUp
            case 12: self = .flagsChanged
            case 5: self = .mouseMoved
            case 1: self = .mouseDown
            case 2: self = .mouseUp
            case 6: self = .mouseDragged
            case 3, 4, 7, 25, 26, 27: self = .otherMouse
            case 22: self = .scroll
            case 14: self = .systemDefined
            default: self = .other
            }
        }
    }

    public var kind: Kind
    public var keyCode: UInt16
    public var isRepeat: Bool
    public var command: Bool
    public var control: Bool
    public var shift: Bool
    public var option: Bool
    /// The posting process for software input; 0 for the keyboard, trackpad and mouse.
    public var sourcePID: Int32
    public var location: CGPoint

    public init(kind: Kind, keyCode: UInt16 = 0, isRepeat: Bool = false, command: Bool = false, control: Bool = false,
                shift: Bool = false, option: Bool = false, sourcePID: Int32 = 0, location: CGPoint = .zero) {
        self.kind = kind; self.keyCode = keyCode; self.isRepeat = isRepeat
        self.command = command; self.control = control; self.shift = shift; self.option = option
        self.sourcePID = sourcePID; self.location = location
    }

    /// Command, Control, Shift or Option is held.
    public var hasModifiers: Bool { command || control || shift || option }

    public var isFromHardware: Bool { sourcePID == 0 }
}

public struct InputDecision: Equatable, Sendable {
    public enum Signal: Equatable, Sendable {
        /// Esc on the physical keyboard: ask for the prompt, or cancel it.
        case escape
        /// Someone touched the locked Mac: show the "Locked" message.
        case touched
    }

    public var pass: Bool
    public var signal: Signal?

    public static let pass = InputDecision(pass: true, signal: nil)
    public static let drop = InputDecision(pass: false, signal: nil)
    public static let escape = InputDecision(pass: false, signal: .escape)
    public static let touched = InputDecision(pass: false, signal: .touched)
}

public enum InputFilter {
    /// kVK_Escape.
    public static let escapeKeyCode: UInt16 = 53
    /// kVK_Function: the fn / Globe key, which opens the emoji picker or dictation.
    public static let functionKeyCode: UInt16 = 63

    /// - Parameters:
    ///   - clickUnlocks: while another app's secure input hides the keyboard from the tap (and so
    ///     Esc), a physical click asks for the prompt instead.
    ///   - pressInProgress: a left-button press on the prompt was let through and hasn't been released.
    ///   - promptUnderPointer: at this moment, is the window under this point the prompt's?
    public static func decide(_ event: InputEvent, mode: TapMode, routing: PromptRouting = .none,
                              clickUnlocks: Bool = false, pressInProgress: Bool = false,
                              promptUnderPointer: (CGPoint) -> Bool = { _ in false }) -> InputDecision {
        // Software input is never touched: agents, automation, and anything a remapper reposts.
        guard event.isFromHardware else { return .pass }
        switch mode {
        case .passAll:
            return .pass
        case .blockAll:
            switch event.kind {
            case .keyDown where event.keyCode == escapeKeyCode:
                return event.isRepeat ? .drop : .escape
            case .mouseDown where clickUnlocks:
                return .escape
            case .keyDown where event.isRepeat:
                return .drop
            case .keyDown, .mouseDown, .mouseMoved, .mouseDragged, .otherMouse, .scroll, .systemDefined, .other:
                return .touched
            case .keyUp, .flagsChanged, .mouseUp:
                return .drop
            }
        case .prompt:
            return decideForPrompt(event, routing: routing, pressInProgress: pressInProgress,
                                   promptUnderPointer: promptUnderPointer)
        }
    }

    /// While the prompt is up, no key passes (QA L3, round 2). Typing reaches the prompt only through
    /// its own password field's secure input, which hides keystrokes from every tap (TN2150). Esc stays
    /// Latch's and cancels. Clicks pass only on the prompt: a plain left click (no modifier held) inside its
    /// window, and only if the window under the pointer is the prompt's own window right now; then that press's drag and
    /// release, so the click completes.
    private static func decideForPrompt(_ event: InputEvent, routing: PromptRouting, pressInProgress: Bool,
                                        promptUnderPointer: (CGPoint) -> Bool) -> InputDecision {
        switch event.kind {
        case .keyDown:
            return event.keyCode == escapeKeyCode && !event.isRepeat ? .escape : .drop
        case .keyUp:
            return .drop
        case .flagsChanged:
            // Shift and Option alone do nothing; they may matter to a password typed through secure
            // input. fn / Globe opens the emoji picker or dictation, so it doesn't pass.
            return event.keyCode == functionKeyCode ? .drop : .pass
        case .mouseMoved:
            // Lets the pointer move over the prompt; a move alone presses nothing.
            return routing.contains(event.location) ? .pass : .drop
        case .mouseDown:
            guard !event.hasModifiers, routing.contains(event.location),
                  promptUnderPointer(event.location) else { return .drop }
            return .pass
        case .mouseUp, .mouseDragged:
            return pressInProgress ? .pass : .drop
        case .otherMouse, .scroll, .systemDefined, .other:
            return .drop
        }
    }
}
