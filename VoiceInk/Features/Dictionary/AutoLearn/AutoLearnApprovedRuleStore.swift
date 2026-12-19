import Foundation

@MainActor
final class AutoLearnApprovedRuleStore {
    static let shared = AutoLearnApprovedRuleStore()

    struct Rule: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let source: String
        let destination: String
    }

    private struct Edit: Codable, Equatable {
        let before: Rule?
        let after: Rule
    }

    private struct State: Codable {
        var rules: [Rule] = []
        var edits: [Edit] = []
    }

    private struct LegacyScope: Decodable {
        let bundleID: String
        let name: String
    }

    private struct StoredRule: Decodable {
        let id: UUID
        let scope: LegacyScope?
        let source: String
        let destination: String

        var globalRule: Rule {
            Rule(id: id, source: source, destination: destination)
        }
    }

    private struct StoredEdit: Decodable {
        let before: StoredRule?
        let after: StoredRule
    }

    private struct StoredState: Decodable {
        let rules: [StoredRule]
        let edits: [StoredEdit]
    }

    enum StoreError: LocalizedError {
        case incompatibleData, invalidRule
        var errorDescription: String? {
            switch self {
            case .incompatibleData: return "保存した学習ルールを確認できません。従来の辞書と元の文は変更していません。"
            case .invalidRule: return "この訂正は学習置換ルールとして登録できません。"
            }
        }
    }

    private let url: URL
    private let legacyScopedURL: URL?
    private let fileManager: FileManager
    private var cache: State?
    private static let maximumRules = 300
    private static let maximumEdits = 50

    init(fileURL: URL? = nil, legacyScopedFileURL: URL? = nil, fileManager: FileManager = .default) {
        self.url = fileURL ?? AppDirectories.data.appendingPathComponent("auto-learn-approved-rules-v1.json")
        if let legacyScopedFileURL {
            self.legacyScopedURL = legacyScopedFileURL
        } else if fileURL == nil {
            self.legacyScopedURL = AppDirectories.data.appendingPathComponent("auto-learn-scoped-rules-v1.json")
        } else {
            self.legacyScopedURL = nil
        }
        self.fileManager = fileManager
    }

    func list() throws -> [Rule] { try load().rules }
    func canUndo() throws -> Bool { try !load().edits.isEmpty }

    /// No effect until an identified proposal is explicitly approved.
    @discardableResult
    func approve(source: String, destination: String) throws -> Bool {
        let source = Self.term(source)
        let destination = Self.term(destination)
        guard Self.validTerms(source: source, destination: destination)
        else { throw StoreError.invalidRule }
        var state = try load()
        let oldIndex = state.rules.firstIndex {
            Self.key($0.source) == Self.key(source)
        }
        let previous = oldIndex.map { state.rules[$0] }
        if previous?.destination == destination { return false }
        let approved = Rule(id: UUID(), source: source, destination: destination)
        if let oldIndex { state.rules[oldIndex] = approved }
        else {
            guard state.rules.count < Self.maximumRules else { throw StoreError.invalidRule }
            state.rules.append(approved)
        }
        guard !Self.makesCycle(approved, in: state.rules) else { throw StoreError.invalidRule }
        state.edits.append(Edit(before: previous, after: approved))
        if state.edits.count > Self.maximumEdits { state.edits.removeFirst() }
        try save(state)
        return true
    }

    /// Restores only the exact latest accepted rule, and never a newer manual change.
    @discardableResult
    func undoLatest() throws -> Rule? {
        var state = try load()
        guard let edit = state.edits.last,
            let index = state.rules.firstIndex(where: { $0.id == edit.after.id && $0 == edit.after })
        else { return nil }
        if let previous = edit.before { state.rules[index] = previous }
        else { state.rules.remove(at: index) }
        state.edits.removeLast()
        try save(state)
        return edit.after
    }

    /// Longest-first matching against the *original* text; never cascade into a second rule.
    func applying(to original: String, excludingSourceKeys: Set<String> = []) throws -> String {
        let rules = try load().rules.filter { !excludingSourceKeys.contains(Self.key($0.source)) }
        guard !rules.isEmpty else { return original }
        let source = original.precomposedStringWithCanonicalMapping
        let ordered = rules.sorted {
            $0.source.count == $1.source.count ? $0.source < $1.source : $0.source.count > $1.source.count
        }
        var terms: [String] = []
        let bySource = Dictionary(uniqueKeysWithValues: ordered.map { (Self.key($0.source), $0.destination) })
        for rule in ordered {
            let left = rule.source.utf8.first.map(Self.isASCIIWord) == true ? "(?<![A-Za-z0-9_])" : ""
            let right = rule.source.utf8.last.map(Self.isASCIIWord) == true ? "(?![A-Za-z0-9_])" : ""
            terms.append(left + NSRegularExpression.escapedPattern(for: rule.source) + right)
        }
        let regex = try NSRegularExpression(pattern: terms.joined(separator: "|"), options: [.caseInsensitive])
        let range = NSRange(source.startIndex..., in: source)
        let matches = regex.matches(in: source, range: range)
        guard !matches.isEmpty else { return original }
        var output = ""
        var cursor = source.startIndex
        for match in matches {
            guard let segment = Range(match.range, in: source),
                let replacement = bySource[Self.key(String(source[segment]))] else { continue }
            output += source[cursor..<segment.lowerBound]
            output += replacement
            cursor = segment.upperBound
        }
        output += source[cursor...]
        return output
    }

    private func load() throws -> State {
        if let cache { return cache }
        let sourceURL: URL
        let fromLegacyFile: Bool
        if fileManager.fileExists(atPath: url.path) {
            sourceURL = url
            fromLegacyFile = false
        } else if let legacyScopedURL, fileManager.fileExists(atPath: legacyScopedURL.path) {
            sourceURL = legacyScopedURL
            fromLegacyFile = true
        } else {
            let state = State()
            cache = state
            return state
        }

        let attrs = try fileManager.attributesOfItem(atPath: sourceURL.path)
        guard ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= 1_048_576
        else { throw StoreError.incompatibleData }
        let stored: StoredState
        do {
            stored = try JSONDecoder().decode(StoredState.self, from: Data(contentsOf: sourceURL))
        } catch {
            throw StoreError.incompatibleData
        }

        guard stored.rules.count <= Self.maximumRules, stored.edits.count <= Self.maximumEdits,
            stored.rules.allSatisfy({ Self.validTerms(source: $0.source, destination: $0.destination) }),
            stored.edits.allSatisfy({ edit in
                Self.validTerms(source: edit.after.source, destination: edit.after.destination)
                    && (edit.before.map {
                        Self.validTerms(source: $0.source, destination: $0.destination)
                            && Self.key($0.source) == Self.key(edit.after.source)
                    } ?? true)
            }) else { throw StoreError.incompatibleData }

        let hasLegacyScope = fromLegacyFile
            || stored.rules.contains(where: { $0.scope != nil })
            || stored.edits.contains(where: { $0.after.scope != nil || $0.before?.scope != nil })

        if !hasLegacyScope {
            let rules = stored.rules.map(\.globalRule)
            let identifiers = rules.map { Self.key($0.source) }
            guard Set(identifiers).count == identifiers.count else { throw StoreError.incompatibleData }
            let edits = stored.edits.map { Edit(before: $0.before?.globalRule, after: $0.after.globalRule) }
            let state = State(rules: rules, edits: edits)
            cache = state
            return state
        }

        // Migrate legacy app-scoped rules safely into global rules without losing data or crashing on conflicts.
        let migrated = Self.migrateLegacyState(stored)
        try backUpBeforeMigration(sourceURL)
        try save(migrated)
        return migrated
    }

    private static func migrateLegacyState(_ stored: StoredState) -> State {
        // Rank rules by most recent edit appearance so conflicting cross-app rules resolve deterministically.
        var editRankByRuleID: [UUID: Int] = [:]
        for (index, edit) in stored.edits.enumerated() {
            editRankByRuleID[edit.after.id] = index
        }

        let orderedCandidates = stored.rules.enumerated().sorted { lhs, rhs in
            let leftRank = editRankByRuleID[lhs.element.id] ?? -1
            let rightRank = editRankByRuleID[rhs.element.id] ?? -1
            if leftRank != rightRank { return leftRank > rightRank }
            return lhs.offset < rhs.offset
        }.map(\.element.globalRule)

        var migratedRules: [Rule] = []
        var seenSources = Set<String>()
        for candidate in orderedCandidates {
            let sourceKey = Self.key(candidate.source)
            guard !seenSources.contains(sourceKey) else { continue }
            let trial = migratedRules + [candidate]
            guard !Self.makesCycle(candidate, in: trial) else { continue }
            migratedRules.append(candidate)
            seenSources.insert(sourceKey)
        }

        let activeByID = Dictionary(uniqueKeysWithValues: migratedRules.map { ($0.id, $0) })
        let migratedEdits: [Edit] = stored.edits.compactMap { edit in
            let after = edit.after.globalRule
            guard activeByID[after.id] == after else { return nil }
            let before = edit.before?.globalRule
            return Edit(before: before, after: after)
        }.suffix(Self.maximumEdits)

        return State(rules: migratedRules, edits: Array(migratedEdits))
    }

    private func backUpBeforeMigration(_ sourceURL: URL) throws {
        guard fileManager.fileExists(atPath: sourceURL.path) else { return }
        let backup = sourceURL.appendingPathExtension("pre-global-scope.backup")
        guard !fileManager.fileExists(atPath: backup.path) else { return }
        try fileManager.copyItem(at: sourceURL, to: backup)
    }

    private func save(_ state: State) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: url, options: [.atomic])
        cache = state
    }

    private static func validTerms(source: String, destination: String) -> Bool {
        source == term(source) && destination == term(destination)
            && !source.isEmpty && !destination.isEmpty && key(source) != key(destination)
            && source.count <= 64 && destination.count <= 64
            && [source, destination].allSatisfy { s in
                s.utf8.count <= 256 && !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            }
    }

    private static func makesCycle(_ rule: Rule, in rules: [Rule]) -> Bool {
        let next = Dictionary(uniqueKeysWithValues: rules.map { (key($0.source), key($0.destination)) })
        var current = key(rule.source)
        var seen = Set<String>()
        while let dest = next[current] {
            guard seen.insert(current).inserted else { return true }
            current = dest
        }
        return false
    }

    private static func term(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }
    private static func key(_ s: String) -> String { term(s).lowercased() }
    private static func isASCIIWord(_ b: UInt8) -> Bool {
        (97...122).contains(b) || (65...90).contains(b) || (48...57).contains(b) || b == 95
    }
}
