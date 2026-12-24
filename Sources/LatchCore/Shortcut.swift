import Foundation

/// The global shortcut that locks. It only ever locks: pressing it while locked does nothing, so
/// software can't unlock with it.
public struct Shortcut: Equatable, Sendable {
    public var keyCode: UInt32
    public var control: Bool
    public var option: Bool
    public var command: Bool
    public var shift: Bool
    public var key: String

    /// Control–Option–L, in the family of Curtain's Control–Option–C and DayScribe's Control–Option–N.
    /// 37 is kVK_ANSI_L.
    public static let standard = Shortcut(keyCode: 37, control: true, option: true, command: false, shift: false, key: "L")

    public init(keyCode: UInt32, control: Bool, option: Bool, command: Bool, shift: Bool, key: String) {
        self.keyCode = keyCode; self.control = control; self.option = option
        self.command = command; self.shift = shift; self.key = key
    }

    /// Menu glyphs in Apple's order: ⌃⌥⇧⌘.
    public var symbols: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key
    }

    /// Spelled out for tooltips and the README: "Control–Option–L".
    public var spoken: String {
        ([control ? "Control" : nil, option ? "Option" : nil, shift ? "Shift" : nil, command ? "Command" : nil]
            .compactMap { $0 } + [key]).joined(separator: "–")
    }
}

#if DEBUG
/// `--lock-for <seconds>`: debug builds lock at launch and always let go after this long.
/// Compiled into debug builds only; `scripts/build.sh` checks the release binary doesn't contain it.
public enum DebugLockArgument {
    public static let flag = "--lock-for"
    /// Long enough for a first test, short enough that a mistake costs little.
    public static let range: ClosedRange<Double> = 5...600

    public enum Parsed: Equatable, Sendable {
        case absent
        case seconds(Double)
        case invalid(String)
    }

    public static func parse(_ arguments: [String]) -> Parsed {
        guard let i = arguments.firstIndex(of: flag) else { return .absent }
        guard i + 1 < arguments.count else { return .invalid("\(flag) needs a number of seconds") }
        let text = arguments[i + 1]
        guard let seconds = Double(text), seconds.isFinite else { return .invalid("\(flag): \"\(text)\" is not a number") }
        guard range.contains(seconds) else {
            return .invalid("\(flag) takes \(Int(range.lowerBound)) to \(Int(range.upperBound)) seconds, not \(text)")
        }
        return .seconds(seconds)
    }
}
#endif
