import AppKit
import ApplicationServices
import LatchCore
import os

/// Runs work on the main thread from the main run loop, in its common modes.
///
/// `DispatchQueue.main.async` blocks wait while another main-queue block is running, and an alert's
/// `runModal` inside such a block is exactly that, so Esc would wait for the alert to close. Blocks
/// given to the run loop are served by every nested loop too: alerts, menus, modal sessions.
enum MainRunLoop {
    static func perform(_ block: @escaping @MainActor () -> Void) {
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { block() } }
        CFRunLoopWakeUp(main)
    }
}

/// What the system reports about Latch's own tap.
struct TapReport: Equatable {
    var enabled: Bool
    var coverage: Coverage
}

/// The event tap. While locked it drops every event from the physical keyboard, trackpad and mouse
/// and lets through events that software posts (automation, agents, and remappers that repost keys).
/// The rules are `InputFilter`'s; this class only reads events and applies them.
///
/// The tap runs on its own thread with its own run loop, so a busy main thread never stalls input
/// decisions. A heartbeat proves the main thread can still act on Esc: a background timer asks the
/// main run loop to beat once a second, by the same route Esc takes. If no beat arrives for 10 s the
/// tap lets everything through until one does. If this process is suspended or killed, macOS
/// disables or removes the tap.
@MainActor
final class InputGuard: InputBlocking {
    private let context = TapContext()
    private var thread: TapThread?
    private var heartbeatTimer: DispatchSourceTimer?
    var onSignal: ((InputDecision.Signal, Int) -> Void)?
    var onStallEnded: ((TimeInterval) -> Void)?

    init() {
        context.deliver = { [weak self, weak context] signal, generation in
            MainRunLoop.perform {
                if signal == .touched { context?.touchHandled() }
                self?.onSignal?(signal, generation)
            }
        }
    }

    static var hasAccess: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt the first time; after that, opens Privacy & Security ▸ Accessibility.
    static func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    var isWorking: Bool {
        guard let port = context.port else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    func start() -> Bool {
        if context.port != nil { return true }
        guard Self.hasAccess else { return false }
        let info = Unmanaged.passUnretained(context).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: ~CGEventMask(0), callback: latchTapCallback, userInfo: info)
        else { return false }
        let thread = TapThread(port: port)
        thread.start()
        guard thread.waitUntilRunning() else {
            CFMachPortInvalidate(port)
            return false
        }
        context.port = port
        context.beat()
        CGEvent.tapEnable(tap: port, enable: true)
        self.thread = thread
        startHeartbeat()
        return true
    }

    func stop() {
        heartbeatTimer?.cancel(); heartbeatTimer = nil
        context.apply(.passAll, .none, generation: context.generation, clickUnlocks: false)
        guard let port = context.port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        context.port = nil
        CFMachPortInvalidate(port)
        thread?.stopRunLoop()
        thread = nil
    }

    func revive() -> Bool {
        guard let port = context.port else { return false }
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }

    var revivals: Int { context.revivals }

    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int, clickUnlocks: Bool) {
        context.apply(mode, routing, generation: generation, clickUnlocks: clickUnlocks)
    }

    /// What the system's list of event taps says about this process's filtering tap at the HID point:
    /// enabled, and which input its mask holds. Nil if it isn't in the list. Reads configuration only;
    /// posts nothing (QA L4, round 2).
    func inspect() -> TapReport? {
        guard context.port != nil else { return nil }
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return nil }
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return nil }
        let me = getpid()
        let ours = taps.prefix(Int(count)).filter {
            $0.tappingProcess == me && $0.tapPoint == .cghidEventTap && $0.options == .defaultTap
        }
        guard !ours.isEmpty else { return nil }
        // There should be one; if there are more, the weakest decides.
        return TapReport(enabled: ours.allSatisfy(\.enabled),
                         coverage: ours.map { Coverage(mask: $0.eventsOfInterest) }.reduce(.full) {
                             Coverage(keyboard: $0.keyboard && $1.keyboard, mouse: $0.mouse && $1.mouse)
                         })
    }

    /// Debug builds: from this moment the tap passes everything and is switched off, whatever the
    /// main thread is doing. Safe to call from any thread.
    nonisolated func forceOpen() { context.forceOpen() }

    /// Debug builds: the callback itself passes everything once this monotonic time (in
    /// nanoseconds, counting sleep) is reached, even if no timer fires.
    nonisolated func openAt(monotonicNanoseconds: UInt64) { context.setDeadline(monotonicNanoseconds) }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            // Served only if the main run loop is serving blocks: the same route Esc takes.
            MainRunLoop.perform { self?.beat() }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func beat() {
        if let gap = context.beat() { onStallEnded?(gap) }
    }
}

/// Shared between the main thread and the tap's thread. Every field is behind the lock.
final class TapContext: @unchecked Sendable {
    private struct State {
        var mode: TapMode = .passAll
        var routing = PromptRouting.none
        var generation = 0
        var clickUnlocks = false
        var forcedOpen = false
        var deadline: UInt64?
        var touchPending = false
        var port: CFMachPort?
        /// When the main thread last beat (uptime, not counting sleep).
        var heartbeat: UInt64?
        /// The tap let something through because the heartbeat was late, since the last beat.
        var stalled = false
        /// A left-button press on the prompt was let through and not yet released.
        var pressInProgress = false
        /// How many times the callback switched the tap back on after macOS disabled it.
        var revivals = 0
    }

    /// If the main thread stops answering for this long while locked, the tap passes everything
    /// until it answers again: a hung Latch must not keep the Mac locked, and nothing could unlock
    /// it (Esc and the prompt both need the main thread).
    static let heartbeatLimit: UInt64 = 10 * 1_000_000_000

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Hands a signal, with the generation it was captured in, to the main thread.
    var deliver: (@Sendable (InputDecision.Signal, Int) -> Void)?
    /// The number of the topmost visible window under a point, read at the moment of a click on the
    /// tap's thread. Replaced in tests.
    let windowAt: @Sendable (CGPoint) -> Int?

    init(windowAt: @escaping @Sendable (CGPoint) -> Int? = { TapContext.window(at: $0) }) {
        self.windowAt = windowAt
    }

    /// The tap's own revivals so far; the watchdog reads each one back (QA L4, round 3).
    var revivals: Int { state.withLockUnchecked { $0.revivals } }

    var port: CFMachPort? {
        get { state.withLockUnchecked { $0.port } }
        set { state.withLockUnchecked { $0.port = newValue } }
    }

    var generation: Int { state.withLockUnchecked { $0.generation } }

    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int = 0, clickUnlocks: Bool = false) {
        state.withLockUnchecked {
            if $0.mode != mode || $0.routing.pid != routing.pid { $0.pressInProgress = false }
            $0.mode = mode; $0.routing = routing; $0.generation = generation; $0.clickUnlocks = clickUnlocks
        }
    }

    /// The main thread is alive. Returns the time since the previous beat, in seconds, if the tap had
    /// to let input through meanwhile.
    @discardableResult
    func beat() -> TimeInterval? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return state.withLockUnchecked { s -> TimeInterval? in
            defer { s.heartbeat = now; s.stalled = false }
            guard s.stalled, let last = s.heartbeat, now > last else { return nil }
            return Double(now - last) / 1_000_000_000
        }
    }

    func setHeartbeat(_ uptimeNanoseconds: UInt64) { state.withLockUnchecked { $0.heartbeat = uptimeNanoseconds } }

    func setDeadline(_ nanoseconds: UInt64) { state.withLockUnchecked { $0.deadline = nanoseconds } }

    func forceOpen() {
        let port = state.withLockUnchecked { s -> CFMachPort? in
            s.forcedOpen = true
            s.mode = .passAll
            return s.port
        }
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
    }

    /// Runs on the tap's thread for every event.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let kind = InputEvent.Kind(cgEventType: type.rawValue)
        let (mode, routing, open, clickUnlocks, port, generation, pressing) = state.withLockUnchecked {
            s -> (TapMode, PromptRouting, Bool, Bool, CFMachPort?, Int, Bool) in
            let expired = s.deadline.map { clock_gettime_nsec_np(CLOCK_MONOTONIC) >= $0 } ?? false
            if expired { s.forcedOpen = true; s.mode = .passAll }
            // A silent main thread opens the tap for as long as it stays silent.
            let hung = s.mode != .passAll && (s.heartbeat.map { uptime > $0 && uptime - $0 > Self.heartbeatLimit } ?? false)
            if hung { s.stalled = true }
            return (s.mode, s.routing.current(atUptime: uptime), s.forcedOpen || hung, s.clickUnlocks, s.port, s.generation,
                    s.pressInProgress)
        }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS switches a slow tap off; switch it straight back on while it has work to do. The
            // watchdog sees the count go up and reads the tap back before saying "Locked" again.
            if mode != .passAll, !open, let port {
                state.withLockUnchecked { $0.revivals += 1 }
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        default:
            break
        }
        if open { return Unmanaged.passUnretained(event) }
        let input = InputEvent(
            kind: kind,
            keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            command: event.flags.contains(.maskCommand),
            control: event.flags.contains(.maskControl),
            shift: event.flags.contains(.maskShift),
            option: event.flags.contains(.maskAlternate),
            // Software posts carry the poster's process ID; the keyboard, trackpad and mouse carry none.
            sourcePID: Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
            location: event.location)
        let windowAt = self.windowAt
        let decision = InputFilter.decide(input, mode: mode, routing: routing, clickUnlocks: clickUnlocks,
                                          pressInProgress: pressing,
                                          promptUnderPointer: { point in
                                              routing.windowNumber != nil && windowAt(point) == routing.windowNumber
                                          })
        if mode == .prompt, input.isFromHardware {
            switch kind {
            case .mouseDown: state.withLockUnchecked { $0.pressInProgress = decision.pass }
            case .mouseUp: state.withLockUnchecked { $0.pressInProgress = false }
            default: break
            }
        }
        if let signal = decision.signal { send(signal, generation: generation) }
        return decision.pass ? Unmanaged.passUnretained(event) : nil
    }

    /// Esc always goes through; touches are coalesced (one waiting at a time) so a moving finger
    /// can't flood the main thread.
    private func send(_ signal: InputDecision.Signal, generation: Int) {
        if signal == .touched {
            let first = state.withLockUnchecked { s -> Bool in
                if s.touchPending { return false }
                s.touchPending = true
                return true
            }
            guard first else { return }
        }
        deliver?(signal, generation)
    }

    /// The main thread has taken the waiting touch; the next one may be sent.
    func touchHandled() { state.withLockUnchecked { $0.touchPending = false } }

    /// The window list, read at the moment of a click (front to back). Only called for a plain left
    /// click inside the prompt's last known window, so its cost is paid once per click.
    static func window(at point: CGPoint) -> Int? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0,
                  bounds.contains(point) else { continue }
            return (w[kCGWindowNumber as String] as? NSNumber)?.intValue
        }
        return nil
    }
}

/// The tap's thread: one run loop holding the tap's source, running until stopped.
private final class TapThread: Thread, @unchecked Sendable {
    private let port: CFMachPort
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var loop: CFRunLoop?

    init(port: CFMachPort) {
        self.port = port
        super.init()
        name = "Latch input tap"
        qualityOfService = .userInteractive
    }

    override func main() {
        // Nil if `start` gave up waiting and invalidated the port before this thread ran.
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
        let current = CFRunLoopGetCurrent()
        CFRunLoopAddSource(current, source, .commonModes)
        lock.withLock { loop = current }
        ready.signal()
        // Returns when stopped, or when the port is invalidated and the source goes with it.
        CFRunLoopRun()
    }

    func waitUntilRunning() -> Bool { ready.wait(timeout: .now() + 2) == .success }

    func stopRunLoop() {
        if let loop = lock.withLock({ loop }) { CFRunLoopStop(loop) }
    }
}

/// The tap's source is on its own thread's run loop, so this runs there.
private let latchTapCallback: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    return Unmanaged<TapContext>.fromOpaque(info).takeUnretainedValue().handle(type, event)
}
