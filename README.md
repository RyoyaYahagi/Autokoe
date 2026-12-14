<div align="center">
  <img src="VoiceInk/Assets.xcassets/AppIcon.appiconset/256-mac.png" width="128" height="128" alt="Autokoe icon" />
  <h1>Autokoe</h1>
  <p>macOS 向けの完全ローカル日本語音声入力アプリ（HaaS-ja / Horizon / ルールベース AutoLearn 搭載）</p>
</div>

Autokoe は [Beingpax/VoiceInk](https://github.com/Beingpax/VoiceInk)（Prakash Joshi 氏作）を由来とする **GNU GPL-3.0** ライセンスの派生アプリケーションです。クラウド依存機能をすべて取り除き、日本語音声入力とローカル辞書学習に特化して簡素化しています。

## 完全ローカル動作

- **クラウド API なし**: 音声データや文字起こし結果を外部サーバーへ送信しません（初回モデルダウンロードのみ Hugging Face から取得します）。
- **iCloud / CloudKit 同期なし**: 履歴・辞書・統計はすべて端末内のローカルストレージに保存されます。
- **課金ライセンス・自動アップデータ（Sparkle）なし**: オープンソースのままローカルビルドまたは個人用 DMG で利用できます。

## 主な機能

- **HaaS-ja (`haas-ja`)**: 日本語向けローカル音声認識モデルによる高精度な文字起こし
- **Horizon**: ローカル句読点復元モデル（`punctuation-restoration-small`）による自然な句読点付与
- **ルールベース AutoLearn**: 音声入力後の手動修正から置換候補をローカルで自動学習
- **History**: 文字起こし履歴の検索・再利用・CSV エクスポート・自動クリーンアップ
- **Dictionary**: 専門用語登録・単語置換ルール・自動バックアップ・JSON エクスポート（`Autokoe_Dictionary.json`）
- **Settings**: 録音ショートカット、マイク入力設定、効果音、貼り付け動作、診断ログ出力（`Autokoe_Logs_*.log`）

## 既存 VoiceInk からの自動データ引き継ぎ

Autokoe の保存先は `~/Library/Application Support/com.ryoyayahagi.Autokoe/` です。初回起動時（データベースおよびローカルモデル初期化前）に、旧保存先から **非破壊コピー**（旧データは一切削除しません）で自動引き継ぎを行います。

| 引き継ぎ対象 | 旧パス | 新パス |
| --- | --- | --- |
| 履歴・辞書・統計 DB (`default.store*`, `dictionary.store*`, `stats.store*`) | `~/Library/Application Support/com.ryoyayahagi.VoiceInk/` | `~/Library/Application Support/com.ryoyayahagi.Autokoe/` |
| 録音データ (`Recordings/`) | `~/Library/Application Support/com.ryoyayahagi.VoiceInk/Recordings/` | `~/Library/Application Support/com.ryoyayahagi.Autokoe/Recordings/` |
| 辞書バックアップ (`DictionaryBackups/`) | `~/Library/Application Support/com.ryoyayahagi.VoiceInk/DictionaryBackups/` | `~/Library/Application Support/com.ryoyayahagi.Autokoe/DictionaryBackups/` |
| AutoLearn キュー・提案 (`auto-learn-*.json`) | `~/Library/Application Support/com.ryoyayahagi.VoiceInk/auto-learn-*.json` | `~/Library/Application Support/com.ryoyayahagi.Autokoe/auto-learn-*.json` |
| ダウンロード済みモデル (`LocalHaas/`, 約 1.4GB) | `~/Library/Application Support/com.ryoyayahagi.VoiceInk/LocalHaas/` | `~/Library/Application Support/com.ryoyayahagi.Autokoe/LocalHaas/` |
| カスタム効果音 (`CustomSounds/`) | `~/Library/Application Support/VoiceInk/CustomSounds/` | `~/Library/Application Support/com.ryoyayahagi.Autokoe/CustomSounds/` |
| 設定 (`UserDefaults`) | `com.ryoyayahagi.VoiceInk` / `com.prakashjoshipax.VoiceInk` | 現在の Bundle ID（既存キーは上書きしません） |

> **初回起動時の権限について**: Bundle ID が `com.ryoyayahagi.Autokoe` に変わるため、macOS の仕様上、初回起動時に **マイク** および **アクセシビリティ** 権限の再許可が必要です。システム設定 → プライバシーとセキュリティから Autokoe を許可してください。

## ビルド・配布方法

### ローカルビルド（Apple Development 署名）

```bash
# ローカル HaaS ランタイムの事前準備（make local 内でも自動実行されます）
python3 scripts/prepare-local-haas-runtime.py

# Release ビルドして ~/Downloads/Autokoe.app へ出力
make local
```

### 個人配布用 DMG の作成

```bash
# Developer ID 署名・公証・DMG パッケージ作成（~/Downloads/Autokoe-dmg/Autokoe.dmg）
make personal-dmg

# ビルド済み Autokoe.app から DMG のみ作成
make package-dmg
```

### テスト実行

```bash
# Python 契約・ランタイムテスト
uv run --with numpy python3 -m unittest discover -s Tests -p 'test_*.py' -v

# オフライン全テスト（macOS）
make test-offline
```

## ライセンスと帰属表記

- **Autokoe 本体**: GNU General Public License v3.0（[LICENSE](LICENSE) および [NOTICE](NOTICE) を参照）。[Beingpax/VoiceInk](https://github.com/Beingpax/VoiceInk) からの派生著作物です。
- **HaaS-ja (`Haas-ja-v1.0`)**: Apache License 2.0
  - 元モデル: Third Intelligence（https://huggingface.co/third-intelligence/Haas-ja-v1.0）
  - GGUF 量子化: sakasegawa（https://huggingface.co/sakasegawa/Haas-ja-v1.0-GGUF）
  - 帰属・ライセンス原文: `runtime/local-haas/licenses/Haas-ja-LICENSE`, `runtime/local-haas/licenses/Haas-ja-ATTRIBUTION`
- **Horizon (`punctuation-restoration-small`)**: Apache License 2.0（ベースモデル `mmBERT-small` は MIT License）
  - 提供元: Horizon Labs（https://huggingface.co/Horizon-Labs/punctuation-restoration-small）
  - ライセンス・NOTICE 原文: `runtime/local-haas/licenses/Horizon-LICENSE`, `runtime/local-haas/licenses/Horizon-NOTICE`
- **speech**: MIT License（`runtime/local-haas/licenses/speech-LICENSE`）
