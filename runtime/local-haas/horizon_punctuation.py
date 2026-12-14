"""Insert Japanese punctuation into original text using a local Horizon ONNX model.

No model code is executed and no download occurs at runtime. Original characters,
including existing punctuation and whitespace, are copied without modification.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import threading

CJK = re.compile(r'[぀-ヿ㐀-鿿豈-﫿]')
KATAKANA = re.compile(r'[ァ-ヶー]')
MARKS = re.compile(r'[.,;:!?。，、；：！？؟،¿¡…।॥۔።፣፧]')
OUTPUT_MARKS = {'.': '。', ',': '、', '?': '？', ':': '：', '-': '——'}

# Horizon is trained mostly on written prose; gating low-confidence mid-sentence periods
# avoids choppy breaks in spoken Japanese without suppressing clear sentence boundaries.
PERIOD_MIN_PROB = 0.65
COMMA_FALLBACK_MIN_PROB = 0.20
FINAL_PERIOD_RESCUE_MIN_CHARS = 18
FINAL_PERIOD_RESCUE_MIN_PROB = 0.20
DENSE_COMMA_MIN_GAP = 4
DENSE_COMMA_MIN_PROB = 0.75
CHUNK_TOKENS = 400
OVERLAP_TOKENS = 50

_NO_PERIOD_BEFORE = frozenset('ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶー・々ゝゞヽヾ')
_NO_PERIOD_AFTER = frozenset('「『（([【〈《〔｛“っッをへ・／/&＆＋+＝=〜～‐-—:')
_CLOSING_BRACKETS = frozenset('」』）】〉》〕)')
_TERMINAL_MARKS = frozenset('.!?。！？')
_ASCII_ALNUM = re.compile(r'[A-Za-z0-9]')
_STRUCTURED_SPAN = re.compile(
    r'https?://[^\s、。！？「」『』（）()\[\]【】]+(?<![.,;:!?])'
    r'|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
    r'|v?\d+(?:[.,:]\d+)+'
    r'|[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+'
)
_STANDALONE_URL_OR_EMAIL = re.compile(
    r'https?://[^\s、。！？「」『』（）()\[\]【】]+(?<![.,;:!?])'
    r'|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
)
_AUX_VERBS_AFTER_TE = (
    'いる', 'いた', 'いて', 'いま', 'ある', 'あった', 'あり',
    'おく', 'おいた', 'おいて', 'おき',
    'みる', 'みた', 'みて', 'みま',
    'くる', 'きた', 'きて', 'きま',
    'いく', 'いった', 'いって', 'いき',
    'しまう', 'しまった', 'しまって', 'しまい',
    'ほしい', 'ください', 'くださっ',
    'もらう', 'もらった', 'もらって', 'もらい',
    'あげる', 'あげた', 'あげて', 'あげま',
    'くれる', 'くれた', 'くれて', 'くれま',
    'いただく', 'いただいた', 'いただいて', 'いただき',
    'おり', 'おる',
)
_DEMOTE_COMMA_BEFORE = (
    'けれども', 'けれど', 'けど', 'ので', 'のに', 'ながら', 'つつ',
)
_NO_PERIOD_BEFORE_FUNC = (
    'という', 'といった', 'とのこと', 'として', 'について', 'にとって', 'に対して',
    'によって', 'において', 'ってば', 'ってこと', 'みたいに', 'みたいな',
    'らしい', 'ばかり', 'くらい', 'ぐらい', 'など', 'とか', 'かも', 'はず', 'べき',
)
_QUOTE_TO_FOLLOW = (
    '思', '言', '聞', '感', '伝', '書', '見', '知',
    'いう', 'いっ', 'おも', 'する', 'なる', 'なっ',
)
_FORMAL_NOUN_PARTICLES = re.compile(
    r'^(?:こと|もの|とき|ところ|ため|よう|はず|わけ|つもり|ほう|まま|うち|あいだ|とおり|せい|おかげ)'
    r'(?:が|を|に|で|は|も|の|と|へ|から|まで|です|だ|な)'
)
_SENTENCE_FINAL_PARTICLES = re.compile(
    r'^(?:よね|かな|っけ|ね|よ|わ|な|ぜ|ぞ|さ|か)(?:$|[\s、。！？,.!?)」』）】〉》〕])'
)
_PARTICLES_AFTER_BRACKET = (
    'という', 'といった', 'って', 'から', 'まで', 'など', 'とか',
    'と', 'の', 'は', 'が', 'を', 'に', 'で', 'へ', 'も', 'や',
)
_BULLET_PREFIX = re.compile(r'(?:^|\s)(?:\d{1,2}|[①-⑳]|[・\-*])$')
_POST_ASCII_PARTICLES = frozenset('をへがのにでとはも')
_NO_COMMA_AFTER_ADNOMINAL = ('いろいろな', 'いろんな', 'そういう', 'こういう', 'ああいう', 'どういう')


def _protected_spans(text):
    return [(m.start(), m.end()) for m in _STRUCTURED_SPAN.finditer(text)]


def _in_span_interior(pos, spans):
    for start, end in spans:
        if start < pos < end:
            return True
        if start >= pos:
            break
    return False


def prepare(text):
    spans = _protected_spans(text)
    span_idx = 0
    chars = []
    positions = []
    pending_space = None
    for i, char in enumerate(text):
        while span_idx < len(spans) and spans[span_idx][1] <= i:
            span_idx += 1
        if char.isspace():
            if chars and pending_space is None:
                pending_space = i
            continue
        in_span = span_idx < len(spans) and spans[span_idx][0] <= i < spans[span_idx][1]
        numeric = char in '.,:' and 0 < i < len(text)-1 and text[i-1].isdigit() and text[i+1].isdigit()
        if (in_span and char in '.,:') or numeric or not MARKS.fullmatch(char):
            if pending_space is not None:
                # Collapse newlines/repeated whitespace to a single space to match Horizon's input distribution.
                chars.append(' ')
                positions.append(pending_space)
                pending_space = None
            chars.append(char)
            positions.append(i)
    return ''.join(chars), positions


def _period_action(cleaned, end, protected_spans=None):
    prev_ch = cleaned[end - 1]
    if end >= len(cleaned):
        # Incomplete trailing particles/open brackets and standalone URLs should not receive a forced period.
        if prev_ch in _NO_PERIOD_AFTER or _STANDALONE_URL_OR_EMAIL.fullmatch(cleaned):
            return 'suppress'
        return 'allow'
    if protected_spans is None:
        protected_spans = _protected_spans(cleaned)
    if _in_span_interior(end, protected_spans):
        return 'suppress'
    next_ch = cleaned[end]
    if next_ch in _NO_PERIOD_BEFORE or prev_ch in _NO_PERIOD_AFTER:
        return 'suppress'
    if KATAKANA.fullmatch(prev_ch) and KATAKANA.fullmatch(next_ch):
        return 'suppress'
    if next_ch.isspace():
        after_space = cleaned[end:].lstrip()
        if _BULLET_PREFIX.search(cleaned[max(0, end - 4):end]):
            return 'suppress'
        if after_space and _ASCII_ALNUM.fullmatch(prev_ch):
            if _ASCII_ALNUM.fullmatch(after_space[0]) or after_space[0] in _POST_ASCII_PARTICLES:
                return 'suppress'
    right = cleaned[end:end + 8].lstrip()
    if not right:
        return 'allow'
    if prev_ch in _CLOSING_BRACKETS and right.startswith(_PARTICLES_AFTER_BRACKET):
        return 'suppress'
    if prev_ch in 'てで' and cleaned[end:end + 6].startswith(_AUX_VERBS_AFTER_TE):
        return 'suppress'
    if right.startswith(_DEMOTE_COMMA_BEFORE):
        return 'demote_comma'
    if right.startswith(_NO_PERIOD_BEFORE_FUNC):
        return 'suppress'
    if right.startswith('と') and right[1:].startswith(_QUOTE_TO_FOLLOW):
        return 'suppress'
    if prev_ch not in _CLOSING_BRACKETS and _SENTENCE_FINAL_PARTICLES.match(right):
        return 'suppress'
    if cleaned[max(0, end - 2):end] not in ('です', 'ます') and _FORMAL_NOUN_PARTICLES.match(right):
        return 'suppress'
    return 'allow'


def _can_insert_period(cleaned, end):
    return _period_action(cleaned, end) == 'allow'


def _can_insert_comma(cleaned, end):
    if end >= len(cleaned):
        return False
    left = cleaned[max(0, end - 5):end]
    if left.endswith(_NO_COMMA_AFTER_ADNOMINAL):
        return False
    return True


def insert_predictions(text, cleaned, positions, labels):
    protected_spans = _protected_spans(cleaned)
    insertions = {}
    for end, label in sorted(labels.items()):
        if label == '0':
            continue
        if label not in OUTPUT_MARKS or not 0 < end <= len(positions):
            raise ValueError('Invalid punctuation prediction')
        if not (end == len(cleaned) or cleaned[end].isspace() or CJK.match(cleaned[end-1])):
            continue
        if label == '.' and _period_action(cleaned, end, protected_spans) != 'allow':
            continue
        if label == ',' and not _can_insert_comma(cleaned, end):
            continue
        at = positions[end-1] + 1
        # Do not insert a mark across an existing mark, even when separated by whitespace.
        lookahead = at
        while lookahead < len(text) and text[lookahead].isspace():
            lookahead += 1
        if lookahead < len(text) and MARKS.fullmatch(text[lookahead]):
            continue
        # Avoid doubling a terminal mark already present inside closing brackets (e.g., 「テスト。」).
        if label == '.':
            lookbehind = at - 1
            while lookbehind >= 0 and (text[lookbehind].isspace() or text[lookbehind] in _CLOSING_BRACKETS):
                lookbehind -= 1
            if lookbehind >= 0 and text[lookbehind] in _TERMINAL_MARKS:
                continue
        insertions[at] = OUTPUT_MARKS[label]
    return ''.join(char + insertions.get(i+1, '') for i, char in enumerate(text))


def _optimized_cache_path(directory, model_path, ort_version):
    stat = model_path.stat()
    fingerprint = f'{stat.st_size}:{stat.st_mtime_ns}:{ort_version}'.encode('utf-8')
    key = hashlib.sha256(fingerprint).hexdigest()[:16]
    return directory / '.ort-cache' / f'model_quantized.{key}.onnx'


def _make_session_options(ort):
    options = ort.SessionOptions()
    # Single-stream inference gains nothing from inter-op parallelism and avoids extra thread pools.
    options.inter_op_num_threads = 1
    # Cap intra-op threads to half the logical cores (within 1..4) to avoid efficiency-core contention.
    options.intra_op_num_threads = max(1, min(4, (os.cpu_count() or 2) // 2))
    return options


def _create_session(ort, directory, model_path):
    cache_path = _optimized_cache_path(directory, model_path, getattr(ort, '__version__', 'unknown'))
    if cache_path.is_file() and cache_path.stat().st_size > 0:
        options = _make_session_options(ort)
        # Skip graph optimization passes because the cached file is already optimized for this ORT version.
        options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_DISABLE_ALL
        try:
            return ort.InferenceSession(
                str(cache_path), sess_options=options, providers=['CPUExecutionProvider']
            )
        except Exception:
            try:
                cache_path.unlink()
            except OSError:
                pass

    options = _make_session_options(ort)
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    tmp_path = None
    try:
        cache_path.parent.mkdir(parents=True, exist_ok=True)
        # Write via a PID-scoped temp file so interrupted runs never leave a partial cache.
        tmp_path = cache_path.with_name(f'{cache_path.name}.{os.getpid()}.tmp')
        options.optimized_model_filepath = str(tmp_path)
    except OSError:
        tmp_path = None

    session = ort.InferenceSession(
        str(model_path), sess_options=options, providers=['CPUExecutionProvider']
    )
    if tmp_path is not None and tmp_path.is_file():
        try:
            os.replace(tmp_path, cache_path)
        except OSError:
            try:
                tmp_path.unlink()
            except OSError:
                pass
    return session


class Punctuator:
    def __init__(self, model_directory):
        import numpy as np
        import onnxruntime as ort
        from tokenizers import Tokenizer
        ort.disable_telemetry_events()
        directory = Path(model_directory)
        self.np = np
        self.tokenizer = Tokenizer.from_file(str(directory / 'tokenizer.json'))
        self.session = _create_session(ort, directory, directory / 'onnx/model_quantized.onnx')
        # Cache input metadata once because the ONNX graph signature is fixed for the session lifetime.
        self._input_names = tuple(item.name for item in self.session.get_inputs())
        for name in self._input_names:
            if name not in ('input_ids', 'attention_mask'):
                raise ValueError('Unsupported ONNX input')
        self.id2label = json.loads((directory / 'config.json').read_text())['id2label']
        self.lock = threading.Lock()
        self.bos = self.tokenizer.token_to_id('<bos>')
        self.eos = self.tokenizer.token_to_id('<eos>')
        if self.bos is None or self.eos is None:
            raise ValueError('Missing boundary tokens')

    def _decode_label(self, probs_row, *, is_final_token, comma_idx, zero_idx):
        top_id = int(probs_row.argmax())
        label = self.id2label[str(top_id)]
        if label != '.' or is_final_token:
            return label
        period_prob = float(probs_row[top_id])
        if period_prob >= PERIOD_MIN_PROB:
            return label
        if comma_idx is not None:
            comma_prob = float(probs_row[comma_idx])
            zero_prob = float(probs_row[zero_idx]) if zero_idx is not None else 0.0
            if comma_prob >= COMMA_FALLBACK_MIN_PROB and (period_prob + comma_prob) > zero_prob:
                return ','
        return '0'

    def _demote_period_to_comma(self, probs_row, *, comma_idx, zero_idx):
        if comma_idx is None:
            return '0'
        period_prob = float(probs_row[int(probs_row.argmax())])
        comma_prob = float(probs_row[comma_idx])
        zero_prob = float(probs_row[zero_idx]) if zero_idx is not None else 0.0
        if comma_prob >= COMMA_FALLBACK_MIN_PROB and (period_prob + comma_prob) > zero_prob:
            return ','
        return '0'

    def _labels(self, text):
        encoded = self.tokenizer.encode(text, add_special_tokens=False)
        total = len(encoded.ids)
        protected_spans = _protected_spans(text)
        period_idx = next((int(k) for k, v in self.id2label.items() if v == '.'), None)
        comma_idx = next((int(k) for k, v in self.id2label.items() if v == ','), None)
        zero_idx = next((int(k) for k, v in self.id2label.items() if v == '0'), None)
        predictions, win_start, last_punct_end = {}, 0, None
        while win_start < total:
            win_end = min(win_start + CHUNK_TOKENS, total)
            ids = self.np.array([[self.bos] + encoded.ids[win_start:win_end] + [self.eos]], dtype=self.np.int64)
            feed = {}
            for name in self._input_names:
                if name == 'input_ids': feed[name] = ids
                elif name == 'attention_mask': feed[name] = self.np.ones_like(ids)
            logits = self.session.run(None, feed)[0][0, 1:-1]
            shifted = logits - logits.max(axis=-1, keepdims=True)
            exp_logits = self.np.exp(shifted)
            probs = exp_logits / exp_logits.sum(axis=-1, keepdims=True)

            # Keep only the interior of overlapping windows so boundary tokens always have both left and right context.
            keep_from = 0 if win_start == 0 else win_start + OVERLAP_TOKENS
            keep_to = win_end if win_end == total else win_end - OVERLAP_TOKENS
            for k in range(keep_from, keep_to):
                s, e = encoded.offsets[k]
                if e > s:
                    row = probs[k - win_start]
                    is_final = (k == total - 1)
                    label = self._decode_label(
                        row,
                        is_final_token=is_final,
                        comma_idx=comma_idx,
                        zero_idx=zero_idx,
                    )
                    if is_final and len(text) >= FINAL_PERIOD_RESCUE_MIN_CHARS and label in ('0', ','):
                        period_prob = float(row[period_idx]) if period_idx is not None else 0.0
                        if (label == ',' or period_prob >= FINAL_PERIOD_RESCUE_MIN_PROB) and (
                            _period_action(text, e, protected_spans) == 'allow'
                        ):
                            label = '.'
                    if label == '.':
                        action = _period_action(text, e, protected_spans)
                        if action == 'suppress':
                            label = '0'
                        elif action == 'demote_comma':
                            label = self._demote_period_to_comma(
                                row, comma_idx=comma_idx, zero_idx=zero_idx
                            )
                    if label == ',':
                        comma_prob = float(row[comma_idx]) if comma_idx is not None else 0.0
                        if not _can_insert_comma(text, e):
                            label = '0'
                        elif (
                            last_punct_end is not None
                            and (e - last_punct_end) <= DENSE_COMMA_MIN_GAP
                            and comma_prob < DENSE_COMMA_MIN_PROB
                        ):
                            label = '0'
                    predictions[e] = label
                    if label != '0':
                        last_punct_end = e
            if win_end == total:
                break
            win_start = keep_to - OVERLAP_TOKENS
        return predictions

    def __call__(self, text):
        if not text or len(text) > 16000:
            return text
        cleaned, positions = prepare(text)
        if not cleaned.strip():
            return text
        with self.lock:
            predictions = self._labels(cleaned)
        return insert_predictions(text, cleaned, positions, predictions)
