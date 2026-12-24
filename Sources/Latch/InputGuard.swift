import AppKit
import ApplicationServices
import LatchCore
import os

/// Runs work on the main thread from the main run loop, in its common modes (QA L5).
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

/// The event tap. While locked it drops every event from the physical keyboard, trackpad and mouse
/// and lets through events that software posts (automation, agents, Screen Sharing, and remappers
/// that repost keys). The rules are `InputFilter`'s; this class only reads events and applies them.
///
/// The tap runs on its own thread with its own run loop, so a busy main thread never stalls input
/// decisions. A heartbeat proves the main thread can still act on Esc: a background timer asks the
/// main run loop to beat once a second, by the same route Esc takes. If no beat arrives for 10 s the
/// tap lets everything through until one does, and the gap is reported. If this process is suspended
/// or killed, macOS disables or removes the tap.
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

    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int, clickUnlocks: Bool) {
        context.apply(mode, routing, generation: generation, clickUnlocks: clickUnlocks)
    }

    /// Posts one key down and up (F20, which does nothing by default) and one pointer move to where
    /// the pointer already is, each marked with a random token, at the point where hardware events
    /// enter. The tap recognises its own marks and drops them, whatever its mode. If one didn't arrive,
    /// that part of the input isn't covered (QA L4). If a probe were ever not dropped, it would reach
    /// the front app as an F20 or a zero-distance move.
    func checkCoverage(_ done: @escaping @MainActor (Coverage) -> Void) {
        let token = Int64.random(in: 1...Int64.max)
        context.startProbe(token)
        let source = CGEventSource(stateID: .hidSystemState)
        var posted = true
        for down in [true, false] {
            guard let key = CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: down) else { posted = false; continue }
            key.setIntegerValueField(.eventSourceUserData, value: token)
            key.post(tap: .cghidEventTap)
        }
        let here = CGEvent(source: nil)?.location ?? .zero
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: here, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: token)
            move.post(tap: .cghidEventTap)
        } else {
            posted = false
        }
        let context = self.context
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + LockTiming.coverageProbeWait) {
            let seen = context.probeResult(token)
            MainRunLoop.perform { done(posted ? seen : Coverage(keyboard: seen.keyboard && posted, mouse: seen.mouse && posted)) }
        }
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
        var probeToken: Int64 = 0
        /// Earlier tokens, so a probe event that arrives after a newer check started is still
        /// recognised and dropped rather than reaching the front app (review round 2).
        var oldProbeTokens: [Int64] = []
        var probeKeyDown = false, probeKeyUp = false, probeMouse = false
    }

    /// If the main thread stops answering for this long while locked, the tap passes everything
    /// until it answers again: a hung Latch must not keep the Mac locked, and nothing could unlock
    /// it (Esc and the prompt both need the main thread).
    static let heartbeatLimit: UInt64 = 10 * 1_000_000_000

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Hands a signal, with the generation it was captured in, to the main thread.
    var deliver: (@Sendable (InputDecision.Signal, Int) -> Void)?

    var port: CFMachPort? {
        get { state.withLockUnchecked { $0.port } }
        set { state.withLockUnchecked { $0.port = newValue } }
    }

    var generation: Int { state.withLockUnchecked { $0.generation } }

    func apply(_ mode: TapMode, _ routing: PromptRouting, generation: Int = 0, clickUnlocks: Bool = false) {
        state.withLockUnchecked {
            $0.mode = mode; $0.routing = routing; $0.generation = generation; $0.clickUnlocks = clickUnlocks
        }
    }

    /// The main thread is alive. Returns the length of the gap, in seconds, if the tap had to let input
    /// through because of it.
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

    func startProbe(_ token: Int64) {
        state.withLockUnchecked { s in
            if s.probeToken != 0 { s.oldProbeTokens = Array((s.oldProbeTokens + [s.probeToken]).suffix(4)) }
            s.probeToken = token; s.probeKeyDown = false; s.probeKeyUp = false; s.probeMouse = false
        }
    }

    func probeResult(_ token: Int64) -> Coverage {
        state.withLockUnchecked { s in
            guard s.probeToken == token else { return Coverage(keyboard: false, mouse: false) }
            return Coverage(keyboard: s.probeKeyDown && s.probeKeyUp, mouse: s.probeMouse)
        }
    }

    /// Runs on the tap's thread for every event.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let mark = event.getIntegerValueField(.eventSourceUserData)
        let kind = InputEvent.Kind(cgEventType: type.rawValue)
        let snapshot = state.withLockUnchecked { s -> (TapMode, PromptRouting, Bool, Bool, CFMachPort?, Int, Bool)? in
            // Latch's own coverage probe: note it and drop it, in every mode.
            if s.probeToken != 0, mark == s.probeToken {
                switch kind {
                case .keyDown: s.probeKeyDown = true
                case .keyUp: s.probeKeyUp = true
                case .mouseMoved: s.probeMouse = true
                default: break
                }
                return nil
            }
            if mark != 0, s.oldProbeTokens.contains(mark) { return nil }
            let expired = s.deadline.map { clock_gettime_nsec_np(CLOCK_MONOTONIC) >= $0 } ?? false
            if expired { s.forcedOpen = true; s.mode = .passAll }
            // A silent main thread opens the tap for as long as it stays silent.
            let hung = s.mode != .passAll && (s.heartbeat.map { uptime > $0 && uptime - $0 > Self.heartbeatLimit } ?? false)
            if hung { s.stalled = true }
            return (s.mode, s.routing.current(atUptime: uptime), s.forcedOpen || hung, s.clickUnlocks, s.port, s.generation, hung)
        }
        guard let (mode, routing, open, clickUnlocks, port, generation, _) = snapshot else { return nil }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS switches a slow tap off; switch it straight back on while it has work to do.
            if mode != .passAll, !open, let port { CGEvent.tapEnable(tap: port, enable: true) }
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
            // Software posts carry the poster's process ID; the keyboard, trackpad and mouse carry none.
            sourcePID: Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
            location: event.location)
        let decision = InputFilter.decide(input, mode: mode, routing: routing, clickUnlocks: clickUnlocks)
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
