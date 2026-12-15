#!/usr/bin/env python3
"""Evaluate local screen-context homophone/tech-term correction (Baseline vs Naive vs Guarded)."""
import argparse
import json
import re
import time
from collections import defaultdict
from pathlib import Path

SENSITIVE_BUNDLE_IDS = {
    "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password",
    "com.agilebits.onepassword7", "com.bitwarden.desktop", "org.keepassxc.keepassxc",
    "com.dashlane.Dashlane", "com.lastpass.LastPass", "com.apple.SecurityAgent",
    "com.apple.systempreferences",
}
PRIVATE_TITLE_MARKERS = ("private", "incognito", "inprivate", "プライベート", "シークレット")
UI_CHROME_STOPLIST = {
    "設定", "保存", "表示", "編集", "検索", "ファイル", "キャンセル", "閉じる",
    "ヘルプ", "ウィンドウ", "フィルタ", "更新", "削除", "新規", "完了",
}

# Offline reading table for Python-only evaluation (Swift uses macOS CFStringTokenizer).
READINGS = {
    "仕様": "しよう", "使用": "しよう", "移行": "いこう", "以降": "いこう",
    "対象": "たいしょう", "対照": "たいしょう", "回帰": "かいき", "会議": "かいぎ",
    "検証": "けんしょう", "現象": "げんしょう", "構成": "こうせい", "校正": "こうせい",
    "実装": "じっそう", "実相": "じっそう", "公証": "こうしょう", "交渉": "こうしょう",
    "同期": "どうき", "動機": "どうき", "制約": "せいやく", "製薬": "せいやく",
    "依存": "いぞん", "異存": "いぞん", "結合": "けつごう", "血合": "けつごう",
    "署名": "しょめい", "書名": "しょめい", "並列": "へいれつ", "配列": "はいれつ",
    "設定": "せってい", "接底": "せってい", "保存": "ほぞん", "保尊": "ほぞん",
    "表示": "ひょうじ", "氷字": "ひょうじ", "検索": "けんさく", "建策": "けんさく",
    "木": "き", "き": "き",
    "GitHub": "ぎっとはぶ", "Docker": "どっかー", "Autokoe": "おーとこえ",
    "Claude": "くろーど", "ONNX": "おんえっくす", "Swift": "すいふと",
}
# Near-homophone reading aliases (voiced/unvoiced or ASR confusions)
READING_ALIASES = {
    "かいぎ": "かいき", "げんしょう": "けんしょう", "はいれつ": "へいれつ",
}

TOKEN_RE = re.compile(r"[A-Za-z][A-Za-z0-9_.-]{1,}|[\u4E00-\u9FFF]{1,}|[\u30A1-\u30FA\u30FC]{2,}|[\u3041-\u3096\u30FC]+")


def kata_to_hira(text: str) -> str:
    out = []
    for ch in text:
        code = ord(ch)
        if 0x30A1 <= code <= 0x30F6:
            out.append(chr(code - 0x60))
        else:
            out.append(ch)
    return "".join(out)


def reading_of(token: str) -> str | None:
    if token in READINGS:
        r = READINGS[token]
        return READING_ALIASES.get(r, r)
    if all(0x30A1 <= ord(c) <= 0x30FA or c == "ー" for c in token):
        r = kata_to_hira(token)
        return READING_ALIASES.get(r, r)
    if all(0x3041 <= ord(c) <= 0x3096 or c == "ー" for c in token):
        return READING_ALIASES.get(token, token)
    return None


def is_blocked_privacy(ctx: dict) -> bool:
    if ctx.get("isSecureInput", False):
        return True
    if ctx.get("bundleIdentifier", "") in SENSITIVE_BUNDLE_IDS:
        return True
    title = ctx.get("windowTitle", "").lower()
    return any(m in title for m in PRIVATE_TITLE_MARKERS)


def is_valid_candidate(token: str, guarded: bool) -> bool:
    if guarded and token in UI_CHROME_STOPLIST:
        return False
    is_ascii = all(ord(c) < 128 for c in token)
    is_hira = all(0x3041 <= ord(c) <= 0x3096 or c == "ー" for c in token)
    if guarded:
        if is_hira:
            return False
        if is_ascii and len(token) < 3:
            return False
        if not is_ascii and len(token) < 2:
            return False
    return True


def extract_candidates(ctx: dict, guarded: bool) -> dict[str, dict[str, float]]:
    weights = [
        (ctx.get("windowTitle", ""), 2.0),
        (ctx.get("focusedText", ""), 1.5),
        (ctx.get("ocrText", ""), 0.5),
    ]
    by_reading: dict[str, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    for text, w in weights:
        if not text:
            continue
        for tok in TOKEN_RE.findall(text):
            # Also extract known 2-char kanji compounds inside longer kanji runs
            sub_tokens = [tok]
            if all(0x4E00 <= ord(c) <= 0x9FFF for c in tok) and len(tok) > 2:
                for k in READINGS:
                    if len(k) >= 2 and k in tok:
                        sub_tokens.append(k)
            for st in sub_tokens:
                if not is_valid_candidate(st, guarded=guarded):
                    continue
                r = reading_of(st)
                if r:
                    by_reading[r][st] += w
    return by_reading


def apply_correction(asr: str, ctx: dict, mode: str) -> str:
    if mode == "baseline":
        return asr
    guarded = mode == "guarded"
    if guarded and is_blocked_privacy(ctx):
        return asr
    by_reading = extract_candidates(ctx, guarded=guarded)
    if not by_reading:
        return asr

    result = asr
    for tok in TOKEN_RE.findall(asr):
        sub_tokens = [tok]
        if all(0x4E00 <= ord(c) <= 0x9FFF for c in tok) and len(tok) > 2:
            for k in READINGS:
                if len(k) >= 2 and k in tok:
                    sub_tokens.append(k)
        for st in sub_tokens:
            if guarded and all(0x3041 <= ord(c) <= 0x3096 or c == "ー" for c in st):
                continue
            r = reading_of(st)
            if not r or r not in by_reading:
                continue
            cand_scores = by_reading[r]
            if guarded and len(cand_scores) > 1:
                continue  # Ambiguity abstention
            best_term, best_score = max(cand_scores.items(), key=lambda kv: kv[1])
            if best_term == st:
                continue
            if guarded and best_score < 1.5:
                continue  # Salience gate: suppress single low-weight background OCR hits
            result = result.replace(st, best_term, 1)
    return result


def evaluate(fixture_path: Path) -> dict:
    cases = json.loads(fixture_path.read_text(encoding="utf-8"))["cases"]
    summary = {}
    for mode in ("baseline", "naive", "guarded"):
        pos_total = pos_ok = neg_total = neg_over = 0
        failures = []
        t0 = time.perf_counter()
        for c in cases:
            out = apply_correction(c["asr"], c["context"], mode)
            ok = out == c["expected"]
            if c["group"] == "positive":
                pos_total += 1
                if ok:
                    pos_ok += 1
                else:
                    failures.append({"id": c["id"], "category": c["category"], "asr": c["asr"], "out": out, "expected": c["expected"]})
            else:
                neg_total += 1
                if not ok:
                    neg_over += 1
                    failures.append({"id": c["id"], "category": c["category"], "asr": c["asr"], "out": out, "expected": c["expected"]})
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        total = pos_total + neg_total
        total_ok = pos_ok + (neg_total - neg_over)
        summary[mode] = {
            "positive_correct": pos_ok, "positive_total": pos_total,
            "positive_rate": round(pos_ok / pos_total, 4),
            "negative_overcorrections": neg_over, "negative_total": neg_total,
            "negative_overcorrection_rate": round(neg_over / neg_total, 4),
            "overall_correct": total_ok, "overall_total": total,
            "overall_rate": round(total_ok / total, 4),
            "latency_ms_per_case": round(elapsed_ms / total, 4),
            "failures": failures,
        }
    return summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", type=Path, default=Path(__file__).resolve().parents[1] / "Tests/fixtures/screen_context_eval.json")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    summary = evaluate(args.fixture)
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        return
    print(f"{'Mode':<10} {'Positive':>12} {'Overcorr(Neg)':>15} {'Overall':>12} {'ms/case':>10}")
    for mode in ("baseline", "naive", "guarded"):
        s = summary[mode]
        print(
            f"{mode:<10} "
            f"{s['positive_correct']:>2}/{s['positive_total']} ({s['positive_rate']*100:5.1f}%) "
            f"{s['negative_overcorrections']:>2}/{s['negative_total']} ({s['negative_overcorrection_rate']*100:5.1f}%)   "
            f"{s['overall_correct']:>2}/{s['overall_total']} ({s['overall_rate']*100:5.1f}%) "
            f"{s['latency_ms_per_case']:>8.4f}"
        )
    for mode in ("naive", "guarded"):
        fails = summary[mode]["failures"]
        print(f"\n[{mode}] failures ({len(fails)}):")
        for f in fails:
            print(f"  - {f['id']} ({f['category']}): {f['asr']} -> {f['out']} (expected: {f['expected']})")


if __name__ == "__main__":
    main()
