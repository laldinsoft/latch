import CoreGraphics
import Foundation

/// What the event tap does with input from the physical keyboard, trackpad and mouse.
/// Input that software posts always passes.
public enum TapMode: Equatable, Sendable {
    /// Unlocked, or the Mac's own lock screen is up, or another user has the screen.
    case passAll
    /// Locked: drop everything; Esc asks for the prompt.
    case blockAll
    /// The unlock prompt is up: only what the prompt needs reaches it.
    case prompt
}

/// Where the unlock prompt is, looked up a few times a second while it shows. It names at most one
/// window (QA L3): with none, two, or one with something in front of it, no click passes.
public struct PromptRouting: Equatable, Sendable {
    /// The one prompt window has the keyboard: its process is frontmost, or owns secure input.
    public var keyboardToPrompt: Bool
    /// The one prompt window, if it is unique and nothing is in front of it, in the same global
    /// coordinates as event locations (origin at the top left of the main display).
    public var window: CGRect?
    /// Uptime (CLOCK_UPTIME_RAW, ns) after which this routing is stale and counts as `.none`.
    public var validUntil: UInt64

    public init(keyboardToPrompt: Bool = false, window: CGRect? = nil, validUntil: UInt64 = .max) {
        self.keyboardToPrompt = keyboardToPrompt
        self.window = window
        self.validUntil = validUntil
    }

    public static let none = PromptRouting()

    public var isEmpty: Bool { !keyboardToPrompt && window == nil }

    public func contains(_ point: CGPoint) -> Bool { window?.contains(point) ?? false }

    /// This routing, or `.none` once it is older than its validity.
    public func current(atUptime now: UInt64) -> PromptRouting { now <= validUntil ? self : .none }

    /// A sample is valid for two lookups' time: long enough to bridge one late tick, short enough
    /// that a dismissed or moved prompt stops receiving input almost at once.
    public static let lifetime: UInt64 = 2 * UInt64(LockTiming.routingInterval * 1_000_000_000)
}

/// One event as the tap sees it, reduced to what the decision needs.
public struct InputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case keyDown, keyUp, flagsChanged
        case mouseMoved, mouseDown, mouseUp, mouseDragged, scroll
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
            case 1, 3, 25: self = .mouseDown
            case 2, 4, 26: self = .mouseUp
            case 6, 7, 27: self = .mouseDragged
            case 22: self = .scroll
            case 14: self = .systemDefined
            default: self = .other
            }
        }

        var isMouse: Bool {
            switch self {
            case .mouseMoved, .mouseDown, .mouseUp, .mouseDragged, .scroll: return true
            default: return false
            }
        }
    }

    public var kind: Kind
    public var keyCode: UInt16
    public var isRepeat: Bool
    public var command: Bool
    public var control: Bool
    /// The posting process for software input; 0 for the keyboard, trackpad and mouse.
    public var sourcePID: Int32
    public var location: CGPoint

    public init(kind: Kind, keyCode: UInt16 = 0, isRepeat: Bool = false, command: Bool = false, control: Bool = false,
                sourcePID: Int32 = 0, location: CGPoint = .zero) {
        self.kind = kind; self.keyCode = keyCode; self.isRepeat = isRepeat
        self.command = command; self.control = control; self.sourcePID = sourcePID; self.location = location
    }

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

    /// - Parameter clickUnlocks: while another app's secure input hides the keyboard from the tap
    ///   (and so Esc), a physical click asks for the prompt instead.
    public static func decide(_ event: InputEvent, mode: TapMode, routing: PromptRouting = .none,
                              clickUnlocks: Bool = false) -> InputDecision {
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
            case .keyDown, .mouseDown, .mouseMoved, .mouseDragged, .scroll, .systemDefined, .other:
                return .touched
            case .keyUp, .flagsChanged, .mouseUp:
                return .drop
            }
        case .prompt:
            return decideForPrompt(event, routing: routing)
        }
    }

    private static func decideForPrompt(_ event: InputEvent, routing: PromptRouting) -> InputDecision {
        switch event.kind {
        case .keyDown, .keyUp:
            // Esc is Latch's: it cancels the prompt, whatever has the keyboard.
            if event.keyCode == escapeKeyCode {
                return event.kind == .keyDown && !event.isRepeat ? .escape : .drop
            }
            guard routing.keyboardToPrompt, !event.command, !event.control,
                  PasswordKeys.allows(event.keyCode) else { return .drop }
            return .pass
        case .flagsChanged:
            // Shift, Option and Caps Lock are needed for passwords; Command and Control alone do
            // nothing, and every key pressed with them is dropped above. fn / Globe is not passed.
            guard routing.keyboardToPrompt, event.keyCode != functionKeyCode else { return .drop }
            return .pass
        case .mouseMoved, .mouseDown, .mouseUp, .mouseDragged, .scroll:
            return routing.contains(event.location) ? .pass : .drop
        case .systemDefined, .other:
            return .drop
        }
    }
}

/// The keys that reach the prompt while it has the keyboard: what typing a password and moving
/// around the prompt need, and nothing else. Function keys, media keys, Mission Control,
/// Spotlight, Launchpad, dictation, Home/End/Page keys and Help are not on the list.
public enum PasswordKeys {
    public static func allows(_ keyCode: UInt16) -> Bool { allowed.contains(keyCode) }

    public static let allowed: Set<UInt16> = {
        var s = Set<UInt16>(0...50)            // letters, digits, punctuation, Return (36), Tab (48), Space (49), ISO § (10)
        s.formUnion([51, 117])                 // Delete, Forward Delete
        s.formUnion([65, 67, 69, 71, 75, 76, 78])  // keypad . * + clear / enter -
        s.formUnion(81...89)                   // keypad = and 0–7
        s.formUnion([91, 92])                  // keypad 8, 9
        s.formUnion([93, 94, 95, 102, 104])    // JIS ¥, _, keypad comma, Eisū, Kana
        s.formUnion(123...126)                 // arrows
        return s
    }()
}
