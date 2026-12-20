#!/usr/bin/env bash
set -euo pipefail

# Packages a built Autokoe.app with its license, third-party notices and the
# corresponding source archive (CorrespondingSource.tar.gz), plus a source link.
APP_PATH="${1:-${AUTOKOE_APP_PATH:-${VOICEINK_APP_PATH:-$HOME/Downloads/Autokoe.app}}}"
OUTPUT_DIR="${2:-${AUTOKOE_DMG_OUTPUT:-${VOICEINK_DMG_OUTPUT:-$HOME/Downloads/Autokoe-dmg}}}"

if [[ ! -d "$APP_PATH" ]]; then
    echo "error: app not found: $APP_PATH" >&2
    exit 1
fi

PLIST="$APP_PATH/Contents/Info.plist"
if [[ ! -f "$PLIST" ]]; then
    echo "error: Info.plist not found: $PLIST" >&2
    exit 1
fi
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$PLIST")
if [[ "$BUNDLE_ID" != "com.ryoyayahagi.Autokoe" ]]; then
    echo "error: unexpected CFBundleIdentifier: $BUNDLE_ID (expected com.ryoyayahagi.Autokoe)" >&2
    exit 1
fi
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")

mkdir -p "$OUTPUT_DIR"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/autokoe-dmg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ditto "$APP_PATH" "$STAGE/Autokoe.app"
cp "$REPO_ROOT/LICENSE" "$STAGE/LICENSE.txt"
cp "$REPO_ROOT/NOTICE" "$STAGE/NOTICE.txt"
DISTRIBUTION="${AUTOKOE_DISTRIBUTION_DIR:-${VOICEINK_DISTRIBUTION_DIR:-$OUTPUT_DIR/distribution}}"
for required in Licenses CorrespondingSource.tar.gz DEPENDENCIES.json LOCAL_HAAS_RUNTIME.json LOCAL_HAAS_REQUIREMENTS.txt 第三者ソフトウェアの告知.md ソースの利用方法.md SHA256SUMS; do
    if [[ ! -e "$DISTRIBUTION/$required" ]]; then
        echo "error: distribution support missing: $required (run scripts/prepare-distribution.py)" >&2
        exit 1
    fi
    ditto "$DISTRIBUTION/$required" "$STAGE/$required"
done
COMMIT=$(git -C "$REPO_ROOT" rev-parse HEAD)
cat > "$STAGE/Source Code.txt" <<SOURCE
Autokoe $VERSION ($BUILD)
Source: https://github.com/RyoyaYahagi/Autokoe/tree/$COMMIT
Source archive: https://github.com/RyoyaYahagi/Autokoe/archive/$COMMIT.tar.gz
ライセンス: GNU GPL version 3（LICENSE.txt）。
対応ソースと依存ソース: CorrespondingSource.tar.gz
依存物のライセンス原文: Licenses
詳しい案内: ソースの利用方法.md、第三者ソフトウェアの告知.md
HaaS-ja v1.5の実行環境を同梱し、初回に取得するモデルはHaaS-ja v1.5のみです。Horizonモデルは取得しません。
SOURCE
xattr -cr "$STAGE/Autokoe.app"
ln -s /Applications "$STAGE/Applications"

VERSIONED="$OUTPUT_DIR/Autokoe-$VERSION-$BUILD.dmg"
STABLE="$OUTPUT_DIR/Autokoe.dmg"
rm -f "$VERSIONED" "$STABLE"

hdiutil create -quiet -volname "Autokoe" -srcfolder "$STAGE" -ov -format UDZO "$VERSIONED"

DMG_SIGN_IDENTITY="${AUTOKOE_DMG_SIGN_IDENTITY:-${VOICEINK_DMG_SIGN_IDENTITY:-}}"
if [[ -n "$DMG_SIGN_IDENTITY" ]]; then
    codesign --force --timestamp --sign "$DMG_SIGN_IDENTITY" "$VERSIONED" >/dev/null
    codesign --verify --verbose=2 "$VERSIONED"
fi

# Stable filename for sharing the latest locally packaged build.
cp "$VERSIONED" "$STABLE"
(cd "$OUTPUT_DIR" && shasum -a 256 "$(basename "$VERSIONED")" "$(basename "$STABLE")" > SHA256SUMS)

echo "$VERSIONED"
