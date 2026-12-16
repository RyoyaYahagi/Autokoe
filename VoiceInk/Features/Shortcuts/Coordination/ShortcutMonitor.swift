import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

@MainActor
final class ShortcutMonitor {
    typealias EventTapFactory = @Sendable (CGEventMask, @escaping @Sendable (CGEventType, CGEvent) -> Bool) throws -> any ShortcutEventTap
    typealias ShortcutCallback = @MainActor (ShortcutAction, TimeInterval) async -> Void

    private let worker: ShortcutMonitorWorker
    private let tapThread = ShortcutEventTapThread.shared
    private let workspaceNotificationCenter: NotificationCenter
    private let appNotificationCenter: NotificationCenter
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var appLifecycleObservers: [NSObjectProtocol] = []

    init(
        owner: String = "shortcuts",
        makeEventTap: @escaping EventTapFactory = {
            try SystemShortcutEventTap(eventsOfInterest: $0, handler: $1)
        },
        isKeyDown: @escaping @Sendable (UInt16) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) },
        isShortcutPressed: @escaping @Sendable (Shortcut) -> Bool = { $0.isCurrentlyPressed },
        modifierEventCounter: @escaping @Sendable () -> UInt32? = {
            guard !IsSecureEventInputEnabled() else { return nil }
            return CGEventSource.counterForEventType(.combinedSessionState, eventType: .flagsChanged)
        },
        heldRecordingShortcut: @escaping @Sendable () -> Shortcut? = { nil },
        hasPendingDoubleTap: @escaping @Sendable (ShortcutAction, TimeInterval) -> Bool = { _, _ in false },
        allowsInput: @escaping @Sendable () -> Bool = { UserSessionInputPolicy.allowsShortcutHandling },
        allowsDispatch: @escaping @MainActor @Sendable () -> Bool = { UserSessionInputPolicy.allowsShortcutDispatch },
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        appNotificationCenter: NotificationCenter = .default
    ) {
        UserSessionInputPolicy.startObserving()
        worker = ShortcutMonitorWorker(
            owner: owner,
            makeEventTap: makeEventTap,
            isKeyDown: isKeyDown,
            isShortcutPressed: isShortcutPressed,
            modifierEventCounter: modifierEventCounter,
            heldRecordingShortcut: heldRecordingShortcut,
            hasPendingDoubleTap: hasPendingDoubleTap,
            allowsInput: allowsInput,
            allowsDispatch: allowsDispatch
        )
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.appNotificationCenter = appNotificationCenter
        ShortcutDiagnostics.register(self, owner: owner)
        for (name, reason) in [
            (NSWorkspace.didWakeNotification, "wake"),
            (NSWorkspace.screensDidWakeNotification, "display-wake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session-active"),
        ] {
            lifecycleObservers.append(workspaceNotificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.recoverEventTap(reason: reason) }
            })
        }
        appLifecycleObservers.append(
            appNotificationCenter.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.recoverEventTap(reason: "app-active") }
            }
        )
    }

    @discardableResult
    func start(
        shortcuts: [ShortcutAction: Shortcut],
        interruptibleActions: Set<ShortcutAction> = [],
        standaloneModifierActions: Set<ShortcutAction> = [],
        doubleTapActions: Set<ShortcutAction> = [],
        reservedShortcuts: [Shortcut] = [],
        onShortcutDown: @escaping ShortcutCallback,
        onShortcutUp: @escaping ShortcutCallback,
        onShortcutInterrupted: ShortcutCallback? = nil,
        onStandaloneModifierChord: (@MainActor (ShortcutAction) -> Void)? = nil,
        onMonitoringReset: (@MainActor (Set<ShortcutAction>) -> Void)? = nil,
        onMissedRelease: (@MainActor (ShortcutAction) -> Void)? = nil,
        reason: String = "refresh"
    ) -> Bool {
        let worker = worker
        return tapThread.performAndWait {
            worker.start(
                shortcuts: shortcuts,
                interruptibleActions: interruptibleActions,
                standaloneModifierActions: standaloneModifierActions,
                doubleTapActions: doubleTapActions,
                reservedShortcuts: reservedShortcuts,
                onShortcutDown: onShortcutDown,
                onShortcutUp: onShortcutUp,
                onShortcutInterrupted: onShortcutInterrupted,
                onStandaloneModifierChord: onStandaloneModifierChord,
                onMonitoringReset: onMonitoringReset,
                onMissedRelease: onMissedRelease,
                reason: reason
            )
        }
    }

    func updateStandaloneModifierActions(
        _ actions: Set<ShortcutAction>,
        doubleTapActions: Set<ShortcutAction> = []
    ) {
        let worker = worker
        tapThread.performAndWait {
            worker.updateStandaloneModifierActions(actions, doubleTapActions: doubleTapActions)
        }
    }

    func resetShortcutStates(for actions: Set<ShortcutAction>) {
        let worker = worker
        tapThread.performAndWait { worker.resetShortcutStates(for: actions) }
    }

    func stop(reason: String = "stop") {
        let worker = worker
        tapThread.performAndWait { worker.stop(reason: reason) }
    }

    func recoverEventTap(reason: String = "health-check") {
        let worker = worker
        tapThread.performAndWait { worker.recoverEventTap(reason: reason) }
    }

    var diagnosticSummary: String {
        let worker = worker
        return tapThread.performAndWait { worker.diagnosticSummary }
    }

    isolated deinit {
        for observer in lifecycleObservers { workspaceNotificationCenter.removeObserver(observer) }
        for observer in appLifecycleObservers { appNotificationCenter.removeObserver(observer) }
        stop()
    }
}

/// Keeps matching and recovery on the tap thread; dispatch reads a locked snapshot.
private final class ShortcutMonitorWorker: @unchecked Sendable {
    typealias EventTapFactory = ShortcutMonitor.EventTapFactory
    typealias ShortcutCallback = ShortcutMonitor.ShortcutCallback

    fileprivate enum EventKind {
        case keyDown
        case keyUp
        case flagsChanged
        case mouseDown
        case mouseDragged
        case mouseUp
    }

    private struct ShortcutState {
        var shortcut: Shortcut
        var isDown = false
        var pressedAt: TimeInterval?
        var isInterrupted = false
        var requiresStandaloneRelease = false
        var recoveredMissedRelease = false
        var modifierFlagsAtPress: NSEvent.ModifierFlags = []
        var missedReleaseCandidate = false
    }

    private var shortcuts: [ShortcutAction: ShortcutState] = [:]
    // Cache keys to avoid allocating Array(shortcuts.keys) on every input event.
    private var monitoredActions: [ShortcutAction] = []
    private var pressedKeyCodes = Set<UInt16>()
    private var suppressedMouseButtons = Set<UInt16>()
    private var interruptibleActions: Set<ShortcutAction> = []
    private var standaloneModifierActions: Set<ShortcutAction> = []
    private var doubleTapActions: Set<ShortcutAction> = []
    private var chordDispatchPolicy = StandaloneModifierChordDispatchPolicy()
    private var reservedShortcuts: [Shortcut] = []
    private var onShortcutDown: ShortcutCallback?
    private var onShortcutUp: ShortcutCallback?
    private var onShortcutInterrupted: ShortcutCallback?
    private var onStandaloneModifierChord: (@MainActor (ShortcutAction) -> Void)?
    private var onMonitoringReset: (@MainActor (Set<ShortcutAction>) -> Void)?
    private var onMissedRelease: (@MainActor (ShortcutAction) -> Void)?
    private var eventTap: (any ShortcutEventTap)?
    private var recoveryTimer: Timer?
    private var tapToken = UUID()
    private let modifierEventCounter: @Sendable () -> UInt32?
    private var modifierSample: (session: UInt32, delivered: Int)?
    private var pendingModifierGap = false
    private var pendingRefresh: String?
    private var lastRefreshAt: TimeInterval?
    private var modifierRefreshes = 0
    private var generation: UInt64 = 0
    private var actionRevisions: [ShortcutAction: UInt64] = [:]
    private var nextActionRevision: UInt64 = 0
    private let makeEventTap: EventTapFactory
    private let isKeyDown: @Sendable (UInt16) -> Bool
    private let isShortcutPressed: @Sendable (Shortcut) -> Bool
    private let heldRecordingShortcut: @Sendable () -> Shortcut?
    private let hasPendingDoubleTap: @Sendable (ShortcutAction, TimeInterval) -> Bool
    private let allowsInput: @Sendable () -> Bool
    private let allowsDispatch: @MainActor @Sendable () -> Bool
    private let owner: String
    private var keyDownCount = 0
    private var keyUpCount = 0
    private var modifierEventCount = 0
    private var mouseEventCount = 0
    private var lastEventAt: TimeInterval?
    private var lastMatchAt: TimeInterval?
    private var lastInputAllowed: Bool?
    private var installFailures = 0
    private var lastInstallFailureLogAt: TimeInterval?
    private var lastTapIssue = "none"
    private var ignoredModifierChords = 0
    private var lastModifierMismatch = "none"
    private var lastModifierMismatchAt: TimeInterval?
    private var recoveredPresses = 0
    private var ignoredRepeats = 0
    private var lastRepeatLogAt: TimeInterval?

    private struct DispatchSnapshot: Sendable {
        var generation: UInt64 = 0
        var revisions: [ShortcutAction: UInt64] = [:]
    }
    private let dispatchValidity = OSAllocatedUnfairLock(initialState: DispatchSnapshot())

    private static let shortcutInterruptionWindow: TimeInterval = 1.0
    private static let recoveryCheckInterval: TimeInterval = 10.0

    init(
        owner: String,
        makeEventTap: @escaping EventTapFactory,
        isKeyDown: @escaping @Sendable (UInt16) -> Bool,
        isShortcutPressed: @escaping @Sendable (Shortcut) -> Bool,
        modifierEventCounter: @escaping @Sendable () -> UInt32?,
        heldRecordingShortcut: @escaping @Sendable () -> Shortcut?,
        hasPendingDoubleTap: @escaping @Sendable (ShortcutAction, TimeInterval) -> Bool,
        allowsInput: @escaping @Sendable () -> Bool,
        allowsDispatch: @escaping @MainActor @Sendable () -> Bool
    ) {
        self.makeEventTap = makeEventTap
        self.isKeyDown = isKeyDown
        self.isShortcutPressed = isShortcutPressed
        self.modifierEventCounter = modifierEventCounter
        self.heldRecordingShortcut = heldRecordingShortcut
        self.hasPendingDoubleTap = hasPendingDoubleTap
        self.allowsInput = allowsInput
        self.allowsDispatch = allowsDispatch
        self.owner = owner
    }

    @discardableResult
    func start(
        shortcuts: [ShortcutAction: Shortcut],
        interruptibleActions: Set<ShortcutAction> = [],
        standaloneModifierActions: Set<ShortcutAction> = [],
        doubleTapActions: Set<ShortcutAction> = [],
        reservedShortcuts: [Shortcut] = [],
        onShortcutDown: @escaping ShortcutCallback,
        onShortcutUp: @escaping ShortcutCallback,
        onShortcutInterrupted: ShortcutCallback? = nil,
        onStandaloneModifierChord: (@MainActor (ShortcutAction) -> Void)? = nil,
        onMonitoringReset: (@MainActor (Set<ShortcutAction>) -> Void)? = nil,
        onMissedRelease: (@MainActor (ShortcutAction) -> Void)? = nil,
        reason: String = "refresh"
    ) -> Bool {
        guard !shortcuts.isEmpty else {
            stop(reason: reason)
            return true
        }

        let changedActions = Set(self.shortcuts.keys).union(shortcuts.keys).filter { action in
            self.shortcuts[action]?.shortcut != shortcuts[action]
                || self.interruptibleActions.contains(action) != interruptibleActions.contains(action)
                || self.standaloneModifierActions.contains(action) != standaloneModifierActions.contains(action)
                || self.doubleTapActions.contains(action) != doubleTapActions.contains(action)
        }
        resetShortcutStates(for: changedActions.intersection(self.shortcuts.keys))
        chordDispatchPolicy.clear(actions: changedActions)
        self.shortcuts = shortcuts.reduce(into: [:]) { result, entry in
            result[entry.key] = self.shortcuts[entry.key] ?? ShortcutState(shortcut: entry.value)
            if changedActions.contains(entry.key) {
                result[entry.key] = ShortcutState(shortcut: entry.value)
                advanceRevision(for: entry.key)
            }
        }
        self.monitoredActions = Array(self.shortcuts.keys)
        actionRevisions = actionRevisions.filter { shortcuts[$0.key] != nil }
        publishDispatchValidity()
        self.reservedShortcuts = reservedShortcuts
        ShortcutDiagnostics.notice("monitor owner=\(owner) generation=\(generation) reason=\(reason) shortcuts={\(shortcutSummary)}\(reservedShortcutSummary)")

        self.interruptibleActions = interruptibleActions
        self.standaloneModifierActions = standaloneModifierActions
        self.doubleTapActions = doubleTapActions
        self.onShortcutDown = onShortcutDown
        self.onShortcutUp = onShortcutUp
        self.onShortcutInterrupted = onShortcutInterrupted
        self.onStandaloneModifierChord = onStandaloneModifierChord
        self.onMonitoringReset = onMonitoringReset
        self.onMissedRelease = onMissedRelease

        if eventTap == nil {
            if installEventTap() { sampleModifierBaseline() }
        } else {
            recoverEventTap(reason: reason)
        }
        // Recover from missed tap-disable notifications.
        if recoveryTimer == nil {
            let timer = Timer(timeInterval: Self.recoveryCheckInterval, repeats: true) { [weak self] _ in
                self?.recoverEventTap()
            }
            timer.tolerance = 0.2
            recoveryTimer = timer
            RunLoop.current.add(timer, forMode: .common)
        }
        return eventTap?.isEnabled == true
    }

    func updateStandaloneModifierActions(
        _ actions: Set<ShortcutAction>,
        doubleTapActions: Set<ShortcutAction> = []
    ) {
        let changed = standaloneModifierActions.symmetricDifference(actions)
            .union(self.doubleTapActions.symmetricDifference(doubleTapActions))
        resetShortcutStates(for: changed.intersection(shortcuts.keys))
        chordDispatchPolicy.clear(actions: changed)
        standaloneModifierActions = actions
        self.doubleTapActions = doubleTapActions
    }

    func resetShortcutStates(for actions: Set<ShortcutAction>) {
        let monitoredActions = actions.intersection(shortcuts.keys)
        guard !monitoredActions.isEmpty else { return }
        for action in monitoredActions {
            guard let state = shortcuts[action] else { continue }
            shortcuts[action] = ShortcutState(shortcut: state.shortcut)
            advanceRevision(for: action)
        }
        chordDispatchPolicy.clear(actions: monitoredActions)
        notifyMonitoringReset(monitoredActions)
    }

    private func advanceRevision(for action: ShortcutAction) {
        nextActionRevision &+= 1
        actionRevisions[action] = nextActionRevision
        publishDispatchValidity()
    }

    private func publishDispatchValidity() {
        dispatchValidity.withLock {
            $0 = DispatchSnapshot(generation: generation, revisions: actionRevisions)
        }
    }

    private func notifyMonitoringReset(_ actions: Set<ShortcutAction>) {
        guard !actions.isEmpty, let callback = onMonitoringReset else { return }
        DispatchQueue.main.async { callback(actions) }
    }

    private func observeEnvironment(reason: String) {
        DispatchQueue.main.async { ShortcutDiagnostics.observeEnvironment(reason: reason) }
    }

    func stop(reason: String = "stop") {
        if !shortcuts.isEmpty {
            ShortcutDiagnostics.notice("monitor owner=\(owner) generation=\(generation) result=stopped reason=\(reason) pressed=\(pressedActionSummary)")
        }
        generation &+= 1
        publishDispatchValidity()
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        clearModifierProbe()
        lastRefreshAt = nil
        eventTap?.stop()
        eventTap = nil
        notifyMonitoringReset(Set(shortcuts.keys))

        shortcuts = [:]
        monitoredActions = []
        actionRevisions = [:]
        pressedKeyCodes = []
        suppressedMouseButtons = []
        interruptibleActions = []
        standaloneModifierActions = []
        doubleTapActions = []
        chordDispatchPolicy.clearAll()
        reservedShortcuts = []
        onShortcutDown = nil
        onShortcutUp = nil
        onShortcutInterrupted = nil
        onStandaloneModifierChord = nil
        onMonitoringReset = nil
        onMissedRelease = nil
        publishDispatchValidity()
    }

    private func installEventTap() -> Bool {
        let installedGeneration = generation
        let token = UUID()
        do {
            let candidate = try makeEventTap(Self.eventMask) { [weak self] type, event in
                guard let self, self.generation == installedGeneration, self.tapToken == token else { return false }
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    let reason = type == .tapDisabledByTimeout ? "timeout" : "user-input"
                    self.lastTapIssue = reason
                    ShortcutDiagnostics.warning("tap owner=\(self.owner) generation=\(self.generation) result=disabled reason=\(reason) pressed=\(self.pressedActionSummary)")
                    self.recoverEventTap(reason: reason)
                    return false
                }
                return self.handleCGEvent(type: type, event: event)
            }
            // A valid/enabled tap can still be delivering input. Keep it and all
            // queued actions until its replacement is live on the same tap thread.
            guard candidate.isValid, candidate.isEnabled else {
                candidate.stop()
                throw ShortcutEventTapError.enableFailed
            }
            let previous = eventTap
            eventTap = candidate
            tapToken = token
            previous?.stop()
            clearModifierProbe()
            ShortcutDiagnostics.notice("tap owner=\(owner) generation=\(generation) result=installed enabled=\(eventTap?.isEnabled == true) tapThread=\(ShortcutEventTapThread.shared.isCurrent) mainThread=\(Thread.isMainThread) failedAttempts=\(installFailures)")
            lastInstallFailureLogAt = nil
            return true
        } catch {
            installFailures += 1
            if case ShortcutEventTapError.runLoopSourceFailed = error {
                lastTapIssue = "run-loop-source-failed"
            } else if case ShortcutEventTapError.enableFailed = error {
                lastTapIssue = "enable-failed"
            } else {
                lastTapIssue = "creation-failed"
            }
            let now = ProcessInfo.processInfo.systemUptime
            if lastInstallFailureLogAt.map({ now - $0 >= 60 }) ?? true {
                lastInstallFailureLogAt = now
                ShortcutDiagnostics.error("tap owner=\(owner) generation=\(generation) result=install-failed reason=\(lastTapIssue) attempts=\(installFailures)")
                observeEnvironment(reason: "tap-install-failed")
            }
            return false
        }
    }

    func recoverEventTap(reason: String = "health-check") {
        guard !shortcuts.isEmpty else { return }
        observeEnvironment(reason: reason)
        let inputAllowed = observeInputPolicy()
        guard let eventTap, eventTap.isValid else {
            if self.eventTap != nil {
                lastTapIssue = "invalid"
                ShortcutDiagnostics.warning("tap owner=\(owner) result=invalid reason=\(reason) pressed=\(pressedActionSummary)")
            }
            rebuildEventTap(reason: reason)
            return
        }
        if eventTap.isEnabled {
            checkModifierDelivery(reason: reason, inputAllowed: inputAllowed)
            return
        }
        if reason == "health-check" { lastTapIssue = "disabled-at-health-check" }
        // Enable before checking held keys to avoid missing a release.
        eventTap.enable()
        if inputAllowed {
            // Preserve shortcuts that are still physically held.
            let releasedActions = Set(shortcuts.compactMap { action, state in
                state.isDown && !state.requiresStandaloneRelease && isShortcutPressed(state.shortcut) ? nil : action
            })
            resetShortcutStates(for: releasedActions)
            pressedKeyCodes = pressedKeyCodes.filter(isKeyDown)
            suppressedMouseButtons = Set(shortcuts.values.compactMap { state in
                state.isDown && state.shortcut.kind == .mouseButton ? state.shortcut.keyCode : nil
            })
        }
        if eventTap.isEnabled {
            clearModifierProbe()
            lastInstallFailureLogAt = nil
            ShortcutDiagnostics.notice("tap owner=\(owner) result=re-enabled reason=\(reason)")
        } else {
            lastTapIssue = "re-enable-failed"
            let now = ProcessInfo.processInfo.systemUptime
            if lastInstallFailureLogAt.map({ now - $0 >= 60 }) ?? true {
                lastInstallFailureLogAt = now
                ShortcutDiagnostics.error("tap owner=\(owner) result=re-enable-failed reason=\(reason)")
            }
            // Recreate once; later failures wait for the health check.
            rebuildEventTap(reason: "re-enable-failed.\(reason)")
        }
    }

    private func clearModifierProbe() {
        modifierSample = nil
        pendingModifierGap = false
        pendingRefresh = nil
    }

    private func sampleModifierBaseline() {
        guard shortcuts.values.contains(where: { $0.shortcut.isModifierOnly }),
            allowsInput(), let count = modifierEventCounter() else { return }
        modifierSample = (count, modifierEventCount)
    }

    // A Mach port can report valid/enabled without proving that it delivers
    // flagsChanged. Never infer a stalled tap from elapsed time or idle alone.
    private func checkModifierDelivery(reason: String, inputAllowed: Bool) {
        let resuming = reason == "wake" || reason == "display-wake" || reason == "session-active"
        guard resuming || reason == "health-check" || pendingRefresh != nil else { return }
        guard shortcuts.values.contains(where: { $0.shortcut.isModifierOnly }) else {
            clearModifierProbe()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        // A single wake can send all three notifications. Defer a locked
        // session's request until input is allowed again.
        if resuming, lastRefreshAt.map({ now - $0 >= 2 }) ?? true {
            pendingRefresh = reason
        }
        guard inputAllowed, let count = modifierEventCounter() else {
            modifierSample = nil
            pendingModifierGap = false
            return
        }

        // Check for a missing up even if other modifiers still work. Give a
        // queued release one more health tick, except across a session break.
        var released = Set<ShortcutAction>()
        for action in monitoredActions {
            guard var state = shortcuts[action], state.isDown, state.shortcut.isModifierOnly else { continue }
            let missing = !isShortcutPressed(state.shortcut)
            if missing && (resuming || state.missedReleaseCandidate) {
                released.insert(action)
            } else {
                state.missedReleaseCandidate = missing
                shortcuts[action] = state
            }
        }
        if !released.isEmpty {
            lastTapIssue = "missed-modifier-release"
            ShortcutDiagnostics.warning("tap owner=\(owner) result=missed-modifier-release reason=\(reason)")
            resetShortcutStates(for: released)
        }

        if let sample = modifierSample, count >= sample.session {
            // Compare deltas, not totals: the tap can stall halfway through a
            // sample. Require another health tick with no delivery to exclude
            // in-flight callbacks. A discrepancy never replays a key press.
            let delivered = modifierEventCount - sample.delivered
            if pendingModifierGap && delivered == 0 && reason == "health-check" {
                lastTapIssue = "modifier-delivery-gap"
                pendingRefresh = pendingRefresh ?? "modifier-delivery-gap"
            }
            pendingModifierGap = Int(count - sample.session) > delivered
        } else {
            pendingModifierGap = false
        }
        modifierSample = (count, modifierEventCount)
        guard let refresh = pendingRefresh else { return }
        if let lastRefreshAt, now - lastRefreshAt < 2, reason != "health-check" { return }
        lastRefreshAt = now
        if installEventTap() {
            modifierSample = (count, modifierEventCount)
            modifierRefreshes += 1
            ShortcutDiagnostics.notice("tap owner=\(owner) result=refreshed reason=\(refresh) count=\(modifierRefreshes)")
        }
        // A failed refresh retains the old tap and is retried by the timer.
    }

    private func rebuildEventTap(reason: String) {
        generation &+= 1
        publishDispatchValidity()
        eventTap?.stop()
        eventTap = nil
        resetShortcutStates(for: Set(shortcuts.keys))
        pressedKeyCodes.removeAll()
        suppressedMouseButtons.removeAll()
        ShortcutDiagnostics.notice("tap owner=\(owner) result=rebuilding reason=\(reason)")
        _ = installEventTap()
    }

    private func observeInputPolicy() -> Bool {
        let allowed = allowsInput()
        if lastInputAllowed != allowed {
            lastInputAllowed = allowed
            // Invalidate queued actions even when their keys are already released.
            if !allowed { clearPressedShortcutState() }
            ShortcutDiagnostics.notice("monitor owner=\(owner) inputAllowed=\(allowed)")
        }
        return allowed
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Bool {
        lastEventAt = ProcessInfo.processInfo.systemUptime
        switch type {
        case .keyDown: keyDownCount += 1
        case .keyUp: keyUpCount += 1
        case .flagsChanged: modifierEventCount += 1
        default: mouseEventCount += 1
        }
        guard let eventKind = EventKind(type) else {
            return false
        }

        let inputCode: UInt16
        switch eventKind {
        case .keyDown, .keyUp, .flagsChanged:
            inputCode = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        case .mouseDown, .mouseDragged, .mouseUp:
            inputCode = UInt16(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
        }

        let modifierFlags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let inputAllowed = observeInputPolicy()
        // Defer diagnostic action formatting so ordinary typing allocates nothing.
        if !isAutoRepeat || !inputAllowed,
            let relevantActions = relevantDiagnosticActionSummary(
                eventKind: eventKind,
                inputCode: inputCode,
                modifierFlags: modifierFlags
            )
        {
            if !isAutoRepeat {
                ShortcutDiagnostics.notice("input owner=\(owner) generation=\(generation) event=\(eventKind) code=\(inputCode) flags=0x\(String(modifierFlags.rawValue, radix: 16)) repeat=false timestamp=\(event.timestamp) sourcePID=\(event.getIntegerValueField(.eventSourceUnixProcessID)) actions=\(relevantActions) pressed=\(pressedActionSummary) inputAllowed=\(inputAllowed) capture=\(ShortcutDiagnostics.captureSummary)")
            }
            if !inputAllowed {
                ShortcutDiagnostics.notice("input owner=\(owner) result=ignored reason=session-input-policy actions=\(relevantActions)")
                return false
            }
        }
        guard inputAllowed else {
            return false
        }
        return handleEvent(
            kind: eventKind,
            inputCode: inputCode,
            modifierFlags: modifierFlags,
            // Session timestamps use nanoseconds since boot.
            eventTime: event.timestamp == 0
                ? ProcessInfo.processInfo.systemUptime
                : TimeInterval(event.timestamp) / 1_000_000_000,
            isAutoRepeat: isAutoRepeat
        )
    }

    private func clearPressedShortcutState() {
        if shortcuts.values.contains(where: { $0.isDown }) {
            ShortcutDiagnostics.notice("monitor owner=\(owner) result=release-reset pressed=\(pressedActionSummary)")
        }
        // Clear unresolved presses without firing release actions.
        resetShortcutStates(for: Set(shortcuts.keys))
        pressedKeyCodes.removeAll()
        suppressedMouseButtons.removeAll()
    }

    private func handleEvent(
        kind: EventKind,
        inputCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        eventTime: TimeInterval,
        isAutoRepeat: Bool
    ) -> Bool {
        var shouldSuppress: Bool
        switch kind {
        case .mouseDragged:
            shouldSuppress = suppressedMouseButtons.contains(inputCode)
        case .mouseUp:
            shouldSuppress = suppressedMouseButtons.remove(inputCode) != nil
        case .keyDown, .keyUp, .flagsChanged, .mouseDown:
            shouldSuppress = false
        }

        updatePressedKeyCodes(kind: kind, inputCode: inputCode)
        invalidateStandaloneModifierCandidateForKeyboardEvent(
            kind: kind,
            inputCode: inputCode,
            modifierFlags: modifierFlags
        )

        if kind == .keyDown {
            handleShortcutInterruptions(keyCode: inputCode, eventTime: eventTime)
        }

        for action in monitoredActions {
            guard var state = shortcuts[action] else {
                continue
            }

            var recoveredMissedRelease = false
            if kind == .keyDown, state.shortcut.kind == .key, inputCode == state.shortcut.keyCode {
                let matches = matchesShortcut(state.shortcut, action: action, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags)
                if isAutoRepeat {
                    // Ignore repeats, but suppress held keys after modifier changes.
                    if matches || state.isDown {
                        shouldSuppress = true
                        ignoredRepeats += 1
                        let now = ProcessInfo.processInfo.systemUptime
                        if lastRepeatLogAt.map({ now - $0 >= 5 }) ?? true {
                            lastRepeatLogAt = now
                            ShortcutDiagnostics.notice("input owner=\(owner) action=\(action.storageName) result=ignored reason=autorepeat count=\(ignoredRepeats)")
                        }
                    }
                    continue
                }
                if matches, state.isDown {
                    // A fresh down recovers a missed release.
                    recoveredPresses += 1
                    ShortcutDiagnostics.warning("recovery owner=\(owner) action=\(action.storageName) reason=fresh-down-without-up heldSeconds=\(String(format: "%.3f", eventTime - (state.pressedAt ?? eventTime)))")
                    state = ShortcutState(shortcut: state.shortcut)
                    shortcuts[action] = state
                    recoveredMissedRelease = true
                }
            } else if kind == .mouseDown, state.shortcut.kind == .mouseButton,
                matchesShortcut(state.shortcut, action: action, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags), state.isDown
            {
                // A new mouse-down is a fresh click.
                recoveredPresses += 1
                state = ShortcutState(shortcut: state.shortcut)
                shortcuts[action] = state
                recoveredMissedRelease = true
            } else if kind == .flagsChanged, state.shortcut.isModifierOnly, state.isDown,
                (inputCode == state.shortcut.keyCode
                    || (state.shortcut.keyCode == UInt16.max
                        && Shortcut.modifierKeyIsDown(inputCode, flags: state.modifierFlagsAtPress, requiringDeviceBit: true))),
                matchesShortcut(state.shortcut, action: action, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags),
                Shortcut.modifierKeyIsDown(inputCode, flags: modifierFlags, requiringDeviceBit: false)
            {
                // Recover only keys held in the original chord; adding the opposite-side
                // modifier must not turn an interrupted chord into a fresh shortcut.
                recoveredPresses += 1
                ShortcutDiagnostics.warning("recovery owner=\(owner) action=\(action.storageName) reason=fresh-modifier-down-without-up")
                state = ShortcutState(shortcut: state.shortcut)
                shortcuts[action] = state
                recoveredMissedRelease = true
            }

            // Save modifier mismatches for diagnostics.
            if inputCode == state.shortcut.keyCode,
                (kind == .keyDown && state.shortcut.kind == .key)
                    || (kind == .flagsChanged && state.shortcut.isModifierOnly && !state.isDown)
            {
                let flags = Shortcut.normalizedModifierFlags(modifierFlags, forKeyCode: inputCode)
                if flags != state.shortcut.modifierFlags,
                    !matchesShortcut(state.shortcut, action: action, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags)
                {
                    lastModifierMismatch = "\(action.storageName):actual=0x\(String(flags.rawValue, radix: 16)),expected=0x\(String(state.shortcut.modifierFlags.rawValue, radix: 16))"
                    lastModifierMismatchAt = ProcessInfo.processInfo.systemUptime
                    if ShortcutDiagnostics.shouldTraceKey(code: inputCode, flags: modifierFlags) {
                        ShortcutDiagnostics.notice("input owner=\(owner) action=\(action.storageName) result=ignored reason=modifier-mismatch \(lastModifierMismatch)")
                    }
                }
            }

            if state.shortcut.isModifierOnly {
                handleModifierOnlyShortcut(
                    action: action,
                    state: state,
                    kind: kind,
                    keyCode: inputCode,
                    modifierFlags: modifierFlags,
                    eventTime: eventTime,
                    recoveredMissedRelease: recoveredMissedRelease
                )
                continue
            }

            let transition: ShortcutTransition
            switch state.shortcut.kind {
            case .key:
                transition = transitionForKeyShortcut(
                    state.shortcut,
                    action: action,
                    isDown: state.isDown,
                    kind: kind,
                    keyCode: inputCode,
                    modifierFlags: modifierFlags
                )
            case .mouseButton:
                transition = transitionForMouseShortcut(
                    state.shortcut,
                    action: action,
                    isDown: state.isDown,
                    kind: kind,
                    buttonNumber: inputCode,
                    modifierFlags: modifierFlags
                )
            case .modifierOnly:
                transition = .none
            }

            switch transition {
            case .none:
                if !state.isDown, inputCode == state.shortcut.keyCode,
                    (kind == .keyUp && state.shortcut.kind == .key && ShortcutDiagnostics.shouldTraceKey(code: inputCode, flags: modifierFlags))
                        || (kind == .mouseUp && state.shortcut.kind == .mouseButton)
                {
                    ShortcutDiagnostics.notice("input owner=\(owner) action=\(action.storageName) result=ignored reason=release-without-down")
                }
                break
            case .suppress:
                if kind == .mouseDown {
                    ShortcutDiagnostics.notice("input owner=\(owner) action=\(action.storageName) result=ignored reason=already-held")
                }
                if kind != .flagsChanged {
                    shouldSuppress = true
                }
            case .keyDown:
                state.isDown = true
                state.pressedAt = eventTime
                state.isInterrupted = false
                shortcuts[action] = state
                if state.shortcut.kind == .mouseButton {
                    suppressedMouseButtons.insert(inputCode)
                }
                shouldSuppress = true
                dispatchShortcutDown(for: action, eventTime: eventTime, recoveredMissedRelease: recoveredMissedRelease)
            case .keyUp:
                state.isDown = false
                state.pressedAt = nil
                state.isInterrupted = false
                shortcuts[action] = state
                if kind != .flagsChanged {
                    shouldSuppress = true
                }
                dispatchShortcutUp(for: action, eventTime: eventTime)
            }
        }

        return shouldSuppress
    }

    private enum ShortcutTransition {
        case none
        case suppress
        case keyDown
        case keyUp
    }

    private func transitionForKeyShortcut(
        _ shortcut: Shortcut,
        action: ShortcutAction,
        isDown: Bool,
        kind: EventKind,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> ShortcutTransition {
        switch kind {
        case .keyDown:
            guard matchesShortcut(shortcut, action: action, kind: kind, inputCode: keyCode, modifierFlags: modifierFlags) else {
                return .none
            }

            return isDown ? .suppress : .keyDown
        case .keyUp:
            return isDown && keyCode == shortcut.keyCode ? .keyUp : .none
        case .flagsChanged:
            guard isDown else {
                return .none
            }

            let currentFlags = Shortcut.normalizedModifierFlags(
                modifierFlags,
                forKeyCode: shortcut.keyCode
            )
            return currentFlags.isSuperset(of: shortcut.modifierFlags) ? .suppress : .keyUp
        case .mouseDown, .mouseDragged, .mouseUp:
            return .none
        }
    }

    private func matchesShortcut(
        _ shortcut: Shortcut,
        action: ShortcutAction,
        kind: EventKind,
        inputCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard action == .cancelRecorder || action == .recorderPanelEscape else {
            return matchesInput(shortcut, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags)
        }

        // Ordinary typing should not query physical recording state or scan reservations.
        switch kind {
        case .keyDown:
            guard shortcut.kind == .key, shortcut.keyCode == inputCode else { return false }
        case .mouseDown:
            guard shortcut.kind == .mouseButton, shortcut.keyCode == inputCode else { return false }
        case .flagsChanged:
            guard shortcut.isModifierOnly else { return false }
        case .keyUp, .mouseUp, .mouseDragged:
            return false
        }
        let flags = Shortcut.normalizedModifierFlags(modifierFlags, forKeyCode: shortcut.kind == .key ? inputCode : nil)
        guard flags.isSuperset(of: shortcut.modifierFlags) else { return false }
        // Preserve the existing Force Quit exception.
        if kind == .keyDown, inputCode == UInt16(kVK_Escape),
            modifierFlags.contains([.command, .option]),
            !shortcut.modifierFlags.contains([.command, .option])
        {
            return false
        }
        guard !reservedShortcuts.contains(where: {
            matchesInput($0, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags)
        }) else { return false }

        if matchesInput(shortcut, kind: kind, inputCode: inputCode, modifierFlags: modifierFlags) {
            return true
        }
        guard let recordingShortcut = heldRecordingShortcut(), isShortcutPressed(recordingShortcut) else { return false }

        // Keep the cancel modifiers; ignore only extras from the active physical recording press.
        let recordingModifiers = recordingShortcut.modifierFlags.subtracting(shortcut.modifierFlags)
        return matchesInput(shortcut, kind: kind, inputCode: inputCode,
                            modifierFlags: modifierFlags.subtracting(recordingModifiers))
    }

    private func matchesInput(
        _ shortcut: Shortcut,
        kind: EventKind,
        inputCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        switch kind {
        case .keyDown:
            return shortcut.matchesKeyEvent(keyCode: inputCode, modifierFlags: modifierFlags)
        case .mouseDown:
            return shortcut.matchesMouseEvent(buttonNumber: inputCode, modifierFlags: modifierFlags)
        case .flagsChanged:
            return shortcut.matchesModifierEvent(keyCode: inputCode, modifierFlags: modifierFlags)
        case .keyUp, .mouseUp, .mouseDragged:
            return false
        }
    }

    private func transitionForMouseShortcut(
        _ shortcut: Shortcut,
        action: ShortcutAction,
        isDown: Bool,
        kind: EventKind,
        buttonNumber: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> ShortcutTransition {
        switch kind {
        case .mouseDown:
            guard matchesShortcut(shortcut, action: action, kind: kind, inputCode: buttonNumber, modifierFlags: modifierFlags) else {
                return .none
            }

            return isDown ? .suppress : .keyDown
        case .mouseUp:
            return isDown && buttonNumber == shortcut.keyCode ? .keyUp : .none
        case .flagsChanged:
            guard isDown else {
                return .none
            }

            let currentFlags = Shortcut.normalizedModifierFlags(modifierFlags, forKeyCode: nil)
            return currentFlags.isSuperset(of: shortcut.modifierFlags) ? .suppress : .keyUp
        case .keyDown, .keyUp, .mouseDragged:
            return .none
        }
    }

    private func handleModifierOnlyShortcut(
        action: ShortcutAction,
        state: ShortcutState,
        kind: EventKind,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        eventTime: TimeInterval,
        recoveredMissedRelease: Bool
    ) {
        var state = state

        guard kind == .flagsChanged else {
            return
        }

        if state.isDown {
            if state.shortcut.shouldReleaseModifierEvent(keyCode: keyCode, modifierFlags: modifierFlags) {
                let shouldTrigger =
                    state.requiresStandaloneRelease
                    && !state.isInterrupted
                let shouldDispatchUp = !state.requiresStandaloneRelease
                let pressedAt = state.pressedAt
                let recoveredPress = state.recoveredMissedRelease
                state.isDown = false
                state.pressedAt = nil
                state.isInterrupted = false
                state.requiresStandaloneRelease = false
                state.missedReleaseCandidate = false
                state.recoveredMissedRelease = false
                shortcuts[action] = state
                if shouldTrigger, let pressedAt {
                    chordDispatchPolicy.recordRelease(
                        for: action,
                        at: eventTime,
                        isDoubleTapAction: doubleTapActions.contains(action)
                    )
                    dispatchShortcutDown(for: action, eventTime: pressedAt, recoveredMissedRelease: recoveredPress)
                    dispatchShortcutUp(for: action, eventTime: eventTime)
                } else if shouldDispatchUp {
                    dispatchShortcutUp(for: action, eventTime: eventTime)
                } else {
                    ignoredModifierChords += 1
                    ShortcutDiagnostics.notice("input owner=\(owner) action=\(action.storageName) result=ignored reason=standalone-modifier-chord")
                }
            }

            return
        }

        if matchesShortcut(state.shortcut, action: action, kind: kind, inputCode: keyCode, modifierFlags: modifierFlags) {
            state.isDown = true
            state.pressedAt = eventTime
            state.recoveredMissedRelease = recoveredMissedRelease
            state.modifierFlagsAtPress = modifierFlags
            state.requiresStandaloneRelease = standaloneModifierActions.contains(action)
            if state.requiresStandaloneRelease {
                // Drop keys that are no longer held.
                pressedKeyCodes = pressedKeyCodes.filter(isKeyDown)
            }
            state.isInterrupted = state.requiresStandaloneRelease && !pressedKeyCodes.isEmpty
            shortcuts[action] = state
            if !state.requiresStandaloneRelease {
                dispatchShortcutDown(for: action, eventTime: eventTime, recoveredMissedRelease: recoveredMissedRelease)
            }
        }
    }

    private func updatePressedKeyCodes(kind: EventKind, inputCode: UInt16) {
        switch kind {
        case .keyDown:
            pressedKeyCodes.insert(inputCode)
        case .keyUp:
            pressedKeyCodes.remove(inputCode)
        case .flagsChanged, .mouseDown, .mouseDragged, .mouseUp:
            break
        }
    }

    private func invalidateStandaloneModifierCandidateForKeyboardEvent(
        kind: EventKind,
        inputCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        guard kind == .keyDown || kind == .keyUp || kind == .flagsChanged else {
            return
        }

        for action in monitoredActions {
            guard var state = shortcuts[action],
                state.isDown,
                state.requiresStandaloneRelease,
                !state.isInterrupted
            else {
                continue
            }

            let isReleaseEvent = kind == .flagsChanged
                && state.shortcut.shouldReleaseModifierEvent(
                    keyCode: inputCode,
                    modifierFlags: modifierFlags
                )
            if !isReleaseEvent {
                state.isInterrupted = true
                shortcuts[action] = state
            }
        }
    }

    private func handleShortcutInterruptions(keyCode: UInt16, eventTime: TimeInterval) {
        guard !Shortcut.isModifierKeyCode(keyCode) else {
            return
        }

        for action in standaloneModifierActions {
            guard shortcuts[action]?.shortcut.isModifierOnly == true else { continue }
            guard let callback = onStandaloneModifierChord else { continue }
            guard chordDispatchPolicy.shouldDispatchChordInterruption(
                for: action,
                at: eventTime,
                doubleTapThreshold: RecordingShortcutModeHandler.doubleTapThreshold,
                isDoubleTapAction: doubleTapActions.contains(action),
                hasPendingDoubleTap: hasPendingDoubleTap(action, eventTime)
            ) else { continue }
            let validity = dispatchValidity
            let queuedGeneration = generation
            let queuedRevision = actionRevisions[action]
            DispatchQueue.main.async {
                // Keep cancellation ordered with shortcut actions.
                Task { @MainActor in
                    guard validity.withLock({ $0.generation == queuedGeneration && $0.revisions[action] == queuedRevision }) else { return }
                    callback(action)
                }
            }
        }

        for action in interruptibleActions {
            guard var state = shortcuts[action],
                state.isDown,
                !state.isInterrupted,
                let pressedAt = state.pressedAt,
                eventTime - pressedAt <= Self.shortcutInterruptionWindow,
                state.shortcut.isInterruptedByAdditionalKeyDown(keyCode: keyCode)
            else {
                continue
            }

            state.isInterrupted = true
            shortcuts[action] = state
            dispatchShortcutInterrupted(for: action, eventTime: pressedAt)
        }
    }

    private func dispatchShortcutDown(for action: ShortcutAction, eventTime: TimeInterval, recoveredMissedRelease: Bool = false) {
        dispatch(onShortcutDown, action: action, eventTime: eventTime, transition: "down", recoveredMissedRelease: recoveredMissedRelease)
    }

    private func dispatchShortcutUp(for action: ShortcutAction, eventTime: TimeInterval) {
        dispatch(onShortcutUp, action: action, eventTime: eventTime, transition: "up")
    }

    private func dispatchShortcutInterrupted(for action: ShortcutAction, eventTime: TimeInterval) {
        dispatch(onShortcutInterrupted, action: action, eventTime: eventTime, transition: "interrupted")
    }

    private func dispatch(
        _ callback: ShortcutCallback?,
        action: ShortcutAction,
        eventTime: TimeInterval,
        transition: String,
        recoveredMissedRelease: Bool = false
    ) {
        let queuedGeneration = generation
        let queuedRevision = actionRevisions[action]
        let queuedAt = ProcessInfo.processInfo.systemUptime
        let validity = dispatchValidity
        let owner = owner
        let allowsDispatch = allowsDispatch
        let onMissedRelease = onMissedRelease
        lastMatchAt = queuedAt
        ShortcutDiagnostics.notice("match owner=\(owner) generation=\(generation) action=\(action.storageName) transition=\(transition) eventTime=\(String(format: "%.6f", eventTime)) recoveredMissedRelease=\(recoveredMissedRelease)")
        DispatchQueue.main.async {
            Task { @MainActor in
                guard validity.withLock({ $0.generation == queuedGeneration && $0.revisions[action] == queuedRevision }) else {
                    ShortcutDiagnostics.notice("dispatch owner=\(owner) action=\(action.storageName) transition=\(transition) result=dropped reason=monitor-restarted queuedGeneration=\(queuedGeneration)")
                    return
                }
                guard allowsDispatch() else {
                    ShortcutDiagnostics.notice("dispatch owner=\(owner) action=\(action.storageName) transition=\(transition) result=dropped reason=live-session-input-policy")
                    if transition == "up" {
                        onMissedRelease?(action)
                    }
                    return
                }
                let delay = ProcessInfo.processInfo.systemUptime - queuedAt
                if delay >= 0.5 {
                    ShortcutDiagnostics.warning("dispatch owner=\(owner) action=\(action.storageName) result=delayed seconds=\(String(format: "%.3f", delay))")
                }
                // Reset the gesture before delivering the recovered press.
                if recoveredMissedRelease { onMissedRelease?(action) }
                await callback?(action, eventTime)
            }
        }
    }

    private func relevantDiagnosticActionSummary(
        eventKind: EventKind,
        inputCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> String? {
        var firstName: String?
        var multipleNames: [String]?
        for (action, state) in shortcuts {
            let isRelevant: Bool
            switch state.shortcut.kind {
            case .key:
                isRelevant = (eventKind == .keyDown || eventKind == .keyUp)
                    && state.shortcut.keyCode == inputCode
                    && (state.isDown || ShortcutDiagnostics.shouldTraceKey(code: inputCode, flags: modifierFlags))
            case .mouseButton:
                isRelevant = (eventKind == .mouseDown || eventKind == .mouseUp)
                    && state.shortcut.keyCode == inputCode
            case .modifierOnly:
                isRelevant = eventKind == .flagsChanged
                    && (state.shortcut.keyCode == inputCode || state.shortcut.keyCode == UInt16.max)
            }
            guard isRelevant else { continue }
            let name = action.storageName
            if var names = multipleNames {
                names.append(name)
                multipleNames = names
            } else if let existing = firstName {
                multipleNames = [existing, name]
            } else {
                firstName = name
            }
        }
        if let multipleNames {
            return multipleNames.sorted().joined(separator: ",")
        }
        return firstName
    }

    private var shortcutSummary: String {
        shortcuts.map { "\($0.key.storageName):\($0.value.shortcut.diagnosticDescription)" }.sorted().joined(separator: ";")
    }

    private var reservedShortcutSummary: String {
        guard !reservedShortcuts.isEmpty else { return "" }
        return " reserved={\(reservedShortcuts.map(\.diagnosticDescription).sorted().joined(separator: ";"))}"
    }

    private var pressedActionSummary: String {
        let actions = shortcuts.filter { $0.value.isDown }.keys.map(\.storageName).sorted()
        return actions.isEmpty ? "none" : actions.joined(separator: ",")
    }

    var diagnosticSummary: String {
        let now = ProcessInfo.processInfo.systemUptime
        func age(_ time: TimeInterval?) -> String {
            time.map { String(format: "%.1f", max(0, now - $0)) } ?? "never"
        }
        let pressedSnapshots = shortcuts.filter { $0.value.isDown }.map { action, state in
            let sessionDown = state.shortcut.kind == .key ? isKeyDown(state.shortcut.keyCode) : state.shortcut.isCurrentlyPressed
            return "\(action.storageName):sessionDown=\(sessionDown)"
        }.sorted().joined(separator: ";")
        return "generation=\(generation) valid=\(eventTap?.isValid == true) enabled=\(eventTap?.isEnabled == true) recoveryTimerActive=\(recoveryTimer != nil) modifierRefreshes=\(modifierRefreshes) pendingRefresh=\(pendingRefresh ?? "none") lastIssue=\(lastTapIssue) installFailures=\(installFailures) recoveredPresses=\(recoveredPresses) ignoredRepeats=\(ignoredRepeats) ignoredModifierChords=\(ignoredModifierChords) events={down:\(keyDownCount),up:\(keyUpCount),modifiers:\(modifierEventCount),mouse:\(mouseEventCount)} lastEventAge=\(age(lastEventAt)) lastMatchAge=\(age(lastMatchAt)) lastModifierMismatch={\(lastModifierMismatch)} mismatchAge=\(age(lastModifierMismatchAt)) pressed=\(pressedActionSummary) pressedSnapshots={\(pressedSnapshots)} shortcuts={\(shortcutSummary)}"
    }

    private static let eventMask: CGEventMask = [
        CGEventType.keyDown,
        CGEventType.keyUp,
        CGEventType.flagsChanged,
        CGEventType.otherMouseDown,
        CGEventType.otherMouseDragged,
        CGEventType.otherMouseUp,
    ].reduce(CGEventMask(0)) { mask, type in
        mask | (CGEventMask(1) << Int(type.rawValue))
    }
}

private extension ShortcutMonitorWorker.EventKind {
    init?(_ type: CGEventType) {
        switch type {
        case .keyDown:
            self = .keyDown
        case .keyUp:
            self = .keyUp
        case .flagsChanged:
            self = .flagsChanged
        case .otherMouseDown:
            self = .mouseDown
        case .otherMouseDragged:
            self = .mouseDragged
        case .otherMouseUp:
            self = .mouseUp
        default:
            return nil
        }
    }
}
