# ローカル画面文脈による同音異義語・誤変換補正 設計書

## 1. アーキテクチャ概要

- **100% オンデバイス完結・デフォルト OFF（opt-in）**: `ScreenContextSettings.enabledKey` / `ocrFallbackEnabledKey` はどちらもデフォルト `false`。外部 API・クラウド送信・モデル重みの自動ダウンロードは一切行わない。
- **取得タイミングと適用位置**:
  1. 録音開始直後（`VoiceInkEngine.swift` で `recordingState = .recording` になったタイミング、`prewarmIfReady()` と並列）に `ScreenContextCaptureService` を非同期起動。
  2. **AX 優先 → OCR フォールバック**:
     - まず `IsSecureEventInputEnabled()` と `ScreenContextPrivacyGuard` で機密状態を判定（該当時は OCR へフォールバックせず即 `nil`）。
     - 前面アプリのウィンドウタイトル・ドキュメント属性・フォーカス周辺テキスト（前後最大 400 文字）を `AccessibilityTextReader` 経由で軽量取得。
     - `screenContextOCRFallbackEnabled == true` かつ AX テキストが 24 文字未満、かつ `CGPreflightScreenCaptureAccess() == true`（無断 TCC ポップアップ抑止）のときのみ、`SCScreenshotManager.captureImage` で前面ウィンドウをメモリ内 `CGImage` として取得し `VNRecognizeTextRequest`（`ja-JP`, `en-US`, `.fast`）でテキスト抽出。
  3. 録音停止時に最大 200ms 待ちでスナップショットを受け取り、`TranscriptionPipeline.swift` の `vocabulary.correctTranscription` の後・`ParagraphFormatter` / `WordReplacementService` の前に `ScreenContextCorrector` を適用。ユーザー辞書と AutoLearn の `WordReplacement` が常に最優先となる。
  4. 録音キャンセル・完了時に `clearActiveRecordingContext()` でスナップショットおよび取得タスクを即時破棄。

## 2. プライバシー設計

- **メモリ内保持のみ**: `ScreenContextSnapshot` はディスク・SwiftData・診断ログへ本文を一切書き出さない。`CGImage` も OCR 終了直後に解放。
- **TTL**: デフォルト 45 秒（`isValid(at:)` で期限切れを自動拒否）。
- **自動除外対象 (`ScreenContextPrivacyGuard`)**:
  - セキュア入力（`IsSecureEventInputEnabled() == true` または `kAXSecureTextFieldSubrole`）
  - パスワード管理・認証系 Bundle ID（1Password, Apple Passwords, Keychain Access, Bitwarden, KeePassXC, Dashlane, LastPass, SecurityAgent, System Settings）
  - プライベートブラウジングウィンドウ（タイトルに `Private`, `Incognito`, `InPrivate`, `プライベート`, `シークレット` を含む場合）

## 3. レイテンシ予算

| 処理 | 予算 / 実測 |
| :--- | :--- |
| AX 取得 (`readAccessibilityContext`) | 上限 150ms（録音中に並列実行） |
| OCR フォールバック (`captureAndRecognizeFrontWindow`) | 上限 400ms（opt-in・AX 不足時のみ） |
| 録音停止時の取得待ち (`resolveScreenContextSnapshot`) | 上限 200ms（超過時は文脈なしで続行） |
| Stage 1 補正 (`ScreenContextCorrector`) | < 1ms（Python 評価実測 0.030 ms/件） |

## 4. 過剰訂正対策と弱点解消（Stage 1 / Stage 1.5 / Tier 2）

1. **プライバシーガード**: セキュア入力・除外 Bundle ID・プライベートウィンドウでは全スキップ。
2. **UI クローム除外（35語）**: `設定`, `保存`, `表示`, `編集`, `検索`, `ファイル` に加え `共有`, `確認`, `作成`, `追加`, `変更`, `実行`, `詳細`, `履歴`, `通知`, `印刷` 等の汎用 UI 語をストップリストで除外。
3. **スクリプト・品詞・複合語ガード**: 漢字/カタカナ 2 文字以上、ASCII は英字必須 3 文字以上のみ対象。ひらがな単独・送り仮名動詞（`切る/着る`, `会う/合う`）・純数字（`2026`）・3文字漢字複合語の末尾結合語（`使用料`, `会議室` 等）の破壊を禁止。
4. **対数飽和スコアリング＋OCR 上限キャップ**: `windowTitle (2.0, cap 3.2)` / `focusedSurroundingText (1.5, cap 3.0 + カーソル近接最大 +0.4)` / `ocrText (0.5, cap 1.1)`。背景 OCR は何回反復しても最小顕著度 `1.5` 未満に頭打ちさせ、OCR 単独誤爆を構造的に遮断。
5. **弱点(1)解消 — Stage 1.5 局所文脈曖昧性解消（5層 fail-closed ゲート）**:
   - 同一読みの複数候補が画面内に共存する場合（例: `仕様` と `使用`）、直接隣接内容語（`+3.0`）・複合語境界（`+2.2`）・助詞1語飛び共起（`+2.0`）・同一文内 ±3 内容語共起（`+0.8`, 上限 `+1.6`）で文脈スコアを算出。
   - (1) `locationScore >= 1.5`、(2) 元の語自身が強い文脈支持（`>= 2.0`）を持てば無条件棄権、(3) 1位が `ctx >= 2.0` または「元語不在＋AX優位(`>=3.0`) vs OCRのみ(`<=1.1`)」、(4) マージン（`Δctx >= 2.0`, `Δtotal >= 1.8`, 比率 `>= 1.4`）、(5) 双方向衝突（上位2候補とも `ctx >= 2.0`）なら棄権。迷えば Stage 2 `ScreenContextReranker` へフォールバック（デフォルト無変換）。
6. **弱点(2)解消 — Tier 2 安全音韻モーラ距離補正＋複合カタカナ接頭辞分割**:
   - Tier 1（完全読み一致）でヒットしない場合（または元語のみ一致かつ文脈支持 `< 2.0` の場合）のみ起動。
   - 日本語モーラ単位の重み付き編集距離（濁音/半濁音 `0.25`、長音/促音/拗音 `0.35`、同子音母音ずれ `0.50`、弱母音脱落 `0.55`、近接子音 `0.65`）で判定。
   - モーラ長別上限（2モーラ以下禁止、3モーラ `<=0.50`＋強アンカー必須、4モーラ `<=0.65`＋アンカー必須、5モーラ以上 `<=1.00` かつ `cost/L <= 0.22`）、自己存在ガード、高頻度一般語保護（強アンカー必須）、スクリプト白リスト（ASCII→ASCII 禁止）、複数候補時 fail-closed 棄権を徹底。
   - 連結カタカナ複合語（`ドッカーコンテナ` → `Dockerコンテナ`、`ドカーイメージ` → `Dockerイメージ`）を接頭辞分割で安全に補正。

## 5. 評価ベンチマーク実測結果 (`scripts/eval-screen-context.py`)

### 5.1 拡張76件ベンチマーク（元36件＋弱点(1) 8件＋弱点(2) 8件＋敵対的Negative 24件）

| 方式 | Positive 改善 | Negative 過剰訂正 | 全体正解率 | ms/件 |
| :--- | ---: | ---: | ---: | ---: |
| **Baseline**（文脈なし） | 0/36 (0.0%) | 0/40 (0.0%) | 40/76 (52.6%) | 0.0006 |
| **旧 Guarded**（修正前） | 21/36 (58.3%) | **7/40 (17.5%)** | 54/76 (71.0%) | 0.0322 |
| **新 Guarded**（Stage 1.5 + Tier 2） | **35/36 (97.2%)** | **0/40 (0.0%)** | **75/76 (98.7%)** | 0.1740 |

- **カテゴリ別（新 Guarded）**: 弱点(1) `ambiguous_context_resolved` **8/8 (100%)**、弱点(2) `phonetic_reading_shift` **8/8 (100%)**、技術用語 `katakana_to_tech` **6/6 (100%)**（`pos_tech_02` 解消）、敵対的 Negative **24/24 (過剰訂正 0件)**、元 Negative **16/16 (過剰訂正 0件)**。
- **元36件での前後比較**: 旧 Guarded `35/36 (97.2%), 過剰訂正 0/16` → 新 Guarded `35/36 (97.2%), 過剰訂正 0/16`（`pos_tech_02` が解消する一方、危険なハードコード別名 `はいれつ→へいれつ` を撤去したため文脈アンカー皆無の `pos_kanji_14` は安全棄権し、`配列変数→並列変数` の過剰訂正を構造的に防止）。

## 6. `KazumaNaka/nazuna` の要否判断と Phase 2 導入前提条件

**現時点の判断: 未導入（Phase 2 保留）**。Stage 1.5 + Tier 2 の決定論的ローカル補正のみで拡張76件中 **75/76 (98.7%)・過剰訂正 0/40 (0.0%)・0.17 ms/件**（追加ダウンロード 0MB・追加メモリ 0MB）を達成しており、現段階でモデル重みを導入する費用対効果・リスク比が見合わない。将来、実機ログで「画面内に共起アンカーが一切ない真の曖昧同音異義語」が高頻度に観測された場合のみ、以下の 3 ゲートを満たした上で検討する：

- **Gate 1（ライセンス・配布・安全）**: Autokoe（GPL-3.0）とのライセンス整合確認、GGUF/SafeTensors 等の安全な重み形式＋SHA-256 検証、ユーザー明示 opt-in ダウンロード、自由生成ではなく閉集合候補スコアリング専用利用。
- **Gate 2（インターフェース安全）**: `ScreenContextReranker` への `async` タイムアウト保護（例: 80–150ms）、固定 ±64 文字文脈窓、`originalSurface` 渡しと信頼度マージン未満での棄権。
- **Gate 3（実機計測）**: Apple Silicon 実機で ASR モデル常駐状態での p95 レイテンシ `<= 100–200ms`、RSS 増加許容内、拡張ベンチマーク過剰訂正 `0%` 維持。

## 7. 再利用可能な評価・修正ワークフロー（運用知見）
1. **ベンチマーク先行拡張**: 修正前に弱点 Positive と敵対的 Negative（OCR 反復・近音異義語・複合語破壊・送り仮名動詞・ASCII/数字）を同時追加し、修正前の過剰訂正穴を可視化する。
2. **ハードコード別名の排除**: 評価スクリプト固有の場当たり別名（`READING_ALIASES` 等）は Swift 実装との乖離・過剰訂正の温床になるため撤去し、Swift/Python で同一アルゴリズムを維持する。
3. **Fail-Closed 優先**: 過剰訂正 1 件は AutoLearn への逆学習汚染につながるため、「迷ったら無変換（0% 過剰訂正）」を常に最優先不変条件とする。
