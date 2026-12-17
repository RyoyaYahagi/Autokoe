import Foundation

class FillerWordManager: ObservableObject {
    static let shared = FillerWordManager()

    static let defaultFillerWords = [
        // 英語（空白で語を区切る言語）
        "uh", "um", "uhm", "umm", "uhh", "uhhh",
        "hmm", "hm", "mmm", "mm", "mh", "ehh",
        // 日本語（空白で語を区切らない言語）。表記の揺れは個別に列挙する。
        "えーと", "えーっと", "ええと", "えっと",
        "あのー", "あのね", "あの",
        "うーん", "んー", "んっと",
        "そのー", "その",
        "えー", "あー",
        "まあ", "まぁ", "まー", "ま",
        "なんか", "なんというか", "なんていうか",
        "っていうか", "ていうか",
    ]

    static let isEnabledKey = "IsFillerWordRemovalEnabled"

    private let fillerWordsKey = "FillerWords"
    private let maFillerMigrationKey = "FillerWordsMigratedMaV1"
    private static let trailingPunctuation: Set<Character> = ["、", ",", "，", "。", "."]

    private let lock = NSLock()
    private var snapshotIsEnabled: Bool
    private var snapshotFillerWords: [String]

    @Published var isEnabled: Bool {
        didSet {
            lock.lock()
            snapshotIsEnabled = isEnabled
            lock.unlock()
            UserDefaults.standard.set(isEnabled, forKey: Self.isEnabledKey)
        }
    }

    @Published var fillerWords: [String] {
        didSet {
            lock.lock()
            snapshotFillerWords = fillerWords
            lock.unlock()
            UserDefaults.standard.set(fillerWords, forKey: fillerWordsKey)
        }
    }

    private init() {
        let initialEnabled = UserDefaults.standard.object(forKey: Self.isEnabledKey) as? Bool ?? true
        let initialWords: [String]
        if var saved = UserDefaults.standard.stringArray(forKey: fillerWordsKey) {
            if !UserDefaults.standard.bool(forKey: maFillerMigrationKey) {
                if !saved.isEmpty {
                    for word in ["まぁ", "ま"] where !saved.contains(where: { $0.lowercased() == word }) {
                        saved.append(word)
                    }
                    UserDefaults.standard.set(saved, forKey: fillerWordsKey)
                }
                UserDefaults.standard.set(true, forKey: maFillerMigrationKey)
            }
            initialWords = saved
        } else {
            initialWords = Self.defaultFillerWords
            UserDefaults.standard.set(true, forKey: maFillerMigrationKey)
        }
        self.snapshotIsEnabled = initialEnabled
        self.snapshotFillerWords = initialWords
        self.isEnabled = initialEnabled
        self.fillerWords = initialWords
    }

    func currentConfiguration() -> (isEnabled: Bool, words: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (snapshotIsEnabled, snapshotFillerWords)
    }

    func resetToDefaults() {
        fillerWords = Self.defaultFillerWords
    }

    func addWord(_ word: String) -> Bool {
        var normalized = word
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = normalized.last, Self.trailingPunctuation.contains(last) || last.isWhitespace {
            normalized.removeLast()
        }
        normalized = normalized.lowercased()
        guard !normalized.isEmpty else { return false }
        guard !fillerWords.contains(where: { $0.lowercased() == normalized }) else { return false }
        fillerWords.append(normalized)
        return true
    }

    func removeWord(_ word: String) {
        fillerWords.removeAll { $0.lowercased() == word.lowercased() }
    }

}
