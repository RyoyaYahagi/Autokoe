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
CHUNK_TOKENS = 400
OVERLAP_TOKENS = 50

_NO_PERIOD_BEFORE = frozenset('ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶー・々ゝゞヽヾ')
_NO_PERIOD_AFTER = frozenset('「『（([【〈《〔っッをへ')


def prepare(text):
    chars = []
    positions = []
    pending_space = None
    for i, char in enumerate(text):
        if char.isspace():
            if chars and pending_space is None:
                pending_space = i
            continue
        numeric = char in '.,:' and 0 < i < len(text)-1 and text[i-1].isdigit() and text[i+1].isdigit()
        if numeric or not MARKS.fullmatch(char):
            if pending_space is not None:
                # Collapse newlines/repeated whitespace to a single space to match Horizon's input distribution.
                chars.append(' ')
                positions.append(pending_space)
                pending_space = None
            chars.append(char)
            positions.append(i)
    return ''.join(chars), positions


def _can_insert_period(cleaned, end):
    if end >= len(cleaned):
        return True
    prev_ch = cleaned[end - 1]
    next_ch = cleaned[end]
    if next_ch in _NO_PERIOD_BEFORE or prev_ch in _NO_PERIOD_AFTER:
        return False
    if KATAKANA.fullmatch(prev_ch) and KATAKANA.fullmatch(next_ch):
        return False
    return True


def insert_predictions(text, cleaned, positions, labels):
    insertions = {}
    for end, label in sorted(labels.items()):
        if label == '0':
            continue
        if label not in OUTPUT_MARKS or not 0 < end <= len(positions):
            raise ValueError('Invalid punctuation prediction')
        if not (end == len(cleaned) or cleaned[end].isspace() or CJK.match(cleaned[end-1])):
            continue
        if label == '.' and not _can_insert_period(cleaned, end):
            continue
        at = positions[end-1] + 1
        # Do not insert a mark across an existing mark, even one of several.
        if at < len(text) and MARKS.fullmatch(text[at]):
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

    def _labels(self, text):
        encoded = self.tokenizer.encode(text, add_special_tokens=False)
        total = len(encoded.ids)
        comma_idx = next((int(k) for k, v in self.id2label.items() if v == ','), None)
        zero_idx = next((int(k) for k, v in self.id2label.items() if v == '0'), None)
        predictions, win_start = {}, 0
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
                    predictions[e] = self._decode_label(
                        probs[k - win_start],
                        is_final_token=(k == total - 1),
                        comma_idx=comma_idx,
                        zero_idx=zero_idx,
                    )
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
