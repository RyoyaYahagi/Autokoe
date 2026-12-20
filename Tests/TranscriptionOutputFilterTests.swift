import Foundation
final class FillerWordManager {
    static let shared = FillerWordManager()
    var isEnabled = true
    var fillerWords = ["えーと", "あの", "um", "uh"]

    func currentConfiguration() -> (isEnabled: Bool, words: [String]) {
        (isEnabled, fillerWords)
    }
}
@main struct TranscriptionOutputFilterTests {
    static func main() {
        let cases = [
            ("えーと、明日の予定です。", "明日の予定です。"),
            ("あの件を確認します。", "あの件を確認します。"),
            ("「えーと」と書いてあります。", "「えーと」と書いてあります。"),
            ("テスト（えーと）です。", "テスト（えーと）です。"),
            ("『あの』は語です。えーと、続けます。", "『あの』は語です。続けます。"),
            ("「えーと、続けます。", "「続けます。"),
            ("ここまで、えーと", "ここまで"),
            ("Um, hello world.", "Hello world."),
            ("The word is \"um\".", "The word is \"um\"."),
        ]
        for (input, expected) in cases {
            let actual = TranscriptionOutputFilter.filter(input)
            precondition(actual == expected, "Expected \(expected), got \(actual)")
        }
        // Verify repeated calls hit cache identically and dynamic filler changes invalidate immediately.
        precondition(TranscriptionOutputFilter.filter("えーと、再確認します。") == "再確認します。")
        FillerWordManager.shared.fillerWords.append("まあ")
        precondition(TranscriptionOutputFilter.filter("まあ、問題ないです。") == "問題ないです。")
        FillerWordManager.shared.fillerWords.removeAll { $0 == "まあ" }
        precondition(TranscriptionOutputFilter.filter("まあ、問題ないです。") == "まあ、問題ないです。")
        print("PASS Japanese filler boundaries, upstream English cleanup/quoted-word preservation, and filler plan cache invalidation")

        // Japanese "ま、" / "まぁ、" safe removal and non-destructive guards.
        FillerWordManager.shared.fillerWords.append(contentsOf: ["まぁ", "ま"])
        let maRemovalCases = [
            ("ま、いいか", "いいか"),
            ("それで、ま、こうなります", "それで、こうなります"),
            ("そうです。ま、次は", "そうです。次は"),
            ("ま、それにしても", "それにしても"),
            ("まぁ、問題ないです。", "問題ないです。"),
        ]
        for (input, expected) in maRemovalCases {
            let actual = TranscriptionOutputFilter.filter(input)
            precondition(actual == expected, "Expected \(expected), got \(actual) for \(input)")
        }
        let maPreservedCases = [
            "今、確認します。",
            "いま、確認します。",
            "そのまま、進めてください。",
            "そのまま。",
            "まだ終わっていません。",
            "夕方まで待ちます。",
            "そのままにしておく。",
            "前の資料を見ます。",
            "まず確認します。",
            "また連絡します。",
            "まさにその通りです。",
            "「ま」と発音します。",
            "ひま、ではないです。",
        ]
        for input in maPreservedCases {
            let actual = TranscriptionOutputFilter.filter(input)
            precondition(actual == input, "Must preserve \(input), got \(actual)")
        }
        print("PASS Japanese ma/maa filler safe removal and non-destructive boundary guards")

        FillerWordManager.shared.fillerWords.append(contentsOf: ["mm", "mh"])
        let outputCases: [(String, String)] = [
            ("式 f(x) は {x + 1}。[API v2] (補足B)。", "式 f(x) は {x + 1}。[API v2] (補足B)。"),
            ("dict.get(key) と list[0]、幅は 20 mm。", "dict.get(key) と list[0]、幅は 20 mm。"),
            ("インダクタは 22 mH。", "インダクタは 22 mH。"),
            ("<em>強調</em> と https://example.test/f(a)?v=[x]", "<em>強調</em> と https://example.test/f(a)?v=[x]"),
            ("[雑音]  (咳) こんにちは <noise>  [拍手]", "こんにちは"),
            ("これは \u{60}[雑音]\u{60} という表記です。", "これは \u{60}[雑音]\u{60} という表記です。"),
            ("list[noise] と 「[雑音]」", "list[noise] と 「[雑音]」"),
            ("[雑音]", ""),
        ]
        var failures = 0
        for (input, expected) in outputCases {
            let actual = TranscriptionOutputFilter.filter(input)
            let passed = actual == expected
            print(passed ? "PASS literal/noise case" : "FAIL literal/noise case")
            if !passed { failures += 1; print("Expected \(expected); got \(actual) for \(input)") }
        }
        if failures > 0 { exit(1) }

        // Verify filler removal ON (default) vs OFF (via argument injection and shared toggle)
        // while keeping non-speech marker stripping active when filler removal is OFF.
        precondition(
            TranscriptionOutputFilter.filter("えーと、明日の予定です。", isFillerRemovalEnabled: true) == "明日の予定です。",
            "Expected filler removal when ON for えーと、"
        )
        precondition(
            TranscriptionOutputFilter.filter("ま、いいか", isFillerRemovalEnabled: true) == "いいか",
            "Expected filler removal when ON for ま、"
        )

        let offCases: [(String, String)] = [
            ("えーと、明日の予定です。", "えーと、明日の予定です。"),
            ("ま、いいか", "ま、いいか"),
            ("[雑音] (咳) えーと、明日の予定です。 <noise>", "えーと、明日の予定です。"),
            ("[雑音] ま、いいか (拍手)", "ま、いいか"),
        ]
        for (input, expected) in offCases {
            let injected = TranscriptionOutputFilter.filter(input, isFillerRemovalEnabled: false)
            precondition(injected == expected, "OFF (injected): expected \(expected), got \(injected) for \(input)")
        }

        FillerWordManager.shared.isEnabled = false
        for (input, expected) in offCases {
            let sharedOff = TranscriptionOutputFilter.filter(input)
            precondition(sharedOff == expected, "OFF (shared): expected \(expected), got \(sharedOff) for \(input)")
        }
        FillerWordManager.shared.isEnabled = true
        print("PASS filler removal ON/OFF toggle preserves fillers when OFF while still stripping non-speech markers")
    }
}
