import Foundation

/// Only a real, identified foreground application may supply a scope.
struct AutoLearnInputScope: Codable, Hashable, Sendable {
    let bundleID: String
    let name: String

    init?(bundleID: String?, name: String?) {
        guard let value = bundleID?.lowercased(), value.utf8.count <= 240,
            value.contains("."), !value.hasPrefix("."), !value.hasSuffix("."),
            value.utf8.allSatisfy({ b in (97...122).contains(b) || (48...57).contains(b) || b == 45 || b == 46 }),
            value != "com.apple.securityagent" else { return nil }
        self.bundleID = value
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = label.isEmpty ? value : String(label.prefix(100))
    }
}

@MainActor
final class AutoLearnScopedRuleStore {
    static let shared = AutoLearnScopedRuleStore()

    struct Rule: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let scope: AutoLearnInputScope
        let source: String
        let destination: String
    }

    private struct Edit: Codable {
        let before: Rule?
        let after: Rule
    }
    private struct State: Codable {
        var rules: [Rule] = []
        var edits: [Edit] = []
    }
    enum StoreError: LocalizedError {
        case incompatibleData, invalidRule
        var errorDescription: String? {
            switch self {
            case .incompatibleData: return "保存した学習ルールを確認できません。従来の辞書と元の文は変更していません。"
            case .invalidRule: return "この訂正はこのアプリの置換ルールとして登録できません。"
            }
        }
    }
    private let url: URL
    private let fileManager: FileManager
    private var cache: State?
    private static let maximumRules = 300
    private static let maximumEdits = 50

    init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        self.url = fileURL ?? AppDirectories.data.appendingPathComponent("auto-learn-scoped-rules-v1.json")
        self.fileManager = fileManager
    }

    func list() throws -> [Rule] { try load().rules }
    func canUndo() throws -> Bool { try !load().edits.isEmpty }

    /// No effect until an identified proposal is explicitly approved.
    @discardableResult
    func approve(scope: AutoLearnInputScope, source: String, destination: String) throws -> Bool {
        let source = Self.term(source)
        let destination = Self.term(destination)
        guard Self.valid(scope), Self.validTerms(source: source, destination: destination)
        else { throw StoreError.invalidRule }
        var state = try load()
        let oldIndex = state.rules.firstIndex {
            $0.scope.bundleID == scope.bundleID && Self.key($0.source) == Self.key(source)
        }
        let previous = oldIndex.map { state.rules[$0] }
        if previous?.destination == destination { return false }
        let approved = Rule(id: UUID(), scope: scope, source: source, destination: destination)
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
    func applying(to original: String, bundleID: String?) throws -> String {
        guard let identity = AutoLearnInputScope(bundleID: bundleID, name: nil) else { return original }
        let rules = try load().rules.filter { $0.scope.bundleID == identity.bundleID }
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
        guard fileManager.fileExists(atPath: url.path) else {
            let state = State()
            cache = state
            return state
        }
        let attrs = try fileManager.attributesOfItem(atPath: url.path)
        guard ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= 1_048_576
        else { throw StoreError.incompatibleData }
        let stored = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
        let identifiers = stored.rules.map { $0.scope.bundleID + "\u{0}" + Self.key($0.source) }
        guard stored.rules.count <= Self.maximumRules, stored.edits.count <= Self.maximumEdits,
            Set(identifiers).count == identifiers.count,
            stored.rules.allSatisfy(Self.valid),
            stored.edits.allSatisfy({ edit in
                Self.valid(edit.after) && (edit.before.map {
                    Self.valid($0) && $0.scope.bundleID == edit.after.scope.bundleID
                        && Self.key($0.source) == Self.key(edit.after.source)
                } ?? true)
            }) else { throw StoreError.incompatibleData }
        cache = stored
        return stored
    }

    private func save(_ state: State) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: url, options: [.atomic])
        cache = state
    }

    private static func valid(_ rule: Rule) -> Bool {
        valid(rule.scope) && validTerms(source: rule.source, destination: rule.destination)
    }
    private static func valid(_ scope: AutoLearnInputScope) -> Bool {
        AutoLearnInputScope(bundleID: scope.bundleID, name: scope.name) == scope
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
        let scoped = rules.filter { $0.scope.bundleID == rule.scope.bundleID }
        let next = Dictionary(uniqueKeysWithValues: scoped.map { (key($0.source), key($0.destination)) })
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
