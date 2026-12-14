import Foundation

struct RecorderPanelShortcutRegistration: Equatable, Sendable {
    let shortcuts: [ShortcutAction: Shortcut]
    let reservedShortcuts: Set<Shortcut>
}

struct RecorderPanelRegistrationCache: Sendable {
    private(set) var lastRegistered: RecorderPanelShortcutRegistration?

    func needsRegistration(for candidate: RecorderPanelShortcutRegistration) -> Bool {
        lastRegistered != candidate
    }

    mutating func recordRegistered(_ registration: RecorderPanelShortcutRegistration?) {
        lastRegistered = registration
    }

    mutating func clear() {
        lastRegistered = nil
    }
}

/// Filters standalone modifier chord interruptions so ordinary typing does not wake MainActor.
struct StandaloneModifierChordDispatchPolicy: Sendable {
    private var inFlightReleaseTimes: [ShortcutAction: TimeInterval] = [:]

    mutating func recordRelease(
        for action: ShortcutAction,
        at eventTime: TimeInterval,
        isDoubleTapAction: Bool
    ) {
        guard isDoubleTapAction else {
            inFlightReleaseTimes.removeValue(forKey: action)
            return
        }
        inFlightReleaseTimes[action] = eventTime
    }

    mutating func shouldDispatchChordInterruption(
        for action: ShortcutAction,
        at eventTime: TimeInterval,
        doubleTapThreshold: TimeInterval,
        isDoubleTapAction: Bool,
        hasPendingDoubleTap: Bool
    ) -> Bool {
        // Cover the window before MainActor records the first tap release.
        if let inFlightTime = inFlightReleaseTimes.removeValue(forKey: action) {
            let elapsed = eventTime - inFlightTime
            if isDoubleTapAction && elapsed >= 0 && elapsed <= doubleTapThreshold {
                return true
            }
        }
        return isDoubleTapAction && hasPendingDoubleTap
    }

    mutating func clear(actions: Set<ShortcutAction>) {
        for action in actions {
            inFlightReleaseTimes.removeValue(forKey: action)
        }
    }

    mutating func clearAll() {
        inFlightReleaseTimes.removeAll()
    }
}
