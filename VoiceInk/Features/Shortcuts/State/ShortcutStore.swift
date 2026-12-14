import Foundation
import os

final class ShortcutStoreCache: @unchecked Sendable {
    struct CachedEntry: Sendable {
        var rawShortcut: Shortcut?
        var isCleared: Bool
    }

    private struct State: Sendable {
        var entries: [ShortcutAction: CachedEntry] = [:]
        var generation: UInt64 = 0
    }

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let decode: @Sendable (Data) throws -> Shortcut
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var defaultsObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        decode: @escaping @Sendable (Data) throws -> Shortcut = { try JSONDecoder().decode(Shortcut.self, from: $0) }
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.decode = decode
        // External writes (migrations, `defaults write`, tests) bypass ShortcutStore setters.
        defaultsObserver = notificationCenter.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateAll()
        }
    }

    deinit {
        if let defaultsObserver {
            notificationCenter.removeObserver(defaultsObserver)
        }
    }

    func entry(for action: ShortcutAction, onDecodeError: () -> Void) -> CachedEntry {
        let lookup = state.withLock { state -> (entry: CachedEntry?, generation: UInt64) in
            (state.entries[action], state.generation)
        }
        if let cached = lookup.entry {
            return cached
        }

        let isCleared = defaults.bool(forKey: Self.clearedUserDefaultsKey(for: action))
        let rawShortcut: Shortcut?
        if let data = defaults.data(forKey: action.userDefaultsKey) {
            do {
                rawShortcut = try decode(data)
            } catch {
                onDecodeError()
                rawShortcut = nil
            }
        } else {
            rawShortcut = nil
        }

        let loaded = CachedEntry(rawShortcut: rawShortcut, isCleared: isCleared)
        state.withLock { state in
            // Avoid caching a stale read if an invalidation raced with decoding.
            guard state.generation == lookup.generation else { return }
            state.entries[action] = loaded
        }
        return loaded
    }

    func invalidate(for action: ShortcutAction) {
        state.withLock { state in
            state.entries.removeValue(forKey: action)
            state.generation &+= 1
        }
    }

    func invalidateAll() {
        state.withLock { state in
            state.entries.removeAll(keepingCapacity: true)
            state.generation &+= 1
        }
    }

    static func clearedUserDefaultsKey(for action: ShortcutAction) -> String {
        "\(action.userDefaultsKey)_cleared"
    }
}

enum ShortcutStore {
    static let shortcutDidChange = Notification.Name("ShortcutStoreShortcutDidChange")
    private static let cache = ShortcutStoreCache()

    static func rawShortcut(for action: ShortcutAction) -> Shortcut? {
        cache.entry(for: action) {
            ShortcutDiagnostics.storageError(action: action, operation: "decode")
        }.rawShortcut
    }

    static func shortcut(for action: ShortcutAction) -> Shortcut? {
        guard action.isStored else {
            return nil
        }

        let entry = cache.entry(for: action) {
            ShortcutDiagnostics.storageError(action: action, operation: "decode")
        }
        guard !entry.isCleared else {
            return nil
        }

        return entry.rawShortcut
    }

    static func setShortcut(_ shortcut: Shortcut?, for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        if let shortcut, let error = ShortcutValidator.validationError(for: shortcut, action: action) {
            ShortcutDiagnostics.notice("store action=\(action.storageName) result=rejected reason=\(error.diagnosticReason) shortcut={\(shortcut.diagnosticDescription)}")
            return
        }

        if let shortcut,
            let data = try? JSONEncoder().encode(shortcut)
        {
            UserDefaults.standard.set(data, forKey: action.userDefaultsKey)
            UserDefaults.standard.removeObject(forKey: clearedUserDefaultsKey(for: action))
            ShortcutMigration.removeLegacyCustomRecordingShortcut(for: action)
            ShortcutMigration.removeLegacyKeyboardShortcut(for: action)
            ShortcutDiagnostics.notice("store action=\(action.storageName) result=saved shortcut={\(shortcut.diagnosticDescription)}")
        } else {
            if shortcut != nil {
                ShortcutDiagnostics.storageError(action: action, operation: "encode")
            }
            UserDefaults.standard.removeObject(forKey: action.userDefaultsKey)
            UserDefaults.standard.set(true, forKey: clearedUserDefaultsKey(for: action))
            ShortcutMigration.removeLegacyCustomRecordingShortcut(for: action)
            ShortcutMigration.removeLegacyKeyboardShortcut(for: action)
            ShortcutDiagnostics.notice("store action=\(action.storageName) result=cleared")
        }

        cache.invalidate(for: action)
        NotificationCenter.default.post(
            name: shortcutDidChange,
            object: action
        )
    }

    static func seedShortcut(
        _ shortcut: Shortcut,
        for action: ShortcutAction,
        replacingCleared: Bool = false
    ) {
        guard action.isStored,
            rawShortcut(for: action) == nil,
            replacingCleared || !isShortcutCleared(for: action)
        else {
            return
        }

        setShortcut(shortcut, for: action)
    }

    static func removeShortcutStorage(for action: ShortcutAction) {
        guard action.isStored else {
            return
        }

        UserDefaults.standard.removeObject(forKey: action.userDefaultsKey)
        UserDefaults.standard.removeObject(forKey: clearedUserDefaultsKey(for: action))
        ShortcutMigration.removeLegacyCustomRecordingShortcut(for: action)
        ShortcutMigration.removeLegacyKeyboardShortcut(for: action)
        ShortcutDiagnostics.notice("store action=\(action.storageName) result=removed")
        cache.invalidate(for: action)
        NotificationCenter.default.post(
            name: shortcutDidChange,
            object: action
        )
    }

    static func shortcuts(for actions: [ShortcutAction]) -> [ShortcutAction: Shortcut] {
        actions.reduce(into: [:]) { result, action in
            if let shortcut = shortcut(for: action) {
                result[action] = shortcut
            }
        }
    }

    static func isShortcutCleared(for action: ShortcutAction) -> Bool {
        cache.entry(for: action) {
            ShortcutDiagnostics.storageError(action: action, operation: "decode")
        }.isCleared
    }

    private static func clearedUserDefaultsKey(for action: ShortcutAction) -> String {
        ShortcutStoreCache.clearedUserDefaultsKey(for: action)
    }
}
