import Foundation
import os

// Minimal stubs isolating ShortcutStore and ShortcutHotpathSupport from AppKit/UI dependencies.
enum ShortcutAction: Hashable, Sendable {
    case primaryRecording
    case secondaryRecording
    case cancelRecorder
    case recorderPanelEscape
    case recorderPanelReturn

    var isStored: Bool {
        switch self {
        case .recorderPanelEscape, .recorderPanelReturn:
            return false
        default:
            return true
        }
    }

    var storageName: String {
        switch self {
        case .primaryRecording: return "primaryRecording"
        case .secondaryRecording: return "secondaryRecording"
        case .cancelRecorder: return "cancelRecorder"
        case .recorderPanelEscape: return "recorderPanelEscape"
        case .recorderPanelReturn: return "recorderPanelReturn"
        }
    }

    var userDefaultsKey: String {
        "Shortcut_\(storageName)"
    }
}

struct Shortcut: Codable, Equatable, Hashable, Sendable {
    let kind: String
    let keyCode: UInt16
    let modifiers: UInt

    var diagnosticDescription: String {
        "kind=\(kind),code=\(keyCode),modifiers=\(modifiers)"
    }
}

struct ShortcutValidationError {
    let diagnosticReason: String
}

enum ShortcutValidator {
    static func validationError(for shortcut: Shortcut, action: ShortcutAction) -> ShortcutValidationError? {
        nil
    }
}

enum ShortcutMigration {
    static func removeLegacyCustomRecordingShortcut(for action: ShortcutAction) {}
    static func removeLegacyKeyboardShortcut(for action: ShortcutAction) {}
}

enum ShortcutDiagnostics {
    static func storageError(action: ShortcutAction, operation: String) {}
    static func notice(_ message: String) {}
}

@main
struct ShortcutHotpathTests {
    static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL \(message)")
            exit(1)
        }
    }

    static func testRecorderPanelRegistrationDiffSkip() {
        let escape = Shortcut(kind: "key", keyCode: 53, modifiers: 0)
        let enter = Shortcut(kind: "key", keyCode: 36, modifiers: 0)
        let cmdA = Shortcut(kind: "key", keyCode: 0, modifiers: 1)
        let cmdB = Shortcut(kind: "key", keyCode: 11, modifiers: 1)

        var cache = RecorderPanelRegistrationCache()
        let first = RecorderPanelShortcutRegistration(
            shortcuts: [.recorderPanelEscape: escape],
            reservedShortcuts: Set([cmdA, cmdB])
        )
        require(cache.needsRegistration(for: first), "initial registration should be required")
        cache.recordRegistered(first)

        // Reserved shortcut set equality must ignore source array order.
        let sameWithReorderedReserved = RecorderPanelShortcutRegistration(
            shortcuts: [.recorderPanelEscape: escape],
            reservedShortcuts: Set([cmdB, cmdA])
        )
        require(!cache.needsRegistration(for: sameWithReorderedReserved), "identical registration should be skipped")

        let withReturn = RecorderPanelShortcutRegistration(
            shortcuts: [.recorderPanelEscape: escape, .recorderPanelReturn: enter],
            reservedShortcuts: Set([cmdA, cmdB])
        )
        require(cache.needsRegistration(for: withReturn), "adding return binding must trigger re-registration")
        cache.recordRegistered(withReturn)

        let reservedChanged = RecorderPanelShortcutRegistration(
            shortcuts: [.recorderPanelEscape: escape, .recorderPanelReturn: enter],
            reservedShortcuts: Set([cmdA])
        )
        require(cache.needsRegistration(for: reservedChanged), "reserved shortcut change must trigger re-registration")

        cache.recordRegistered(nil)
        require(cache.needsRegistration(for: withReturn), "failed start must not suppress subsequent registration")

        cache.recordRegistered(withReturn)
        cache.clear()
        require(cache.needsRegistration(for: withReturn), "panel hide clear must require registration on next show")
        print("PASS recorder panel registration diff-skip")
    }

    static func testShortcutStoreCacheConsistency() throws {
        let suiteName = "com.voiceink.tests.shortcut-store-cache.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            require(false, "failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let decodeCount = OSAllocatedUnfairLock(initialState: 0)
        let cache = ShortcutStoreCache(
            defaults: defaults,
            notificationCenter: center,
            decode: { data in
                decodeCount.withLock { $0 += 1 }
                return try JSONDecoder().decode(Shortcut.self, from: data)
            }
        )

        let primary = Shortcut(kind: "modifierOnly", keyCode: 54, modifiers: 0x100000)
        let secondary = Shortcut(kind: "key", keyCode: 49, modifiers: 0x80000)
        defaults.set(try JSONEncoder().encode(primary), forKey: ShortcutAction.primaryRecording.userDefaultsKey)
        defaults.set(try JSONEncoder().encode(secondary), forKey: ShortcutAction.secondaryRecording.userDefaultsKey)

        let entry1 = cache.entry(for: .primaryRecording) {}
        require(entry1.rawShortcut == primary && !entry1.isCleared, "first read should load primary shortcut")
        require(decodeCount.withLock { $0 } == 1, "first read should decode once")

        let entry2 = cache.entry(for: .primaryRecording) {}
        require(entry2.rawShortcut == primary, "second read should return cached value")
        require(decodeCount.withLock { $0 } == 1, "second read should hit memory cache without decoding")

        // Unset action should also cache nil to avoid repeated UserDefaults misses.
        let unset1 = cache.entry(for: .cancelRecorder) {}
        let unset2 = cache.entry(for: .cancelRecorder) {}
        require(unset1.rawShortcut == nil && unset2.rawShortcut == nil, "unset action should stay nil")

        // Targeted invalidation on write refreshes only the updated action.
        _ = cache.entry(for: .secondaryRecording) {}
        require(decodeCount.withLock { $0 } == 2, "secondary read should decode once")

        let updatedPrimary = Shortcut(kind: "key", keyCode: 12, modifiers: 0x100000)
        defaults.set(try JSONEncoder().encode(updatedPrimary), forKey: ShortcutAction.primaryRecording.userDefaultsKey)
        defaults.set(true, forKey: ShortcutStoreCache.clearedUserDefaultsKey(for: .primaryRecording))
        cache.invalidate(for: .primaryRecording)

        let afterInvalidatePrimary = cache.entry(for: .primaryRecording) {}
        require(afterInvalidatePrimary.rawShortcut == updatedPrimary && afterInvalidatePrimary.isCleared,
                "invalidated action must reflect updated shortcut and cleared flag")
        require(decodeCount.withLock { $0 } == 3, "invalidated action should re-decode once")

        _ = cache.entry(for: .secondaryRecording) {}
        require(decodeCount.withLock { $0 } == 3, "other actions should stay cached on targeted invalidation")

        // External UserDefaults.didChangeNotification must invalidate all cached entries.
        let externalSecondary = Shortcut(kind: "key", keyCode: 15, modifiers: 0x40000)
        defaults.set(try JSONEncoder().encode(externalSecondary), forKey: ShortcutAction.secondaryRecording.userDefaultsKey)
        center.post(name: UserDefaults.didChangeNotification, object: defaults)

        let afterExternal = cache.entry(for: .secondaryRecording) {}
        require(afterExternal.rawShortcut == externalSecondary,
                "external defaults notification must invalidate cached entries")
        require(decodeCount.withLock { $0 } == 4, "external invalidation should trigger fresh decode")

        // Decode failures should notify once and cache nil until invalidated.
        var decodeErrors = 0
        defaults.set(Data("not-json".utf8), forKey: ShortcutAction.cancelRecorder.userDefaultsKey)
        cache.invalidate(for: .cancelRecorder)
        let broken1 = cache.entry(for: .cancelRecorder) { decodeErrors += 1 }
        let broken2 = cache.entry(for: .cancelRecorder) { decodeErrors += 1 }
        require(broken1.rawShortcut == nil && broken2.rawShortcut == nil && decodeErrors == 1,
                "corrupted entry should report decode error once while cached")
        print("PASS shortcut store cache consistency")
    }

    static func testDoubleTapWaitCondition() {
        var policy = StandaloneModifierChordDispatchPolicy()
        let threshold: TimeInterval = 0.7

        // Toggle mode must never dispatch chord cancellation during ordinary typing.
        policy.recordRelease(for: .primaryRecording, at: 10.0, isDoubleTapAction: false)
        require(
            !policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 10.1,
                doubleTapThreshold: threshold,
                isDoubleTapAction: false,
                hasPendingDoubleTap: false
            ),
            "toggle mode should not dispatch chord interruption"
        )

        // Double tap mode when idle must not dispatch during ordinary typing.
        require(
            !policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 20.0,
                doubleTapThreshold: threshold,
                isDoubleTapAction: true,
                hasPendingDoubleTap: false
            ),
            "idle double tap mode should not dispatch chord interruption"
        )

        // Immediately after first tap release, in-flight window must dispatch once even before MainActor updates.
        policy.recordRelease(for: .primaryRecording, at: 30.0, isDoubleTapAction: true)
        require(
            policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 30.15,
                doubleTapThreshold: threshold,
                isDoubleTapAction: true,
                hasPendingDoubleTap: false
            ),
            "in-flight first tap release should dispatch once"
        )
        require(
            !policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 30.20,
                doubleTapThreshold: threshold,
                isDoubleTapAction: true,
                hasPendingDoubleTap: false
            ),
            "subsequent typing after in-flight consumption should not dispatch"
        )

        // Active pending double tap on MainActor must dispatch.
        require(
            policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 30.30,
                doubleTapThreshold: threshold,
                isDoubleTapAction: true,
                hasPendingDoubleTap: true
            ),
            "pending double tap must dispatch chord interruption"
        )

        // Expired in-flight release beyond threshold must not dispatch.
        policy.recordRelease(for: .primaryRecording, at: 40.0, isDoubleTapAction: true)
        require(
            !policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 40.8,
                doubleTapThreshold: threshold,
                isDoubleTapAction: true,
                hasPendingDoubleTap: false
            ),
            "expired in-flight release should not dispatch"
        )

        // Clear on reset/mode change drops in-flight tracking.
        policy.recordRelease(for: .primaryRecording, at: 50.0, isDoubleTapAction: true)
        policy.clear(actions: [.primaryRecording])
        require(
            !policy.shouldDispatchChordInterruption(
                for: .primaryRecording,
                at: 50.1,
                doubleTapThreshold: threshold,
                isDoubleTapAction: true,
                hasPendingDoubleTap: false
            ),
            "cleared action should not dispatch"
        )
        print("PASS double-tap chord dispatch policy")
    }

    static func main() throws {
        testRecorderPanelRegistrationDiffSkip()
        try testShortcutStoreCacheConsistency()
        testDoubleTapWaitCondition()
    }
}
