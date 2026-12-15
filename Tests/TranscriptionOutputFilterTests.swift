import Foundation
final class FillerWordManager {
    static let shared = FillerWordManager()
    var fillerWords = ["えーと", "あの", "um", "uh"]
}
@main struct TranscriptionOutputFilterTests {
    static func main() {
        let cases = [
            ("えーと、明日の予定です。", "明日の予定です。"),
            ("あの件を確認します。", "あの件を確認します。"),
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
    }
}
