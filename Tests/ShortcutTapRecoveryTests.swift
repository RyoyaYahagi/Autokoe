import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// Compile the real ShortcutMonitor, Shortcut, event thread and dispatch path.
// Only the OS event source and unrelated app services are replaced. No event
// is posted to the user's session, and no system event tap is installed.
struct LegacyKeyboardShortcut { let carbonKeyCode: Int; let carbonModifiers: Int }
enum RecordingShortcutModeHandler { static let doubleTapThreshold: TimeInterval = 0.7 }
enum UserSessionInputPolicy {
    static func startObserving() {}
    static var allowsShortcutHandling: Bool { true }
    static var allowsShortcutDispatch: Bool { true }
}
enum ShortcutDiagnostics {
    static func register(_ monitor: ShortcutMonitor, owner: String) {}
    static func observeEnvironment(reason: String) {}
    static func notice(_ message: String) {}
    static func warning(_ message: String) {}
    static func error(_ message: String) {}
    static func shouldTraceKey(code: UInt16, flags: NSEvent.ModifierFlags) -> Bool { false }
    static var captureSummary: String { "none" }
}

private final class FakeTap: ShortcutEventTap {
    let callback: @Sendable (CGEventType, CGEvent) -> Bool
    var isValid = true
    var isEnabled = true
    var stopped = false
    var silent = false // The port can stay valid/enabled without delivering callbacks.
    init(_ callback: @escaping @Sendable (CGEventType, CGEvent) -> Bool) { self.callback = callback }
    func enable() { isEnabled = true }
    func stop() { stopped = true; isValid = false; isEnabled = false }
}

// Only touched on ShortcutEventTapThread.
private final class Source: @unchecked Sendable {
    var taps: [FakeTap] = []
    var counter: UInt32 = 100
    var allowed = true
    var secure = false
    var held = false
    var failNext = false
    var attempts = 0
    var active: FakeTap { taps.last! }

    func install(_ callback: @escaping @Sendable (CGEventType, CGEvent) -> Bool) throws -> FakeTap {
        attempts += 1
        if failNext {
            failNext = false
            throw ShortcutEventTapError.creationFailed
        }
        let tap = FakeTap(callback)
        taps.append(tap)
        return tap
    }

    func flags(_ down: Bool, right: Bool = true, retired: Bool = false) {
        let event = CGEvent(source: nil)!
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(right ? kVK_RightOption : kVK_Option))
        event.flags = down ? .maskAlternate : []
        if !retired {
            if right { held = down }
            counter &+= 1
        }
        if retired {
            if taps[0].stopped { _ = taps[0].callback(.flagsChanged, event) }
        } else if !active.silent {
            _ = active.callback(.flagsChanged, event)
        }
    }
}

@MainActor
private final class Harness {
    private let source: Source
    let monitor: ShortcutMonitor
    let workspace = NotificationCenter()
    var events: [String] = []

    init(shortcut: Shortcut = .rightOption) {
        let source = Source()
        self.source = source
        monitor = ShortcutMonitor(
            makeEventTap: { _, callback in try source.install(callback) },
            isKeyDown: { _ in false },
            isShortcutPressed: { _ in source.held },
            modifierEventCounter: { source.secure ? nil : source.counter },
            allowsInput: { source.allowed },
            allowsDispatch: { true },
            workspaceNotificationCenter: workspace,
            appNotificationCenter: NotificationCenter()
        )
        precondition(monitor.start(
            shortcuts: [.primaryRecording: shortcut],
            onShortcutDown: { [weak self] _, _ in self?.events.append("down") },
            onShortcutUp: { [weak self] _, _ in self?.events.append("up") },
            onMonitoringReset: { [weak self] _ in self?.events.append("reset") }
        ))
    }

    func tap<T>(_ body: @escaping @Sendable (Source) -> T) -> T {
        let source = source
        return ShortcutEventTapThread.shared.performAndWait { body(source) }
    }

    func check(_ reason: String = "health-check") { monitor.recoverEventTap(reason: reason) }
    var installs: Int { tap { $0.taps.count } }

    func flush() async {
        // The worker dispatches a main-queue block which enqueues a MainActor task.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                Task { @MainActor in continuation.resume() }
            }
        }
    }
}

@main
@MainActor
struct ShortcutTapRecoveryTests {
    static var failures = 0

    static func expect(_ result: Bool, _ message: String) {
        print(result ? "PASS \(message)" : "FAIL \(message)")
        if !result { failures += 1 }
    }

    static func main() async {
        do {
            let h = Harness()
            for _ in 0..<360 { h.check() }
            h.check("app-active")
            h.tap { $0.flags(true, right: false); $0.flags(false, right: false) }
            h.check()
            h.check()
            await h.flush()
            expect(h.installs == 1 && h.events.isEmpty, "idle, app activation and left Option do not trigger recovery")
            h.tap { $0.counter &+= 2 }
            h.check()
            expect(h.installs == 1, "one unconfirmed sample never restarts a tap")
            h.tap { $0.flags(true, right: false) }
            h.check()
            h.check()
            expect(h.installs == 1, "late delivery clears suspicion")
            h.tap { $0.counter = 0 }
            h.check()
            h.check()
            expect(h.installs == 1, "counter rollback establishes a new baseline")
        }
        do {
            let h = Harness()
            h.tap { $0.active.silent = true; $0.flags(true); $0.flags(false) }
            h.check()
            h.check()
            expect(h.installs == 2 && h.tap { $0.taps.first!.stopped }, "confirmed modifier silence rotates a still-enabled tap")
            expect(h.monitor.diagnosticSummary.contains("lastIssue=modifier-delivery-gap"), "delivery gap remains visible after a successful repair")
            h.tap { $0.flags(true, retired: true); $0.flags(false, retired: true) }
            await h.flush()
            expect(h.events.isEmpty, "retired callbacks are ignored and missing input is not replayed")
            h.tap { $0.flags(true) }
            await h.flush()
            h.tap { $0.flags(false) }
            await h.flush()
            expect(h.events == ["down", "up"], "fresh right Option pair dispatches once")
        }
        do {
            let h = Harness()
            h.tap { source in
                source.flags(true, right: false)
                source.flags(false, right: false)
                source.active.silent = true
                source.flags(true)
                source.flags(false)
            }
            h.check()
            h.check()
            expect(h.installs == 2, "delivery that stops partway through a sample interval can recover")
        }
        do {
            let h = Harness()
            h.tap { $0.flags(true) }
            await h.flush()
            let center = h.workspace
            let wake = NSWorkspace.didWakeNotification
            await Task.detached { center.post(name: wake, object: nil) }.value
            await h.flush()
            expect(h.installs == 2, "workspace wake notification reaches the worker")
            h.check("display-wake")
            h.check("session-active")
            h.check()
            h.check()
            expect(h.installs == 2, "wake burst refreshes once")
            h.tap { $0.flags(false) }
            await h.flush()
            expect(h.events == ["down", "up"], "a physically held shortcut survives wake until the real release")
        }
        do {
            let h = Harness()
            h.tap { $0.flags(true) }
            await h.flush()
            h.tap { $0.active.silent = true; $0.flags(false) } // up lost while asleep
            h.check("wake")
            await h.flush()
            expect(h.events == ["down", "reset"], "release lost during sleep clears the gesture, not a synthetic toggle")
            expect(h.monitor.diagnosticSummary.contains("lastIssue=missed-modifier-release"), "sleep release loss is distinguishable from a delivery gap")
            h.tap { $0.flags(true) }
            await h.flush()
            h.tap { $0.flags(false) }
            await h.flush()
            expect(h.events == ["down", "reset", "down", "up"], "first complete right Option press after wake is accepted")
        }
        do {
            let h = Harness()
            h.tap { $0.flags(true) }
            await h.flush()
            h.tap { $0.held = false; $0.counter &+= 1 }
            h.check()
            await h.flush()
            expect(h.events == ["down"], "single missing physical sample cannot stop a hold")
            h.check()
            h.check()
            await h.flush()
            expect(h.events == ["down", "reset"], "ordinary health checks reconcile a lost release exactly once")
        }
        do {
            let h = Harness()
            h.tap { $0.flags(true) }
            await h.flush()
            h.tap { $0.held = false }
            h.check()
            h.tap { $0.held = true }
            h.check()
            h.check()
            h.tap { $0.flags(false) }
            await h.flush()
            expect(h.events == ["down", "up"], "a transient key-state mismatch does not end a genuine hold")
        }
        do {
            let h = Harness()
            h.tap { $0.allowed = false; $0.counter &+= 2 }
            h.check("session-active")
            h.tap { $0.allowed = true; $0.secure = true }
            h.check()
            h.check()
            expect(h.installs == 1, "locked or secure input defers replacement")
            h.tap { $0.secure = false }
            h.check()
            expect(h.installs == 2, "deferred session refresh resumes after input becomes available")
        }
        do {
            let h = Harness()
            h.tap { $0.failNext = true }
            h.check("display-wake")
            expect(h.tap { $0.attempts == 2 && !$0.active.stopped }, "a failed replacement keeps the old tap")
            h.tap { $0.flags(true) }
            await h.flush()
            h.tap { $0.flags(false) }
            await h.flush()
            expect(h.events == ["down", "up"], "the retained tap still delivers events")
            h.check()
            expect(h.installs == 2 && h.tap { $0.attempts == 3 }, "health check retries a failed wake refresh")
        }
        do {
            let h = Harness()
            h.tap { source in
                source.active.isEnabled = false
                _ = source.active.callback(.tapDisabledByTimeout, CGEvent(source: nil)!)
            }
            expect(h.installs == 1 && h.tap { $0.active.isEnabled }, "timeout still re-enables in place")
            h.tap { $0.active.isValid = false }
            h.check()
            expect(h.installs == 2, "invalid port still rebuilds")
            h.monitor.stop()
            h.check("wake")
            expect(h.installs == 2 && h.tap { $0.active.stopped }, "stop prevents resurrection on wake")
        }
        do {
            let h = Harness(shortcut: .key(keyCode: UInt16(kVK_Return), modifierFlags: []))
            h.check("wake")
            h.tap { $0.counter &+= 2 }
            h.check()
            h.check()
            expect(h.installs == 1, "non-modifier-only monitors do not rotate")
        }
        if failures > 0 { print("FAILURES \(failures)"); exit(1) }
    }
}
