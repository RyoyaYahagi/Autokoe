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

## 4. 過剰訂正対策（5層ガード）

1. **プライバシーガード**: セキュア入力・除外 Bundle ID・プライベートウィンドウでは全スキップ。
2. **UI クローム除外**: `設定`, `保存`, `表示`, `編集`, `検索`, `ファイル` 等の汎用 UI 語をストップリストで除外。
3. **読み一致＋最小長・スクリプト制限**: 漢字/カタカナ 2 文字以上、ASCII 3 文字以上のみ対象とし、ひらがな単独・助詞・口語語尾は対象外。
4. **曖昧性棄権**: 同一読みの複数候補が画面内に共存する場合（例: `対象` と `対照`）は Stage 1 では無変換。
5. **顕著度・領域重み**: `windowTitle (2.0)` / `focusedSurroundingText (1.5)` を優先し、背景 OCR 単発ヒット（`0.5 < 1.5`）による一般語の上書きを抑止。

## 5. 小さな実験の実測結果 (`scripts/eval-screen-context.py`, 36件)

`Tests/fixtures/screen_context_eval.json`（Positive 20件［漢字同音異義語 14件・カタカナ→技術用語 6件］、Negative 16件［UIクローム 4件・曖昧 4件・背景OCR 4件・短語ひらがな 2件・プライバシー 2件］）で測定：

| 方式 | Positive 改善 | Negative 過剰訂正 | 全体正解率 | ms/件 |
| :--- | ---: | ---: | ---: | ---: |
| **Baseline**（文脈なし） | 0/20 (0.0%) | 0/16 (0.0%) | 16/36 (44.4%) | 0.0004 |
| **Naive**（ガードなし） | 19/20 (95.0%) | 14/16 (87.5%) | 21/36 (58.3%) | 0.0367 |
| **Guarded**（本設計） | 19/20 (95.0%) | 0/16 (0.0%) | 35/36 (97.2%) | 0.0296 |

- **良くなった代表例**: `APIの使用→仕様`、`データベースの以降→移行`、`会議テスト→回帰テスト`、`アップルの交渉→公証`、`ギットハブ→GitHub`、`オートコエ→Autokoe`、`オンエックス→ONNX`
- **Naive で悪化した代表例（Guarded で 0 件に抑止）**: UI クローム誤爆（`接底→設定`）、曖昧衝突（`対照群→対象群`、`来週以降→来週移行`）、背景 OCR ノイズ（`午後の会議→午後の回帰`、`ツールを使用→仕様`）、プライバシー対象（1Password / Private Browsing での勝手な置換）
- **Guarded の残課題（1/20 未改善）**: `ドッカーコンテナで動かします` のようにカタカナ複合語が 1 トークンに連結されたケースは Stage 1 のトークン単位一致では取りこぼす（Stage 2 リランカーまたは複合カタカナ分割で対応予定）。

## 6. 候補モデル点検結果と Stage 2 統合手順

本 PR では外部モデル重みのダウンロード・実行は行わず、`ScreenContextReranker` プロトコル（デフォルト `NoOpScreenContextReranker`）のみを整備している。

| 候補モデル | 役割・特徴 | 点検・採用方針 |
| :--- | :--- | :--- |
| `KazumaNaka/nazuna` | 日本語かな漢字変換・文脈リランカー候補 | **Stage 2 第一候補**。人のコード/ライセンス/安全性レビュー完了後に `ScreenContextReranker` 実装として接続（本 PR では未導入）。 |
| `Jev-Style` 系候補 | スタイル/文脈変換系 | 出力改変リスクが高く、同音異義語の局所訂正用途には過剰のため不採用。 |
| `japanese-reranker` 系候補 | 検索向けクロスエンコーダ | 文書ランキング用途であり、語単位の局所同音異義語選択にはレイテンシ・形式面で不適合のため見送り。 |

### Stage 2 接続手順（将来）
1. 対象モデル（`KazumaNaka/nazuna` 等）の重み・ライセンス・推論コードを人間がレビュー・承認。
2. `ScreenContextReranker` を実装し、Stage 1 で曖昧棄権となった複数候補のみに対して `rerank(candidates:leftContext:rightContext:)` を呼び出す。
3. `Tests/fixtures/screen_context_eval.json` を拡張し、過剰訂正 0% を維持しつつ曖昧ケースの改善率を測定して導入可否を判断する。
