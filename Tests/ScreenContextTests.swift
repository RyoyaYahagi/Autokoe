import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private struct MockReranker: ScreenContextReranker {
    let pick: String
    func rerank(candidates: [String], leftContext: String, rightContext: String) -> String? {
        candidates.contains(pick) ? pick : nil
    }
}

@main
struct ScreenContextTestsMain {
    static func main() async {
        // 1. Privacy Guard
        require(
            ScreenContextPrivacyGuard.shouldBlock(bundleIdentifier: "com.apple.Notes", windowTitle: "Memo", isSecureInput: true),
            "secure input must always be blocked"
        )
        require(
            ScreenContextPrivacyGuard.shouldBlock(bundleIdentifier: "com.1password.1password", windowTitle: "Vault", isSecureInput: false),
            "1Password must be blocked"
        )
        require(
            ScreenContextPrivacyGuard.shouldBlock(bundleIdentifier: "com.apple.Safari", windowTitle: "GitHub - Private Browsing", isSecureInput: false),
            "private browsing window must be blocked"
        )
        require(
            ScreenContextPrivacyGuard.shouldBlock(bundleIdentifier: "com.google.Chrome", windowTitle: "シークレット ウィンドウ", isSecureInput: false),
            "Japanese incognito window must be blocked"
        )
        require(
            !ScreenContextPrivacyGuard.shouldBlock(bundleIdentifier: "com.apple.dt.Xcode", windowTitle: "Autokoe.xcodeproj", isSecureInput: false),
            "normal editor window must be allowed"
        )
        print("PASS ScreenContextPrivacyGuard")

        // 2. Snapshot TTL & truncation
        let now = Date()
        let longText = String(repeating: "あ", count: 600)
        let snap = ScreenContextSnapshot(
            appName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "API仕様書",
            focusedSurroundingText: longText,
            source: .accessibility,
            capturedAt: now,
            ttl: 45
        )
        require(snap.focusedSurroundingText?.count == 400, "focused text must be capped at 400 chars")
        require(snap.isValid(at: now.addingTimeInterval(30)), "snapshot within TTL must be valid")
        require(!snap.isValid(at: now.addingTimeInterval(46)), "snapshot past TTL must be expired")
        print("PASS ScreenContextSnapshot TTL and bounds")

        // 3. Corrector: Positive homophone improvement
        let corrector = ScreenContextCorrector()
        let specSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "API仕様書",
            focusedSurroundingText: "REST APIの仕様を定義する。",
            source: .accessibility,
            capturedAt: now
        )
        let corrected1 = corrector.correct("このAPIの使用を確認してください", using: specSnap, now: now)
        require(corrected1 == "このAPIの仕様を確認してください", "expected 仕様, got: \(corrected1)")

        let migrationSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "DB移行計画",
            focusedSurroundingText: "データベースの移行手順",
            source: .accessibility,
            capturedAt: now
        )
        let corrected2 = corrector.correct("データベースの以降作業を進めます", using: migrationSnap, now: now)
        require(corrected2 == "データベースの移行作業を進めます", "expected 移行, got: \(corrected2)")

        // 4. Corrector: Ambiguity abstention & Stage 2 reranker hook
        let ambigSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "対象と対照の比較",
            focusedSurroundingText: "実験対象と対照群の差分",
            source: .accessibility,
            capturedAt: now
        )
        let abstained = corrector.correct("対照群との比較を行います", using: ambigSnap, now: now)
        require(abstained == "対照群との比較を行います", "ambiguous homophones must abstain, got: \(abstained)")

        let trueAmbigSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "対象と対照",
            focusedSurroundingText: "対象の確認と対照の確認",
            source: .accessibility,
            capturedAt: now
        )
        let rerankedCorrector = ScreenContextCorrector(reranker: MockReranker(pick: "対象"))
        let reranked = rerankedCorrector.correct("どちらの対照も確認します", using: trueAmbigSnap, now: now)
        require(reranked == "どちらの対象も確認します", "Stage 2 reranker hook must resolve ambiguity when Stage 1.5 abstains, got: \(reranked)")

        // 5. Corrector: UI chrome stoplist, low-salience OCR suppression, hiragana protection, privacy block
        let chromeSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.TextEdit",
            windowTitle: "設定",
            focusedSurroundingText: "設定 保存 表示 編集 検索 ファイル",
            source: .accessibility,
            capturedAt: now
        )
        require(
            corrector.correct("明日の予定を接底します", using: chromeSnap, now: now) == "明日の予定を接底します",
            "UI chrome stoplist must prevent overcorrection"
        )

        let bgOcrSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.tinyspeck.slackmacgap",
            windowTitle: "Slack",
            focusedSurroundingText: "午後の打ち合わせ",
            ocrText: "仕様",
            source: .accessibilityAndOCR,
            capturedAt: now
        )
        require(
            corrector.correct("新しいツールを使用します", using: bgOcrSnap, now: now) == "新しいツールを使用します",
            "single low-weight background OCR hit must not overwrite"
        )

        let hiraSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "メモ",
            focusedSurroundingText: "まだ終わってないんよね",
            source: .accessibility,
            capturedAt: now
        )
        require(
            corrector.correct("まだ終わってないよね", using: hiraSnap, now: now) == "まだ終わってないよね",
            "hiragana colloquial endings must never be overwritten"
        )

        let blockedSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.1password.1password",
            windowTitle: "API仕様書",
            focusedSurroundingText: "API仕様",
            source: .accessibility,
            isSecureInput: true,
            capturedAt: now
        )
        require(
            corrector.correct("このAPIの使用を確認します", using: blockedSnap, now: now) == "このAPIの使用を確認します",
            "privacy-blocked snapshot must never modify text"
        )
        print("PASS ScreenContextCorrector guards and reranker hook")

        // 6. Non-blocking timeout returns nil promptly even if underlying task hangs
        let timeoutStart = ProcessInfo.processInfo.systemUptime
        let timedOutResult: String? = await ScreenContextAsyncTimeout.run(nanoseconds: 100_000_000) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return "late"
        }
        let timeoutElapsed = ProcessInfo.processInfo.systemUptime - timeoutStart
        require(timedOutResult == nil, "hanging operation must time out with nil")
        require(timeoutElapsed < 0.5, "non-blocking timeout must return in <0.5s, took \(timeoutElapsed)s")

        let completedResult: String? = await ScreenContextAsyncTimeout.run(nanoseconds: 500_000_000) {
            try? await Task.sleep(nanoseconds: 20_000_000)
            return "ok"
        }
        require(completedResult == "ok", "fast operation must return its value before timeout")
        print("PASS ScreenContextAsyncTimeout non-blocking return (<0.5s on 2s hang)")

        // 7. OCR policy filters supported languages safely and rejects zero-sized images
        require(
            ScreenContextOCRPolicy.resolveLanguages(supported: ["en-US", "ja-JP", "fr-FR"]) == ["ja-JP", "en-US"],
            "preferred order must be preserved when both ja-JP and en-US are supported"
        )
        require(
            ScreenContextOCRPolicy.resolveLanguages(supported: ["en-US", "fr-FR"]) == ["en-US"],
            "unsupported ja-JP must be filtered out instead of passed to Vision"
        )
        require(
            ScreenContextOCRPolicy.resolveLanguages(supported: []) == nil,
            "empty supported language list must return nil instead of empty array"
        )
        require(
            ScreenContextOCRPolicy.resolveLanguages(supported: ["fr-FR"]) == nil,
            "disjoint supported language list must return nil"
        )
        require(!ScreenContextOCRPolicy.isValidImageSize(width: 0, height: 100), "zero-width image must be rejected")
        require(!ScreenContextOCRPolicy.isValidImageSize(width: 100, height: 0), "zero-height image must be rejected")
        require(ScreenContextOCRPolicy.isValidImageSize(width: 100, height: 80), "valid image dimensions must pass")
        print("PASS ScreenContextOCRPolicy language filtering and image size guards")

        // 8. Stage 1.5 local context disambiguation, Tier 2 phonetic mora distance, compound katakana split, and adversarial guards
        let dualHomophoneSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "API仕様書と使用ガイド",
            focusedSurroundingText: "APIの仕様を更新する。使用上の注意は別紙を参照。",
            source: .accessibility,
            capturedAt: now
        )
        let w1Resolved = corrector.correct("APIの使用を確認してください", using: dualHomophoneSnap, now: now)
        require(w1Resolved == "APIの仕様を確認してください", "Stage 1.5 must resolve APIの仕様, got: \(w1Resolved)")

        let phoneticSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "本番デプロイ手順",
            focusedSurroundingText: "本番へのデプロイとロールバック手順",
            source: .accessibility,
            capturedAt: now
        )
        let w2Resolved = corrector.correct("本番へのテプロイを始めます", using: phoneticSnap, now: now)
        require(w2Resolved == "本番へのデプロイを始めます", "Tier 2 must fix voicing shift テプロイ->デプロイ, got: \(w2Resolved)")

        let dockerSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "Docker Desktop",
            focusedSurroundingText: "DockerイメージをビルドしてDocker上で起動",
            source: .accessibility,
            capturedAt: now
        )
        let splitResolved = corrector.correct("ドッカーコンテナで動かします", using: dockerSnap, now: now)
        require(splitResolved == "Dockerコンテナで動かします", "compound katakana prefix split must produce Dockerコンテナ, got: \(splitResolved)")

        let repeatedOcrSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "メモ",
            focusedSurroundingText: "本日の作業記録を書きます。",
            ocrText: "仕様 仕様 仕様 仕様 仕様",
            source: .accessibilityAndOCR,
            capturedAt: now
        )
        require(
            corrector.correct("新しいツールを使用します", using: repeatedOcrSnap, now: now) == "新しいツールを使用します",
            "repeated background OCR must stay capped below minimumSalienceScore"
        )

        require(
            corrector.correct("サーバーの使用料を計算します", using: specSnap, now: now) == "サーバーの使用料を計算します",
            "bound-suffix 3-char compound 使用料 must not be corrupted"
        )

        let verbSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "着る服のメモ",
            focusedSurroundingText: "コートを着る準備をする。",
            source: .accessibility,
            capturedAt: now
        )
        require(
            corrector.correct("紙を切る準備をします", using: verbSnap, now: now) == "紙を切る準備をします",
            "okurigana-mixed verb 切る must not be overwritten"
        )
        print("PASS ScreenContextCorrector Stage 1.5, Tier 2, katakana split, and adversarial guards")

        // 9. Sol review overcorrection guards (OCR separation, AX self-presence, semantic collocation, long-vowel guard)
        let solCase1Snap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "API仕様書と使用ガイド",
            focusedSurroundingText: "APIの仕様を公開します。使用上の注意は別紙です。",
            source: .accessibility,
            capturedAt: now
        )
        require(
            corrector.correct("APIの使用は許可しません。", using: solCase1Snap, now: now) == "APIの使用は許可しません。",
            "Sol Case 1: protected semantic collocation 使用+許可 must abstain"
        )
        require(
            corrector.correct("APIの使用を確認してレビューしてください", using: solCase1Snap, now: now) == "APIの仕様を確認してレビューしてください",
            "Sol Case 1 boundary: non-protected APIの使用を確認 must still resolve to 仕様"
        )

        let solCase2Snap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "並列処理設計",
            focusedSurroundingText: "配列は基礎。並列処理で処理を分担する。",
            source: .accessibility,
            capturedAt: now
        )
        require(
            corrector.correct("配列処理で添字によるアクセスをします。", using: solCase2Snap, now: now) == "配列処理で添字によるアクセスをします。",
            "Sol Case 2: AX-present 配列 with 添字 collocation must not be overwritten to 並列"
        )

        let solCase3Snap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "使用上の注意と仕様一覧",
            focusedSurroundingText: "利用に先立ち説明してください。",
            ocrText: "APIの仕様書。APIの仕様書。APIの仕様書。",
            source: .accessibilityAndOCR,
            capturedAt: now
        )
        require(
            corrector.correct("APIの使用は取りやめました。", using: solCase3Snap, now: now) == "APIの使用は取りやめました。",
            "Sol Case 3: OCR-derived context must never promote a candidate in Stage 1.5"
        )

        let longVowelSnap = ScreenContextSnapshot(
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "スーパーモデルー",
            focusedSurroundingText: "スーパーモデルー一覧。スーパーモデルー詳細。",
            source: .accessibility,
            capturedAt: now
        )
        require(
            corrector.correct("スーパーモデルの写真を保存します。", using: longVowelSnap, now: now) == "スーパーモデルの写真を保存します。",
            "Tier 2 long katakana internal anchor must block length-changing long-vowel insertions"
        )
        print("PASS ScreenContextCorrector Sol review overcorrection guards")
    }
}
