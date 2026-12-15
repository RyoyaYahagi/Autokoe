# Autokoe DMG リリース手順書（Runbook）

Apple Silicon Mac 向けに Developer ID 署名・Apple 公証（Notarization）・GPLv3 対応ソース同梱済みの配布 DMG をビルド・検証・公開するための手順書です。

## 1. 前提条件

- **ハードウェア / OS**: Apple Silicon Mac、macOS 15.0 以降
- **ツール**: Xcode（Swift 6.2 以降・Command Line Tools 含む）、Python 3.12 以降、Git
  - `make check` で `git`, `xcodebuild`, `swift`, `python3` が揃っていることを確認します。
- **クリーンな Git 作業ツリー**: `scripts/prepare-distribution.py` は未コミットの追跡変更があると停止するため、リリース対象のコミットを確定させた状態で実行します（`git status` がクリーンであること）。
- **`LocalBuild.xcconfig`**: `DEVELOPMENT_TEAM` と `LOCAL_APP_BUNDLE_IDENTIFIER = com.ryoyayahagi.Autokoe` が設定されていること（環境変数 `AUTOKOE_TEAM_ID` での上書きも可）。
- **Developer ID 証明書の確認**:
  ```bash
  security find-identity -v -p codesigning
  ```
  出力に `"Developer ID Application: ..."` が含まれていることを確認します（未作成の場合は Xcode → Settings → Accounts → Manage Certificates から作成）。

## 2. 初回公証認証登録

### 方法 A: Keychain プロファイル（推奨）

初回のみ `notarytool` の認証情報を Keychain に保存します。

```bash
xcrun notarytool store-credentials "autokoe-notary" \
  --apple-id "<YOUR_APPLE_ID>" \
  --team-id "<YOUR_TEAM_ID>" \
  --password "<APP_SPECIFIC_PASSWORD>"
```

### 方法 B: App Store Connect API Key（環境変数）

Keychain プロファイルの代わりに以下の環境変数も利用できます（`VOICEINK_NOTARY_*` は後方互換フォールバック）。

```bash
export AUTOKOE_NOTARY_KEY="/path/to/AuthKey_XXXXXXXXXX.p8"
export AUTOKOE_NOTARY_KEY_ID="XXXXXXXXXX"
export AUTOKOE_NOTARY_ISSUER="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
```

## 3. ビルド手順

### 3-1. 事前検証ビルド（公証スキップ）

署名・同梱物・DMG 生成のみをローカルで先に確認します。

```bash
./scripts/build-personal-dmg.sh --skip-notarization
```

既定の出力先は `~/Downloads/Autokoe-dmg`（`--output <dir>` または `AUTOKOE_DMG_OUTPUT` で変更可能）です。

### 3-2. 本番ビルド（署名・公証・ステープル込み）

```bash
AUTOKOE_NOTARY_PROFILE="autokoe-notary" make personal-dmg
```

App Store Connect API Key を使う場合は、上記 3 つの環境変数を設定した上で `make personal-dmg` を実行します。

## 4. 実機配布前検証コマンド

ビルド完了後、出力ディレクトリ（既定: `~/Downloads/Autokoe-dmg`）で以下をすべて確認します。

```bash
OUT="${AUTOKOE_DMG_OUTPUT:-$HOME/Downloads/Autokoe-dmg}"
APP="$OUT/export/Autokoe.app"
DMG="$OUT/Autokoe.dmg"

# 1. アプリ本体の署名検証（ネストされたバイナリ含む）
codesign --verify --deep --strict --verbose=2 "$APP"

# 2. DMG 本体の署名検証
codesign --verify --verbose=2 "$DMG"

# 3. 公証チケットのステープル検証
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"

# 4. Gatekeeper 評価（DMG オープン）
spctl -a -t open --context context:primary-signature -v "$DMG"

# 5. DMG をマウントしてアプリ実行の Gatekeeper 評価を確認
MOUNT_POINT=$(hdiutil attach -nobrowse -readonly "$DMG" | awk '/\/Volumes\// {print substr($0, index($0, "/Volumes/"))}')
spctl -a -t exec -vv "$MOUNT_POINT/Autokoe.app"
hdiutil detach "$MOUNT_POINT"

# 6. SHA256SUMS の整合性検証
(cd "$OUT" && shasum -a 256 -c SHA256SUMS)
```

## 5. GPLv3 Corresponding Source チェックリスト

マウントした DMG 内に以下のファイルがすべて同梱されていることを確認します。

- [ ] `Autokoe.app`（`CFBundleIdentifier = com.ryoyayahagi.Autokoe`）
- [ ] `Applications`（`/Applications` へのシンボリックリンク）
- [ ] `LICENSE.txt`（GNU GPL v3.0 原文）
- [ ] `NOTICE.txt`（元プロジェクト VoiceInk・改変履歴・モデル帰属）
- [ ] `Source Code.txt`（バージョン・ビルド番号・対象コミットURL・GPL案内）
- [ ] `CorrespondingSource.tar.gz`（アプリ本体 `Sources/Autokoe` および `Package.resolved` の固定リビジョン依存ソース、`DEPENDENCIES.json`、`ソースの利用方法.md` を収録）
- [ ] `DEPENDENCIES.json`（アプリおよび全依存コンポーネントの出所・リビジョン・ライセンス一覧）
- [ ] `Licenses/`（各依存物および `local-haas-runtime/` のライセンス原文・Python wheel 同梱ライセンス）
- [ ] `LOCAL_HAAS_RUNTIME.json` / `LOCAL_HAAS_REQUIREMENTS.txt`
- [ ] `第三者ソフトウェアの告知.md` / `ソースの利用方法.md`
- [ ] `SHA256SUMS`（配布支援ファイル群のハッシュ一覧）

### 同梱 Python / wheel ランタイムの GPLv3 方針メモ

`Autokoe.app/Contents/Resources/LocalHaas` に同梱する Python 実行環境・wheel 群（`speech.cpp` 含む）は、Autokoe 本体と動的リンクするライブラリではなく、標準入出力（JSON Lines）で通信する独立した外部子プロセス（ワーカー）として起動されます。GPLv3 第5条の aggregate（集合体）として扱う前提で、`LOCAL_HAAS_RUNTIME.json`・`LOCAL_HAAS_REQUIREMENTS.txt` および各 wheel のライセンス原文（`Licenses/local-haas-runtime/`）を DMG に同梱しています。

## 6. 初回モデル DL スモークテストと GitHub Releases 更新フロー

### 初回モデル DL スモークテスト

1. マウントした DMG から `Autokoe.app` を `/Applications` へコピーし、初回起動する（テスト時は既存の `~/Library/Application Support/com.ryoyayahagi.Autokoe/LocalHaas/models` を一時退避するとクリーンな初回状態を再現可能）。
2. オンボーディングまたは設定画面の「ローカル文字起こし」からモデル（HaaS-ja + Horizon、約 655MB）をダウンロードし、完了・SHA 検証が通ることを確認する。
3. 権限（マイク・アクセシビリティ）付与後、短い日本語発話で録音 → 文字起こし → 貼り付けまで正常に完了することを確認する。

### GitHub Releases 更新フロー

Autokoe には Sparkle などの自動更新機構は含まれておらず、`SettingsView` の「About」から `https://github.com/RyoyaYahagi/Autokoe/releases` へ案内する手動更新方式です。

1. リリース対象コミットにバージョンタグ（例: `vX.Y.Z`）を打って push する。
2. GitHub Releases で新規リリースを作成し、以下を添付する:
   - `Autokoe-<VERSION>-<BUILD>.dmg`（および必要に応じ `Autokoe.dmg`）
   - `SHA256SUMS`
3. リリースノートに変更点・動作環境（Apple Silicon / macOS 15+）・`shasum -a 256 -c SHA256SUMS` による検証手順を記載して公開する。

## 7. 既知の配布時注意事項

- **`build-personal-dmg.sh` のステープル対象に関する注意**:
  現行の `scripts/build-personal-dmg.sh` は、`package-dmg.sh` で DMG を作成した**後に** `xcrun notarytool submit "$DMG"` を実行し、`xcrun stapler staple "$APP"` と `xcrun stapler staple "$DMG"` を順に実行します。このため、`export/Autokoe.app` 自体にはチケットがステープルされますが、既に作成済みの DMG 内部の `Autokoe.app` には DMG 側のステープルチケットが適用される形（アプリ単体チケットは未再梱包）になります。オンライン環境では問題なく動作しますが、完全オフライン環境で DMG から取り出した直後の初回起動検証を行う場合は、ステープル済み `.app` を再梱包する運用が必要か事前に確認してください。
- **`LocalBuild.xcconfig` と `disable-library-validation` の要確認事項**:
  `build-personal-dmg.sh` は `LocalBuild.xcconfig` を適用してアーカイブするため、`VoiceInk/VoiceInk.local.entitlements`（`com.apple.security.cs.disable-library-validation = true` を含む）が署名に使われます。これは同梱 Python 拡張（`.so`/`.dylib`）のロードに必要な設定ですが、Apple 公証の審査や将来の Hardened Runtime 要件で警告・差し戻しが出ないか、本番公証時に `xcrun notarytool log <SUBMISSION_ID>` の警告有無を必ず確認してください。
