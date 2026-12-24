import AppKit
import ApplicationServices
import LatchCore
import os

/// The event tap. While locked it drops every event from the physical keyboard, trackpad and mouse
/// and lets through events that software posts (automation, agents, Screen Sharing). The rules are
/// `InputFilter`'s; this class only reads events and applies them.
///
/// The tap runs on its own thread with its own run loop, so a busy or blocked main thread (an
/// alert, the menu, a slow frame) never stalls input decisions, and so the debug deadline can
/// open it from any thread. If this process is suspended or killed, macOS disables or removes the
/// tap and input flows normally again.
@MainActor
final class InputGuard: InputBlocking {
    private let context = TapContext()
    private var thread: TapThread?
    var onSignal: ((InputDecision.Signal) -> Void)?

    init() {
        context.deliver = { [weak self, weak context] signal in
            DispatchQueue.main.async {
                if signal == .touched { context?.touchHandled() }
                MainActor.assumeIsolated { self?.onSignal?(signal) }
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
        CGEvent.tapEnable(tap: port, enable: true)
        self.thread = thread
        return true
    }

    func stop() {
        context.apply(.passAll, .none)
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

    func apply(_ mode: TapMode, _ routing: PromptRouting) { context.apply(mode, routing) }

    func heartbeat() { context.beat() }

    /// Debug builds: from this moment the tap passes everything and is switched off, whatever the
    /// main thread is doing. Safe to call from any thread.
    nonisolated func forceOpen() { context.forceOpen() }

    /// Debug builds: the callback itself passes everything once this monotonic time (in
    /// nanoseconds, counting sleep) is reached, even if no timer fires.
    nonisolated func openAt(monotonicNanoseconds: UInt64) { context.setDeadline(monotonicNanoseconds) }
}

/// Shared between the main thread and the tap's thread. Every field is behind the lock.
final class TapContext: @unchecked Sendable {
    private struct State {
        var mode: TapMode = .passAll
        var routing = PromptRouting.none
        var forcedOpen = false
        var deadline: UInt64?
        var touchPending = false
        var port: CFMachPort?
        /// When the main thread last said it was alive (uptime, not counting sleep).
        var heartbeat: UInt64?
    }

    /// If the main thread stops answering for this long while locked, the tap passes everything
    /// until it answers again: a hung Latch must not keep the Mac locked, and nothing could unlock
    /// it (Esc and the prompt both need the main thread).
    static let heartbeatLimit: UInt64 = 10 * 1_000_000_000

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Hands a signal to the main thread. Set once, before the first tap is created.
    var deliver: (@Sendable (InputDecision.Signal) -> Void)?

    var port: CFMachPort? {
        get { state.withLockUnchecked { $0.port } }
        set { state.withLockUnchecked { $0.port = newValue } }
    }

    func apply(_ mode: TapMode, _ routing: PromptRouting) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        state.withLockUnchecked { $0.mode = mode; $0.routing = routing; $0.heartbeat = now }
    }

    func beat() { setHeartbeat(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }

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
        let (mode, routing, open, port) = state.withLockUnchecked { s -> (TapMode, PromptRouting, Bool, CFMachPort?) in
            let expired = s.deadline.map { clock_gettime_nsec_np(CLOCK_MONOTONIC) >= $0 } ?? false
            if expired { s.forcedOpen = true; s.mode = .passAll }
            // A silent main thread opens the tap for as long as it stays silent.
            let hung = s.heartbeat.map { uptime > $0 && uptime - $0 > Self.heartbeatLimit } ?? false
            return (s.mode, s.routing, s.forcedOpen || hung, s.port)
        }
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
            kind: InputEvent.Kind(cgEventType: type.rawValue),
            keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            command: event.flags.contains(.maskCommand),
            control: event.flags.contains(.maskControl),
            // Software posts carry the poster's process ID; the keyboard, trackpad and mouse carry none.
            sourcePID: Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
            location: event.location)
        let decision = InputFilter.decide(input, mode: mode, routing: routing)
        if let signal = decision.signal { send(signal) }
        return decision.pass ? Unmanaged.passUnretained(event) : nil
    }

    /// Esc always goes through; touches are coalesced (one waiting at a time) so a moving finger
    /// can't flood the main thread.
    private func send(_ signal: InputDecision.Signal) {
        if signal == .touched {
            let first = state.withLockUnchecked { s -> Bool in
                if s.touchPending { return false }
                s.touchPending = true
                return true
            }
            guard first else { return }
        }
        deliver?(signal)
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
