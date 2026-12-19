#!/usr/bin/env python3
"""Evaluate local screen-context homophone/tech-term correction (Baseline vs Naive vs Guarded).

Mirrors VoiceInk/Features/ScreenContext/ScreenContextCorrector.swift:
- Stage 1: Exact reading match with log-saturated source salience (OCR capped < 1.5)
- Stage 1.5: Local context disambiguation (adjacent tokens, compound boundaries,
  1-particle-skip collocations, sentence co-occurrence) with 5 fail-closed gates
- Tier 2: Safe phonetic mora-distance matcher (voicing, geminate, long vowel,
  palatalization, same-consonant vowel slip) guarded by length-scaled cost caps,
  mandatory context anchors, self-presence guard, script whitelist, and everyday-word guard
- Compound Katakana prefix splitting (e.g., ドッカーコンテナ -> Dockerコンテナ)
"""
import argparse
import json
import math
import re
import time
from collections import defaultdict
from dataclasses import dataclass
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
    "共有", "確認", "作成", "追加", "変更", "実行", "詳細", "概要", "一覧",
    "履歴", "通知", "開始", "終了", "名前", "日付", "情報", "状態", "戻る",
    "進む", "印刷",
}
BOUND_KANJI_SUFFIXES = set("料室量率費感者員先元前後中内外上下群書法用性")
PARTICLES_AND_AUX = {
    "の", "を", "に", "は", "が", "で", "と", "も", "へ", "や", "から", "まで",
    "より", "など", "て", "た", "だ", "です", "ます", "する", "した", "して",
    "いる", "ある", "なる", "れる", "られる", "ない", "こと", "もの", "ため",
    "よう", "ので", "のに", "けど", "けれど", "し", "か", "ね", "よ", "わ",
    "への", "での", "との", "には", "では", "とは", "から", "まで", "について",
    "ください", "します", "しました", "進めます", "行います", "書きます", "見ます",
    "始めます", "回します", "確認", "更新", "作成", "追加", "変更", "実行",
}
EVERYDAY_PROTECTED_WORDS = {
    "会議", "使用", "時間", "確認", "修正", "開発", "結果", "会社", "開始",
    "政策", "性格", "会計", "市場", "配列", "対象", "仕様", "移行", "以降",
    "検証", "供用",
}

# Semantic collocations where the spoken original word carries clear intended meaning
# (e.g. "APIの使用は許可しません", "配列処理で添字..."). When matched in the same
# spoken sentence, hold/abstain rather than auto-replacing with a homophone/phonetic neighbor.
ORIGINAL_WORD_PROTECTED_COLLOCATIONS: dict[str, set[str]] = {
    "使用": {
        "許可", "禁止", "制限", "取りやめ", "中止", "不可", "料金", "方法",
        "開始", "終了", "頻度", "回数", "継続", "再開", "停止", "控える", "控え",
    },
    "配列": {
        "添字", "要素", "インデックス", "長さ", "サイズ", "宣言", "初期化",
        "先頭", "末尾", "次元",
    },
    "以降": {"来週", "来月", "来年", "明日", "昨日", "以前", "今月", "今年"},
    "交渉": {"価格", "継続", "難航", "決裂", "成立", "開始", "条件", "先方"},
    "会議": {"定例", "参加", "開催", "議事録", "出席", "欠席", "招集"},
    "対照": {"比較", "実験", "群", "対照的"},
}

MINIMUM_SALIENCE_SCORE = 1.5
SOURCE_CONFIG = {
    "windowTitle": (2.0, 3.2),
    "focusedText": (1.5, 3.0),
    "ocrText": (0.5, 1.1),  # Strictly < MINIMUM_SALIENCE_SCORE even with repetition
}

# Offline reading table for Python-only evaluation (Swift uses macOS CFStringTokenizer).
READINGS = {
    "仕様": "しよう", "使用": "しよう", "移行": "いこう", "以降": "いこう",
    "対象": "たいしょう", "対照": "たいしょう", "回帰": "かいき", "会議": "かいぎ",
    "検証": "けんしょう", "現象": "げんしょう", "構成": "こうせい", "校正": "こうせい",
    "厚生": "こうせい", "実装": "じっそう", "実相": "じっそう", "公証": "こうしょう",
    "交渉": "こうしょう", "考証": "こうしょう", "同期": "どうき", "動機": "どうき", "制約": "せいやく",
    "製薬": "せいやく", "依存": "いぞん", "異存": "いぞん", "結合": "けつごう",
    "血合": "けつごう", "署名": "しょめい", "書名": "しょめい", "並列": "へいれつ",
    "配列": "はいれつ", "設定": "せってい", "接底": "せってい", "保存": "ほぞん",
    "保尊": "ほぞん", "表示": "ひょうじ", "氷字": "ひょうじ", "検索": "けんさく",
    "建策": "けんさく", "共有": "きょうゆう", "供用": "きょうゆう",
    "起動": "きどう", "駆動": "くどう", "会計": "かいけい", "市場": "しじょう",
    "確認": "かくにん", "確立": "かくりつ", "修正": "しゅうせい", "終戦": "しゅうせん",
    "開発": "かいはつ", "改廃": "かいはい", "結果": "けっか", "欠陥": "けっかん",
    "会社": "かいしゃ", "開始": "かいし", "政策": "せいさく", "性格": "せいかく",
    "切る": "きる", "着る": "きる", "会う": "あう", "合う": "あう",
    "木": "き", "き": "き",
    "GitHub": "ぎっとはぶ", "Docker": "どっかー", "Autokoe": "おーとこえ",
    "Claude": "くろーど", "ONNX": "おんえっくす", "Swift": "すいふと",
    "GET": "げっと", "get": "げっと", "git": "ぎっと",
}

TOKEN_RE = re.compile(
    r"[A-Za-z0-9][A-Za-z0-9_.-]*|[\u4E00-\u9FFF]{2,}|[\u4E00-\u9FFF][\u3041-\u3096](?![\u4E00-\u9FFF])|[\u4E00-\u9FFF]|[\u30A1-\u30FA\u30FC]{2,}|[\u3041-\u3096\u30FC]+"
)
SENTENCE_SPLIT_RE = re.compile(r"[。！？\n]+")

SMALL_YOON = set("ゃゅょぁぃぅぇぉ")
VOICED_MAP = {
    "が": "か", "ぎ": "き", "ぐ": "く", "げ": "け", "ご": "こ",
    "ざ": "さ", "じ": "し", "ず": "す", "ぜ": "せ", "ぞ": "そ",
    "だ": "た", "ぢ": "ち", "づ": "つ", "で": "て", "ど": "と",
    "ば": "は", "び": "ひ", "ぶ": "ふ", "べ": "へ", "ぼ": "ほ",
    "ぱ": "は", "ぴ": "ひ", "ぷ": "ふ", "ぺ": "へ", "ぽ": "ほ",
    "ゔ": "う",
}
KANA_ROW_VOWEL = {
    "あ": ("", "a"), "い": ("", "i"), "う": ("", "u"), "え": ("", "e"), "お": ("", "o"),
    "か": ("k", "a"), "き": ("k", "i"), "く": ("k", "u"), "け": ("k", "e"), "こ": ("k", "o"),
    "さ": ("s", "a"), "し": ("s", "i"), "す": ("s", "u"), "せ": ("s", "e"), "そ": ("s", "o"),
    "た": ("t", "a"), "ち": ("t", "i"), "つ": ("t", "u"), "て": ("t", "e"), "と": ("t", "o"),
    "な": ("n", "a"), "に": ("n", "i"), "ぬ": ("n", "u"), "ね": ("n", "e"), "の": ("n", "o"),
    "は": ("h", "a"), "ひ": ("h", "i"), "ふ": ("h", "u"), "へ": ("h", "e"), "ほ": ("h", "o"),
    "ま": ("m", "a"), "み": ("m", "i"), "む": ("m", "u"), "め": ("m", "e"), "も": ("m", "o"),
    "や": ("y", "a"), "ゆ": ("y", "u"), "よ": ("y", "o"),
    "ら": ("r", "a"), "り": ("r", "i"), "る": ("r", "u"), "れ": ("r", "e"), "ろ": ("r", "o"),
    "わ": ("w", "a"), "を": ("w", "o"), "ん": ("N", "N"), "っ": ("Q", "Q"), "ー": ("R", "R"),
}
YOON_VOWEL = {"ゃ": "a", "ゅ": "u", "ょ": "o", "ぁ": "a", "ぃ": "i", "ぅ": "u", "ぇ": "e", "ぉ": "o"}
NEAR_CONSONANTS = {
    frozenset(("s", "t")), frozenset(("m", "n")), frozenset(("r", "t")),
    frozenset(("h", "w")), frozenset(("k", "t")),
}


@dataclass(frozen=True)
class Mora:
    raw: str
    base_cons: str
    vowel: str
    voiced: int  # 0=plain, 1=dakuten, 2=handakuten
    palatal: bool


def kata_to_hira(text: str) -> str:
    return "".join(chr(ord(c) - 0x60) if 0x30A1 <= ord(c) <= 0x30F6 else c for c in text)


def is_pure_hiragana(text: str) -> bool:
    return bool(text) and all(0x3041 <= ord(c) <= 0x3096 or c == "ー" for c in text)


def is_pure_katakana(text: str) -> bool:
    return bool(text) and all(0x30A1 <= ord(c) <= 0x30FA or c == "ー" for c in text)


def is_pure_kanji(text: str) -> bool:
    return bool(text) and all(0x4E00 <= ord(c) <= 0x9FFF for c in text)


def is_pure_ascii(text: str) -> bool:
    return bool(text) and all(ord(c) < 128 for c in text)


def has_ascii_letter(text: str) -> bool:
    return any(("a" <= c <= "z") or ("A" <= c <= "Z") for c in text)


def is_okurigana_mixed(text: str) -> bool:
    has_k = any(0x4E00 <= ord(c) <= 0x9FFF for c in text)
    has_h = any(0x3041 <= ord(c) <= 0x3096 for c in text)
    return has_k and has_h


def script_kind(text: str) -> str:
    if is_pure_kanji(text):
        return "kanji"
    if is_pure_katakana(text):
        return "katakana"
    if is_pure_ascii(text) and has_ascii_letter(text):
        return "ascii"
    return "other"


def is_script_compatible(src: str, cand: str, tier: int) -> bool:
    sk, ck = script_kind(src), script_kind(cand)
    if sk == "kanji" and ck == "kanji":
        return True
    if sk == "katakana" and ck in ("katakana", "ascii"):
        return True
    if tier == 1 and sk == "ascii" and ck == "ascii":
        return True
    return False


def reading_of(token: str) -> str | None:
    if token in READINGS:
        return READINGS[token]
    if is_pure_katakana(token):
        return kata_to_hira(token)
    if is_pure_hiragana(token):
        return token
    return None


def to_morae(hira: str) -> list[Mora]:
    morae: list[Mora] = []
    i = 0
    n = len(hira)
    while i < n:
        ch = hira[i]
        palatal = False
        raw = ch
        if i + 1 < n and hira[i + 1] in SMALL_YOON:
            y = hira[i + 1]
            raw = ch + y
            palatal = True
            i += 2
        else:
            i += 1
        voiced = 0
        if ch in "ぱぴぷぺぽ":
            voiced = 2
        elif ch in VOICED_MAP:
            voiced = 1
        unvoiced = VOICED_MAP.get(ch, ch)
        cons, vow = KANA_ROW_VOWEL.get(unvoiced, (unvoiced, ""))
        if palatal:
            vow = YOON_VOWEL.get(raw[-1], vow)
        morae.append(Mora(raw=raw, base_cons=cons, vowel=vow, voiced=voiced, palatal=palatal))
    return morae


def mora_sub_cost(a: Mora, b: Mora) -> float:
    if a.raw == b.raw:
        return 0.0
    if a.base_cons == b.base_cons and a.vowel == b.vowel and a.palatal == b.palatal and a.voiced != b.voiced:
        return 0.25
    if a.base_cons == b.base_cons and a.voiced == b.voiced and a.palatal != b.palatal:
        return 0.35
    if a.raw == "ー" or b.raw == "ー":
        other = b if a.raw == "ー" else a
        if other.base_cons == "" and other.vowel in ("a", "i", "u", "e", "o"):
            return 0.35
    if a.base_cons == b.base_cons and a.voiced == b.voiced and a.vowel != b.vowel:
        return 0.50
    if a.vowel == b.vowel and a.vowel not in ("", "N", "Q", "R") and frozenset((a.base_cons, b.base_cons)) in NEAR_CONSONANTS:
        return 0.65
    return 1.00


def mora_ins_del_cost(m: Mora) -> float:
    if m.raw in ("ー", "っ"):
        return 0.35
    if m.base_cons == "" and m.vowel in ("i", "u"):
        return 0.55
    return 1.20


def mora_distance(r1: str, r2: str) -> tuple[float, int]:
    m1, m2 = to_morae(r1), to_morae(r2)
    n, m = len(m1), len(m2)
    L = max(n, m)
    if n == 0 or m == 0:
        return float(L) * 1.2, L
    dp = [[0.0] * (m + 1) for _ in range(n + 1)]
    for i in range(1, n + 1):
        dp[i][0] = dp[i - 1][0] + mora_ins_del_cost(m1[i - 1])
    for j in range(1, m + 1):
        dp[0][j] = dp[0][j - 1] + mora_ins_del_cost(m2[j - 1])
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            dp[i][j] = min(
                dp[i - 1][j - 1] + mora_sub_cost(m1[i - 1], m2[j - 1]),
                dp[i - 1][j] + mora_ins_del_cost(m1[i - 1]),
                dp[i][j - 1] + mora_ins_del_cost(m2[j - 1]),
            )
    return dp[n][m], L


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
    if guarded:
        if is_pure_hiragana(token) or is_okurigana_mixed(token):
            return False
        if is_pure_ascii(token):
            return len(token) >= 3 and has_ascii_letter(token)
        return len(token) >= 2 and (is_pure_kanji(token) or is_pure_katakana(token))
    return True


def is_replaceable_source(token: str, guarded: bool) -> bool:
    if not guarded:
        return True
    if is_pure_hiragana(token) or is_okurigana_mixed(token):
        return False
    if is_pure_ascii(token):
        return len(token) >= 3 and has_ascii_letter(token)
    return len(token) >= 2 and (is_pure_kanji(token) or is_pure_katakana(token))


def is_content_token(tok: str) -> bool:
    if not tok or tok in PARTICLES_AND_AUX:
        return False
    if is_pure_hiragana(tok):
        return False
    if is_pure_ascii(tok):
        return len(tok) >= 2 and has_ascii_letter(tok)
    return len(tok) >= 2


@dataclass
class SpanToken:
    surface: str
    start: int
    end: int
    parent_surface: str | None = None
    parent_start: int | None = None
    parent_end: int | None = None


def segment_text_with_spans(text: str, split_known_kanji: bool = True) -> list[SpanToken]:
    """Tokenize text with character spans; split longer kanji runs around known 2-char entries."""
    out: list[SpanToken] = []
    for m in TOKEN_RE.finditer(text):
        tok = m.group(0)
        s, e = m.start(), m.end()
        if split_known_kanji and is_pure_kanji(tok) and len(tok) > 2:
            # Find non-overlapping known 2-char kanji words inside tok
            hits: list[tuple[int, int, str]] = []
            idx = 0
            while idx < len(tok):
                matched = None
                for length in (3, 2):
                    if idx + length <= len(tok):
                        sub = tok[idx:idx + length]
                        if sub in READINGS:
                            matched = (idx, idx + length, sub)
                            break
                if matched:
                    hits.append(matched)
                    idx = matched[1]
                else:
                    idx += 1
            if hits:
                cursor = 0
                for hs, he, hsub in hits:
                    if hs > cursor:
                        out.append(SpanToken(tok[cursor:hs], s + cursor, s + hs, tok, s, e))
                    out.append(SpanToken(hsub, s + hs, s + he, tok, s, e))
                    cursor = he
                if cursor < len(tok):
                    out.append(SpanToken(tok[cursor:], s + cursor, e, tok, s, e))
                continue
        out.append(SpanToken(tok, s, e))
    return out


def is_bound_suffix_compound(tok: SpanToken, screen_full_texts: list[str], candidate: str) -> bool:
    """Protect 3-char kanji compounds ending in a 1-char bound suffix (e.g., 使用料, 会議室)
    unless the full replaced compound (e.g., 仕様料) appears verbatim on screen."""
    if tok.parent_surface is None or tok.parent_start is None:
        return False
    parent = tok.parent_surface
    rel_end = tok.end - tok.parent_start
    if is_pure_kanji(parent) and len(tok.surface) == 2 and rel_end == len(parent) - 1:
        suffix = parent[-1]
        if suffix in BOUND_KANJI_SUFFIXES:
            replaced_parent = parent[:tok.start - tok.parent_start] + candidate + parent[rel_end:]
            if not any(replaced_parent in st for st in screen_full_texts):
                return True
    return False


@dataclass
class LocalContext:
    direct_left: str | None
    direct_right: str | None
    skip_left: str | None
    skip_right: str | None
    left_char2: str | None
    right_char2: str | None
    sentence_content: frozenset[str]


def extract_local_context(text: str, tokens: list[SpanToken], idx: int) -> LocalContext:
    tok = tokens[idx]
    # Sentence bounds around tok
    sent_start = max((text.rfind(sep, 0, tok.start) for sep in "。！？\n"), default=-1) + 1
    next_seps = [p for sep in "。！？\n" if (p := text.find(sep, tok.end)) != -1]
    sent_end = min(next_seps) if next_seps else len(text)

    # Direct & 1-particle-skip left
    direct_left = skip_left = None
    left_skipped = 0
    for j in range(idx - 1, -1, -1):
        t = tokens[j]
        if t.start < sent_start:
            break
        if is_content_token(t.surface):
            if left_skipped == 0:
                direct_left = t.surface
            else:
                skip_left = t.surface
            break
        left_skipped += 1
        if left_skipped > 1:
            break

    # Direct & 1-particle-skip right
    direct_right = skip_right = None
    right_skipped = 0
    for j in range(idx + 1, len(tokens)):
        t = tokens[j]
        if t.end > sent_end:
            break
        if is_content_token(t.surface):
            if right_skipped == 0:
                direct_right = t.surface
            else:
                skip_right = t.surface
            break
        right_skipped += 1
        if right_skipped > 1:
            break

    # Non-hiragana 2-char compound boundaries touching tok
    left_chunk = text[max(sent_start, tok.start - 2):tok.start]
    right_chunk = text[tok.end:min(sent_end, tok.end + 2)]
    left_char2 = left_chunk if len(left_chunk) >= 2 and not is_pure_hiragana(left_chunk) and not any(c.isspace() for c in left_chunk) else None
    right_char2 = right_chunk if len(right_chunk) >= 2 and not is_pure_hiragana(right_chunk) and not any(c.isspace() for c in right_chunk) else None

    # Same-sentence ±3 content tokens
    sent_content: set[str] = set()
    c_left = 0
    for j in range(idx - 1, -1, -1):
        if tokens[j].start < sent_start:
            break
        if is_content_token(tokens[j].surface):
            sent_content.add(tokens[j].surface)
            c_left += 1
            if c_left >= 3:
                break
    c_right = 0
    for j in range(idx + 1, len(tokens)):
        if tokens[j].end > sent_end:
            break
        if is_content_token(tokens[j].surface):
            sent_content.add(tokens[j].surface)
            c_right += 1
            if c_right >= 3:
                break

    return LocalContext(
        direct_left=direct_left,
        direct_right=direct_right,
        skip_left=skip_left,
        skip_right=skip_right,
        left_char2=left_char2,
        right_char2=right_char2,
        sentence_content=frozenset(sent_content),
    )


def has_protected_original_collocation(src_surface: str, text: str, start: int, end: int) -> bool:
    """Hold/abstain when the spoken original word has a clear semantic collocation in its sentence."""
    collocations = ORIGINAL_WORD_PROTECTED_COLLOCATIONS.get(src_surface)
    if not collocations:
        return False
    sent_start = max(0, start - 96)
    for m in SENTENCE_SPLIT_RE.finditer(text[:start]):
        sent_start = max(sent_start, m.end())
    sent_end = min(len(text), end + 96)
    m_after = SENTENCE_SPLIT_RE.search(text[end:])
    if m_after:
        sent_end = min(sent_end, end + m_after.start())
    sentence_other = text[sent_start:start] + text[end:sent_end]
    return any(col in sentence_other for col in collocations)


def score_context_match(src: LocalContext, occs: list[LocalContext]) -> float:
    best = 0.0
    for occ in occs:
        score = 0.0
        matched_tokens: set[str] = set()
        # Left side
        if src.direct_left and (src.direct_left == occ.direct_left or src.direct_left == occ.skip_left):
            score += 3.0
            matched_tokens.add(src.direct_left)
        elif src.left_char2 and src.left_char2 == occ.left_char2:
            score += 2.2
        elif src.skip_left and (src.skip_left == occ.skip_left or src.skip_left == occ.direct_left):
            score += 2.0
            matched_tokens.add(src.skip_left)

        # Right side
        if src.direct_right and (src.direct_right == occ.direct_right or src.direct_right == occ.skip_right):
            score += 3.0
            matched_tokens.add(src.direct_right)
        elif src.right_char2 and src.right_char2 == occ.right_char2:
            score += 2.2
        elif src.skip_right and (src.skip_right == occ.skip_right or src.skip_right == occ.direct_right):
            score += 2.0
            matched_tokens.add(src.skip_right)

        # Same-sentence ±3 content co-occurrence
        shared = (src.sentence_content & occ.sentence_content) - matched_tokens
        if shared:
            score += min(1.6, 0.8 * len(shared))

        if score > best:
            best = score
    return best


@dataclass
class CandidateProfile:
    surface: str
    reading: str
    location_score: float
    ax_location_score: float
    ocr_only: bool
    ax_occurrences: list[LocalContext]
    ocr_occurrences: list[LocalContext]
    occurrences: list[LocalContext]


def build_screen_index(ctx: dict, guarded: bool) -> tuple[dict[str, dict[str, CandidateProfile]], set[str], list[str]]:
    per_surface_counts: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
    per_surface_prox: dict[str, float] = defaultdict(float)
    per_surface_ax_occs: dict[str, list[LocalContext]] = defaultdict(list)
    per_surface_ocr_occs: dict[str, list[LocalContext]] = defaultdict(list)
    per_surface_reading: dict[str, str] = {}
    all_screen_surfaces: set[str] = set()
    full_texts: list[str] = []

    for field_name in ("windowTitle", "focusedText", "ocrText"):
        text = ctx.get(field_name, "") or ""
        if not text:
            continue
        full_texts.append(text)
        tokens = segment_text_with_spans(text, split_known_kanji=True)
        text_len = max(len(text), 1)
        for idx, tok in enumerate(tokens):
            all_screen_surfaces.add(tok.surface)
            if not is_valid_candidate(tok.surface, guarded=guarded):
                continue
            r = reading_of(tok.surface)
            if not r:
                continue
            per_surface_reading[tok.surface] = r
            per_surface_counts[tok.surface][field_name] += 1
            if field_name == "focusedText":
                # Proximity bonus up to 0.4 near the end (cursor position)
                prox = 0.4 * (tok.end / text_len)
                if prox > per_surface_prox[tok.surface]:
                    per_surface_prox[tok.surface] = prox
            loc_ctx = extract_local_context(text, tokens, idx)
            if field_name == "ocrText":
                per_surface_ocr_occs[tok.surface].append(loc_ctx)
            else:
                per_surface_ax_occs[tok.surface].append(loc_ctx)

    by_reading: dict[str, dict[str, CandidateProfile]] = defaultdict(dict)
    for surface, counts in per_surface_counts.items():
        r = per_surface_reading[surface]
        title_s = focused_s = ocr_s = 0.0
        if counts["windowTitle"] > 0:
            w, cap = SOURCE_CONFIG["windowTitle"]
            title_s = min(cap, w * (1.0 + 0.35 * math.log(counts["windowTitle"]))) if guarded else w * counts["windowTitle"]
        if counts["focusedText"] > 0:
            w, cap = SOURCE_CONFIG["focusedText"]
            focused_s = min(cap, w * (1.0 + 0.35 * math.log(counts["focusedText"])) + per_surface_prox[surface]) if guarded else w * counts["focusedText"]
        if counts["ocrText"] > 0:
            w, cap = SOURCE_CONFIG["ocrText"]
            ocr_s = min(cap, w * (1.0 + 0.35 * math.log(counts["ocrText"]))) if guarded else w * counts["ocrText"]
        ax_score = title_s + focused_s
        total_loc = ax_score + ocr_s
        ax_occs = per_surface_ax_occs[surface]
        ocr_occs = per_surface_ocr_occs[surface]
        by_reading[r][surface] = CandidateProfile(
            surface=surface,
            reading=r,
            location_score=total_loc,
            ax_location_score=ax_score,
            ocr_only=(ax_score == 0.0 and ocr_s > 0.0),
            ax_occurrences=ax_occs,
            ocr_occurrences=ocr_occs,
            occurrences=ax_occs + ocr_occs,
        )
    return by_reading, all_screen_surfaces, full_texts


def resolve_stage1_5(
    src_surface: str,
    src_ctx: LocalContext,
    candidates: dict[str, CandidateProfile],
) -> str | None:
    """5 fail-closed gates for multi-candidate homophone disambiguation.

    Positive promotion uses AX/Title salience & context exclusively so background OCR
    can never amplify or launder a replacement candidate. OCR still participates
    defensively for source-context protection and rival conflict detection.
    """
    scored: list[tuple[str, float, float, float, float, float, CandidateProfile]] = []
    for surf, prof in candidates.items():
        ax_ctx_s = score_context_match(src_ctx, prof.ax_occurrences)
        all_ctx_s = score_context_match(src_ctx, prof.occurrences)
        ax_total = prof.ax_location_score + ax_ctx_s
        def_total = prof.location_score + all_ctx_s
        scored.append((surf, ax_total, prof.ax_location_score, ax_ctx_s, def_total, all_ctx_s, prof))
    scored.sort(key=lambda x: (x[1], x[3], x[2]), reverse=True)
    if len(scored) < 2:
        return None

    c1_surf, c1_tot, c1_loc, c1_ctx, _, _, c1_prof = scored[0]
    c2_surf, _, _, _, c2_def_tot, c2_def_ctx, c2_prof = scored[1]

    # Gate 1: Salience (AX/Title only)
    if c1_loc < MINIMUM_SALIENCE_SCORE:
        return None

    # Gate 2: Source-context protection (protect source when it has a Strong Anchor)
    src_present = src_surface in candidates
    if src_present:
        src_ctx_score = score_context_match(src_ctx, candidates[src_surface].occurrences)
        if src_ctx_score >= 2.0:
            return None

    # Gate 5: Bidirectional conflict guard (defensive: includes rival OCR context)
    if c1_ctx >= 2.0 and c2_def_ctx >= 2.0:
        return None

    # Gate 3 & 4: Evidence sufficiency + margin/ratio (c1 uses AX/Title only; c2 uses defensive total)
    if c1_ctx >= 2.0:
        if (c1_ctx - c2_def_ctx) >= 2.0 and (c1_tot - c2_def_tot) >= 1.8 and (c1_tot / max(c2_def_tot, 0.5)) >= 1.4:
            return c1_surf
        return None

    # Case B: source not on screen, dominant AX/title vs OCR-only runner-up
    if not src_present and c1_prof.ax_location_score >= 3.0 and c2_prof.ocr_only:
        if (c1_tot - c2_def_tot) >= 1.8 and (c1_tot / max(c2_def_tot, 0.5)) >= 1.5:
            return c1_surf

    return None


def resolve_tier2_phonetic(
    src_surface: str,
    src_reading: str,
    src_ctx: LocalContext,
    by_reading: dict[str, dict[str, CandidateProfile]],
    all_screen_surfaces: set[str],
    allow_unanchored_self_override: bool = False,
    self_in_ax: bool = False,
) -> str | None:
    """Safe phonetic mora-distance matcher (runs when Tier 1 has 0 hits, or unanchored self hit)."""
    # Guard 1: Self-Presence Guard
    if src_surface in all_screen_surfaces and not allow_unanchored_self_override:
        return None

    is_everyday = src_surface in EVERYDAY_PROTECTED_WORDS
    qualifying: list[tuple[str, float, float]] = []

    for r_cand, profs in by_reading.items():
        if r_cand == src_reading:
            continue
        cost, L = mora_distance(src_reading, r_cand)
        if L < 3:
            continue
        if L == 3 and cost > 0.50:
            continue
        if L == 4 and cost > 0.65:
            continue
        if L >= 5 and (cost > 1.00 or (cost / L) > 0.22):
            continue

        for surf, prof in profs.items():
            if surf == src_surface:
                continue
            if not is_script_compatible(src_surface, surf, tier=2):
                continue
            # Positive promotion uses AX/Title salience and context exclusively
            ax_loc = prof.ax_location_score
            ctx_s = score_context_match(src_ctx, prof.ax_occurrences)
            # Overriding a self-present screen token requires strict multi-anchor evidence when in AX/Title
            if allow_unanchored_self_override:
                min_override_ctx = 3.5 if self_in_ax else 3.0
                if ctx_s < min_override_ctx:
                    continue
            # Everyday words always require Strong Anchor
            if is_everyday and ctx_s < 2.0:
                continue
            # Long katakana compound internal-anchor: same-length voicing/dakuten slip only
            # (blocks length-changing long-vowel 'ー' insertions like スーパーモデル -> スーパーモデルー)
            long_kata_internal_anchor = (
                is_pure_katakana(src_surface)
                and is_pure_katakana(surf)
                and len(src_surface) == len(surf)
                and L >= 7
                and cost <= 0.25
                and (cost / L) <= 0.05
            )
            if L == 3:
                if ax_loc < 2.0 or ctx_s < 2.0:
                    continue
            elif L == 4:
                if ctx_s >= 2.0:
                    if ax_loc < 1.5:
                        continue
                elif ctx_s >= 0.8:
                    if ax_loc < 2.0:
                        continue
                else:
                    continue
            else:  # L >= 5
                if ax_loc < 1.5:
                    continue
                if ctx_s < 0.8 and not long_kata_internal_anchor:
                    continue
            qualifying.append((surf, cost, ax_loc + ctx_s))

    # Fail-closed on ambiguity: require exactly 1 qualifying candidate
    if len(qualifying) == 1:
        return qualifying[0][0]
    return None


def resolve_katakana_prefix_split(
    src_surface: str,
    src_reading: str,
    by_reading: dict[str, dict[str, CandidateProfile]],
) -> tuple[str, int] | None:
    """Split contiguous katakana compound when a unique high-salience AX/Title prefix matches."""
    if not is_pure_katakana(src_surface) or len(src_surface) < 4:
        return None
    exact_matches: set[tuple[str, int]] = set()
    phonetic_matches: set[tuple[str, int]] = set()
    for r_cand, profs in by_reading.items():
        if len(r_cand) < 3:
            continue
        # 1. Exact prefix match (AX/Title salience only)
        if src_reading.startswith(r_cand) and len(src_reading) - len(r_cand) >= 2:
            for surf, prof in profs.items():
                if prof.ax_location_score < MINIMUM_SALIENCE_SCORE:
                    continue
                if script_kind(surf) not in ("ascii", "katakana"):
                    continue
                if surf != src_surface[:len(r_cand)]:
                    exact_matches.add((surf, len(r_cand)))
            continue
        # 2. Phonetic prefix match guarded by exact right-adjacent suffix in AX/Title
        for surf, prof in profs.items():
            if prof.ax_location_score < MINIMUM_SALIENCE_SCORE:
                continue
            if script_kind(surf) not in ("ascii", "katakana"):
                continue
            for occ in prof.ax_occurrences:
                right_tok = occ.direct_right
                if not right_tok or not is_pure_katakana(right_tok) or len(right_tok) < 3:
                    continue
                if src_surface.endswith(right_tok) and len(src_surface) > len(right_tok) + 2:
                    prefix_surf = src_surface[:-len(right_tok)]
                    prefix_read = kata_to_hira(prefix_surf)
                    cost, L = mora_distance(prefix_read, r_cand)
                    if L >= 3 and cost <= 0.50 and surf != prefix_surf:
                        phonetic_matches.add((surf, len(prefix_surf)))

    if len(exact_matches) == 1:
        return next(iter(exact_matches))
    if not exact_matches and len(phonetic_matches) == 1:
        return next(iter(phonetic_matches))
    return None


def apply_correction(asr: str, ctx: dict, mode: str) -> str:
    if mode == "baseline":
        return asr
    guarded = mode == "guarded"
    if guarded and is_blocked_privacy(ctx):
        return asr

    by_reading, all_screen_surfaces, full_texts = build_screen_index(ctx, guarded=guarded)
    if not by_reading:
        return asr

    tokens = segment_text_with_spans(asr, split_known_kanji=True)
    replacements: list[tuple[int, int, str]] = []

    for idx, tok in enumerate(tokens):
        if not is_replaceable_source(tok.surface, guarded=guarded):
            continue
        r = reading_of(tok.surface)
        if not r:
            continue
        if guarded and has_protected_original_collocation(tok.surface, asr, tok.start, tok.end):
            continue

        chosen: str | None = None
        rep_start, rep_end = tok.start, tok.end
        src_ctx = extract_local_context(asr, tokens, idx)

        if r in by_reading:
            cand_map = by_reading[r]
            if not guarded:
                best_surf = max(cand_map.values(), key=lambda p: p.location_score).surface
                if best_surf != tok.surface:
                    chosen = best_surf
            else:
                compat = {s: p for s, p in cand_map.items() if is_script_compatible(tok.surface, s, tier=1)}
                if len(compat) == 1:
                    only_surf, only_prof = next(iter(compat.items()))
                    if only_surf != tok.surface and only_prof.ax_location_score >= MINIMUM_SALIENCE_SCORE:
                        chosen = only_surf
                    elif (
                        only_surf == tok.surface
                        and score_context_match(src_ctx, only_prof.occurrences) < 2.0
                    ):
                        c = resolve_tier2_phonetic(
                            tok.surface, r, src_ctx, by_reading, all_screen_surfaces,
                            allow_unanchored_self_override=True,
                            self_in_ax=(only_prof.ax_location_score > 0.0),
                        )
                        if c and c != tok.surface:
                            chosen = c
                elif len(compat) > 1:
                    c = resolve_stage1_5(tok.surface, src_ctx, compat)
                    if c and c != tok.surface:
                        chosen = c
        elif guarded:
            # Tier 2 phonetic mora-distance matcher (only when Tier 1 had 0 hits)
            c = resolve_tier2_phonetic(tok.surface, r, src_ctx, by_reading, all_screen_surfaces)
            if c and c != tok.surface:
                chosen = c
            else:
                # Compound katakana prefix splitting (e.g., ドッカーコンテナ -> Dockerコンテナ)
                split_hit = resolve_katakana_prefix_split(tok.surface, r, by_reading)
                if split_hit:
                    chosen, prefix_len = split_hit
                    rep_end = tok.start + prefix_len

        if chosen and guarded and is_bound_suffix_compound(tok, full_texts, chosen):
            continue

        if chosen and chosen != asr[rep_start:rep_end]:
            replacements.append((rep_start, rep_end, chosen))

    if not replacements:
        return asr

    # Sort and apply non-overlapping replacements from right to left
    replacements.sort(key=lambda x: x[0])
    filtered: list[tuple[int, int, str]] = []
    last_end = -1
    for s, e, rep in replacements:
        if s >= last_end:
            filtered.append((s, e, rep))
            last_end = e

    out = asr
    for s, e, rep in reversed(filtered):
        out = out[:s] + rep + out[e:]
    return out


def evaluate(fixture_path: Path) -> dict:
    cases = json.loads(fixture_path.read_text(encoding="utf-8"))["cases"]
    summary = {}
    for mode in ("baseline", "naive", "guarded"):
        pos_total = pos_ok = neg_total = neg_over = 0
        failures = []
        by_category: dict[str, dict[str, int]] = defaultdict(lambda: {"ok": 0, "total": 0})
        t0 = time.perf_counter()
        for c in cases:
            out = apply_correction(c["asr"], c["context"], mode)
            ok = out == c["expected"]
            by_category[c["category"]]["total"] += 1
            if ok:
                by_category[c["category"]]["ok"] += 1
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
            "positive_rate": round(pos_ok / pos_total, 4) if pos_total else 0.0,
            "negative_overcorrections": neg_over, "negative_total": neg_total,
            "negative_overcorrection_rate": round(neg_over / neg_total, 4) if neg_total else 0.0,
            "overall_correct": total_ok, "overall_total": total,
            "overall_rate": round(total_ok / total, 4) if total else 0.0,
            "latency_ms_per_case": round(elapsed_ms / total, 4) if total else 0.0,
            "by_category": dict(by_category),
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
