"""Unit tests for Local HaaS worker mode, empty-output guard, and Horizon ONNX caching."""
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import textwrap
import time
import types
import unittest
from unittest import mock

import numpy as np

RUNTIME_DIR = Path(__file__).resolve().parent.parent / 'runtime' / 'local-haas'
if str(RUNTIME_DIR) not in sys.path:
    sys.path.insert(0, str(RUNTIME_DIR))


def write_pcm16_wav(path: Path, samples=(0, 1000, -1000, 500), rate=16000):
    data = struct.pack(f'<{len(samples)}h', *samples)
    fmt = struct.pack('<HHIIHH', 1, 1, rate, rate * 2, 2, 16)
    riff_size = 4 + (8 + len(fmt)) + (8 + len(data))
    with open(path, 'wb') as f:
        f.write(b'RIFF')
        f.write(struct.pack('<I', riff_size))
        f.write(b'WAVE')
        f.write(b'fmt ')
        f.write(struct.pack('<I', len(fmt)))
        f.write(fmt)
        f.write(b'data')
        f.write(struct.pack('<I', len(data)))
        f.write(data)


def make_fake_horizon_dir(root: Path) -> Path:
    horizon = root / 'Horizon'
    (horizon / 'onnx').mkdir(parents=True, exist_ok=True)
    (horizon / 'onnx' / 'model_quantized.onnx').write_bytes(b'fake-onnx-model-v1')
    (horizon / 'tokenizer.json').write_text('{}', encoding='utf-8')
    (horizon / 'config.json').write_text(
        json.dumps({'id2label': {'0': '0', '1': '.', '2': ','}}),
        encoding='utf-8',
    )
    return horizon


class _FakeEncoded:
    def __init__(self, text: str):
        self.ids = [10 + i for i in range(len(text))]
        self.offsets = [(i, i + 1) for i in range(len(text))]


class _FakeTokenizer:
    @classmethod
    def from_file(cls, path: str):
        return cls()

    def token_to_id(self, token: str):
        return {'<bos>': 1, '<eos>': 2}.get(token)

    def encode(self, text: str, add_special_tokens: bool = False):
        return _FakeEncoded(text)


class _FakeInput:
    def __init__(self, name: str):
        self.name = name


def make_fake_ort(version: str = '1.20.0'):
    records = []

    class GraphOptimizationLevel:
        ORT_DISABLE_ALL = 0
        ORT_ENABLE_BASIC = 1
        ORT_ENABLE_EXTENDED = 2
        ORT_ENABLE_ALL = 99

    class SessionOptions:
        def __init__(self):
            self.intra_op_num_threads = 0
            self.inter_op_num_threads = 0
            self.graph_optimization_level = GraphOptimizationLevel.ORT_ENABLE_ALL
            self.optimized_model_filepath = ''

    class InferenceSession:
        def __init__(self, model_path, sess_options=None, providers=None):
            self.model_path = model_path
            self.sess_options = sess_options
            self.providers = providers
            self.get_inputs_calls = 0
            self.run_calls = 0
            if sess_options and sess_options.optimized_model_filepath:
                out = Path(sess_options.optimized_model_filepath)
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b'optimized-onnx-graph')
            records.append({
                'model_path': str(model_path),
                'inter_op_num_threads': getattr(sess_options, 'inter_op_num_threads', None),
                'intra_op_num_threads': getattr(sess_options, 'intra_op_num_threads', None),
                'graph_optimization_level': getattr(sess_options, 'graph_optimization_level', None),
                'optimized_model_filepath': getattr(sess_options, 'optimized_model_filepath', ''),
                'session': self,
            })

        def get_inputs(self):
            self.get_inputs_calls += 1
            return [_FakeInput('input_ids'), _FakeInput('attention_mask')]

        def run(self, output_names, feed):
            self.run_calls += 1
            seq_len = feed['input_ids'].shape[1]
            # Predict label 1 ('.' -> '。') on the last content token, label 0 elsewhere.
            logits = np.zeros((1, seq_len, 3), dtype=np.float32)
            logits[:, :, 0] = 1.0
            if seq_len > 2:
                logits[0, seq_len - 2, 0] = 0.0
                logits[0, seq_len - 2, 1] = 5.0
            return [logits]

    ort = types.ModuleType('onnxruntime')
    ort.__version__ = version
    ort.GraphOptimizationLevel = GraphOptimizationLevel
    ort.SessionOptions = SessionOptions
    ort.InferenceSession = InferenceSession
    ort.disable_telemetry_events = lambda: None
    return ort, records



def write_silent_pcm16_wav(path: Path, seconds: int, rate: int = 16000) -> None:
    import wave
    with wave.open(str(path), 'wb') as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(rate)
        wav.writeframes(b'\x00\x00' * (seconds * rate))


class HorizonPunctuationCacheTests(unittest.TestCase):
    def test_onnx_optimization_cache_threads_and_input_name_cache(self):
        import horizon_punctuation

        with tempfile.TemporaryDirectory() as tmp:
            horizon_dir = make_fake_horizon_dir(Path(tmp))
            ort, records = make_fake_ort(version='1.20.0')
            tok_mod = types.ModuleType('tokenizers')
            tok_mod.Tokenizer = _FakeTokenizer

            with mock.patch.dict(sys.modules, {'onnxruntime': ort, 'tokenizers': tok_mod}):
                p1 = horizon_punctuation.Punctuator(horizon_dir)
                out1_a = p1('今日は晴れ')
                out1_b = p1('今日は晴れ')

                self.assertEqual(out1_a, '今日は晴れ。')
                self.assertEqual(out1_b, out1_a)
                self.assertEqual(len(records), 1)
                first = records[0]
                self.assertEqual(first['inter_op_num_threads'], 1)
                self.assertGreaterEqual(first['intra_op_num_threads'], 1)
                self.assertLessEqual(first['intra_op_num_threads'], 4)
                self.assertEqual(
                    first['graph_optimization_level'],
                    ort.GraphOptimizationLevel.ORT_ENABLE_ALL,
                )
                self.assertTrue(first['optimized_model_filepath'])
                # Input names must be queried once at init, not on every inference call.
                self.assertEqual(first['session'].get_inputs_calls, 1)
                self.assertEqual(first['session'].run_calls, 2)

                # Second instantiation should load the cached graph with ORT_DISABLE_ALL.
                p2 = horizon_punctuation.Punctuator(horizon_dir)
                out2 = p2('今日は晴れ')
                self.assertEqual(out2, out1_a)
                self.assertEqual(len(records), 2)
                second = records[1]
                self.assertEqual(
                    second['graph_optimization_level'],
                    ort.GraphOptimizationLevel.ORT_DISABLE_ALL,
                )
                self.assertEqual(second['optimized_model_filepath'], '')
                self.assertNotEqual(
                    Path(second['model_path']).resolve(),
                    (horizon_dir / 'onnx' / 'model_quantized.onnx').resolve(),
                )
                self.assertTrue(Path(second['model_path']).is_file())

                # Changing ort.__version__ must invalidate the cache and re-optimize.
                ort.__version__ = '1.21.0'
                p3 = horizon_punctuation.Punctuator(horizon_dir)
                self.assertEqual(p3('今日は晴れ'), out1_a)
                self.assertEqual(len(records), 3)
                third = records[2]
                self.assertEqual(
                    third['graph_optimization_level'],
                    ort.GraphOptimizationLevel.ORT_ENABLE_ALL,
                )
                self.assertTrue(third['optimized_model_filepath'])


# Subprocess harness that installs mock ctypes/onnxruntime/tokenizers before invoking transcribe.main().
SUBPROCESS_HARNESS = textwrap.dedent(
    """
    import atexit
    import ctypes
    import json
    import os
    from pathlib import Path
    import sys
    import types
    import numpy as np

    runtime_dir = sys.argv[1]
    state_file = Path(sys.argv[2])
    responses = json.loads(sys.argv[3])
    sys.argv = ['transcribe.py'] + sys.argv[4:]

    counts = {
        'model_load': 0,
        'model_free': 0,
        'request_new': 0,
        'request_free': 0,
        'transcribe': 0,
        'punctuator_init': 0,
    }

    def save_counts():
        state_file.write_text(json.dumps(counts), encoding='utf-8')

    atexit.register(save_counts)

    class _Func:
        def __init__(self, fn):
            self._fn = fn
            self.argtypes = None
            self.restype = None

        def __call__(self, *args):
            return self._fn(*args)

    class FakeCDLL:
        def __init__(self, path):
            self._call_index = 0
            self._current_text = b''
            self.speech_api_version_major = _Func(lambda: 4)
            self.speech_last_error = _Func(lambda: b'mock error')
            self.speech_model_load = _Func(self._model_load)
            self.speech_model_free = _Func(self._model_free)
            self.speech_request_new = _Func(self._request_new)
            self.speech_request_free = _Func(self._request_free)
            self.speech_request_set_audio = _Func(lambda req, samples, n, rate: 0)
            self.speech_transcribe = _Func(self._transcribe)
            self.speech_request_result = _Func(lambda req: 0x3001)
            self.speech_result_text = _Func(lambda res: self._current_text)

        def _model_load(self, model_path, opts, out_ptr):
            counts['model_load'] += 1
            out_ptr._obj.value = 0x1001
            return 0

        def _model_free(self, model_ptr):
            if model_ptr and getattr(model_ptr, 'value', model_ptr):
                counts['model_free'] += 1

        def _request_new(self, model_ptr, out_ptr):
            counts['request_new'] += 1
            out_ptr._obj.value = 0x2001
            return 0

        def _request_free(self, req_ptr):
            if req_ptr and getattr(req_ptr, 'value', req_ptr):
                counts['request_free'] += 1

        def _transcribe(self, req_ptr):
            counts['transcribe'] += 1
            idx = min(self._call_index, len(responses) - 1)
            value = responses[idx]
            self._call_index += 1
            if value == '__FAIL__':
                return 1
            self._current_text = value.encode('utf-8')
            return 0

    ctypes.CDLL = FakeCDLL

    class FakeEncoded:
        def __init__(self, text):
            self.ids = [10 + i for i in range(len(text))]
            self.offsets = [(i, i + 1) for i in range(len(text))]

    class FakeTokenizer:
        @classmethod
        def from_file(cls, path):
            return cls()
        def token_to_id(self, tok):
            return {'<bos>': 1, '<eos>': 2}.get(tok)
        def encode(self, text, add_special_tokens=False):
            return FakeEncoded(text)

    class FakeInput:
        def __init__(self, name):
            self.name = name

    class GraphOptimizationLevel:
        ORT_DISABLE_ALL = 0
        ORT_ENABLE_ALL = 99

    class SessionOptions:
        def __init__(self):
            self.intra_op_num_threads = 0
            self.inter_op_num_threads = 0
            self.graph_optimization_level = GraphOptimizationLevel.ORT_ENABLE_ALL
            self.optimized_model_filepath = ''

    class InferenceSession:
        def __init__(self, model_path, sess_options=None, providers=None):
            counts['punctuator_init'] += 1
            if sess_options and sess_options.optimized_model_filepath:
                out = Path(sess_options.optimized_model_filepath)
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b'opt')

        def get_inputs(self):
            return [FakeInput('input_ids'), FakeInput('attention_mask')]

        def run(self, output_names, feed):
            if os.environ.get('VOICEINK_TEST_FAIL_PUNCTUATOR') == '1':
                raise RuntimeError('Punctuator failed')
            seq_len = feed['input_ids'].shape[1]
            logits = np.zeros((1, seq_len, 3), dtype=np.float32)
            logits[:, :, 0] = 1.0
            if seq_len > 2:
                logits[0, seq_len - 2, 0] = 0.0
                logits[0, seq_len - 2, 1] = 5.0
            return [logits]

    ort = types.ModuleType('onnxruntime')
    ort.__version__ = '1.20.0'
    ort.GraphOptimizationLevel = GraphOptimizationLevel
    ort.SessionOptions = SessionOptions
    ort.InferenceSession = InferenceSession
    ort.disable_telemetry_events = lambda: None
    sys.modules['onnxruntime'] = ort

    tok_mod = types.ModuleType('tokenizers')
    tok_mod.Tokenizer = FakeTokenizer
    sys.modules['tokenizers'] = tok_mod

    sys.path.insert(0, runtime_dir)
    import transcribe
    transcribe.main()
    """
)


class TranscribeWorkerTests(unittest.TestCase):
    def _spawn(self, state_file: Path, responses: list[str], cli_args: list[str], env_extra: dict[str, str] | None = None, *, comparison_horizon=True):
        env = os.environ.copy()
        if env_extra:
            env.update(env_extra)
        return subprocess.Popen(
            [
                sys.executable,
                '-c',
                SUBPROCESS_HARNESS,
                str(RUNTIME_DIR),
                str(state_file),
                json.dumps(responses, ensure_ascii=False),
                *cli_args,
                *(['--comparison-horizon'] if comparison_horizon else []),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )

    def _cleanup_proc(self, proc: subprocess.Popen):
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            if stream and not stream.closed:
                try:
                    stream.close()
                except OSError:
                    pass

    def test_native_default_never_loads_horizon_even_if_available(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'native.wav'
            write_pcm16_wav(wav)
            state = root / 'state.json'
            text = 'ええと、今日は晴れですね？'
            for flags in (['--audio', str(wav)], ['--worker', '--eager-horizon']):
                proc = self._spawn(state, [text], ['--models', str(root), *flags],
                    env_extra={'VOICEINK_TEST_FAIL_PUNCTUATOR': '1'}, comparison_horizon=False)
                try:
                    request = json.dumps({'audio': str(wav)}) + '\n' if '--worker' in flags else None
                    stdout, stderr = proc.communicate(input=request, timeout=5)
                    self.assertEqual(proc.returncode, 0, stderr)
                    self.assertEqual(json.loads(stdout), {'text': text, 'punctuation': 'unchanged'})
                    counts = json.loads(state.read_text())
                    self.assertEqual(counts['punctuator_init'], 0)
                finally:
                    self._cleanup_proc(proc)

    def test_empty_output_skips_punctuator_in_oneshot_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'silent.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'

            for blank in ('', '   \t\n  '):
                proc = self._spawn(state_file, [blank], ['--models', str(root), '--audio', str(wav)])
                try:
                    stdout, stderr = proc.communicate(timeout=5)
                finally:
                    self._cleanup_proc(proc)
                self.assertEqual(proc.returncode, 0, msg=stderr)
                payload = json.loads(stdout.strip())
                self.assertEqual(payload, {'text': '', 'punctuation': 'unchanged'})
                counts = json.loads(state_file.read_text(encoding='utf-8'))
                self.assertEqual(counts['punctuator_init'], 0)

    def test_oneshot_mode_backward_compatible(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'speech.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'

            proc = self._spawn(state_file, ['今日は晴れ'], ['--models', str(root), '--audio', str(wav)])
            try:
                stdout, stderr = proc.communicate(timeout=5)
            finally:
                self._cleanup_proc(proc)
            self.assertEqual(proc.returncode, 0, msg=stderr)
            payload = json.loads(stdout.strip())
            self.assertEqual(payload, {'text': '今日は晴れ。', 'punctuation': 'applied'})

    def test_worker_reuses_model_handles_empty_guard_and_exits_on_eof(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'speech.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['   ', '今日は晴れ', '今日は晴れ', '明日の会議'],
                ['--models', str(root), '--worker', '--idle-timeout', '10'],
            )
            try:
                assert proc.stdin is not None and proc.stdout is not None
                requests = [
                    {'id': 'r0', 'audio': str(wav)},
                    {'id': 'r1', 'audio': str(wav)},
                    {'id': 'r2', 'audio': str(wav)},
                    {'id': 'r3', 'audio': str(wav)},
                ]
                replies = []
                for req in requests:
                    proc.stdin.write(json.dumps(req) + '\n')
                    proc.stdin.flush()
                    line = proc.stdout.readline()
                    if not line:
                        self.fail(f'worker closed early: {proc.stderr.read() if proc.stderr else ""}')
                    replies.append(json.loads(line))

                self.assertEqual(replies[0], {'id': 'r0', 'text': '', 'punctuation': 'unchanged'})
                self.assertEqual(replies[1], {'id': 'r1', 'text': '今日は晴れ。', 'punctuation': 'applied'})
                self.assertEqual(replies[2], {'id': 'r2', 'text': '今日は晴れ。', 'punctuation': 'applied'})
                self.assertEqual(replies[3], {'id': 'r3', 'text': '明日の会議。', 'punctuation': 'applied'})

                # Closing stdin must terminate the worker immediately (no 1-second monitor_parent poll).
                t0 = time.monotonic()
                proc.stdin.close()
                proc.wait(timeout=3)
                elapsed = time.monotonic() - t0
                self.assertEqual(proc.returncode, 0)
                self.assertLess(elapsed, 0.8)

                counts = json.loads(state_file.read_text(encoding='utf-8'))
                self.assertEqual(counts['model_load'], 1)
                self.assertEqual(counts['model_free'], 1)
                self.assertEqual(counts['transcribe'], 4)
                self.assertEqual(counts['punctuator_init'], 1)
            finally:
                self._cleanup_proc(proc)

    def test_worker_exits_on_idle_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            state_file = root / 'state.json'

            t0 = time.monotonic()
            proc = self._spawn(
                state_file,
                ['今日は晴れ'],
                ['--models', str(root), '--worker', '--idle-timeout', '0.3'],
            )
            try:
                proc.wait(timeout=3)
                elapsed = time.monotonic() - t0
                self.assertEqual(proc.returncode, 0)
                self.assertGreaterEqual(elapsed, 0.25)
                self.assertLess(elapsed, 2.5)
                counts = json.loads(state_file.read_text(encoding='utf-8'))
                self.assertEqual(counts['model_load'], 1)
                self.assertEqual(counts['model_free'], 1)
                self.assertEqual(counts['punctuator_init'], 0)
            finally:
                self._cleanup_proc(proc)


    def test_split_audio_chunks_keeps_short_audio_single_and_splits_long_audio_at_quiet_boundary(self):
        import numpy as np
        import transcribe

        rate = 16000
        short_samples = np.ones(20 * rate, dtype=np.float32) * 0.2
        self.assertEqual(transcribe.split_audio_chunks(short_samples, rate), [(0, 20 * rate)])

        long_samples = np.ones(60 * rate, dtype=np.float32) * 0.3
        # Carve quiet dips near 24.5s and 49.5s so quiet-boundary snapping picks them.
        long_samples[int(24.4 * rate):int(24.6 * rate)] = 0.0
        long_samples[int(49.4 * rate):int(49.6 * rate)] = 0.0
        chunks = transcribe.split_audio_chunks(long_samples, rate)
        self.assertGreaterEqual(len(chunks), 2)
        self.assertEqual(chunks[0][0], 0)
        self.assertEqual(chunks[-1][1], long_samples.size)
        for prev, nxt in zip(chunks, chunks[1:]):
            self.assertEqual(prev[1], nxt[0])
        self.assertAlmostEqual(chunks[0][1] / rate, 24.5, delta=0.25)

    def test_worker_emits_progress_events_for_long_audio(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'long.wav'
            write_silent_pcm16_wav(wav, seconds=50)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['最初のチャンク', '二つ目のチャンク'],
                ['--models', str(root), '--worker', '--idle-timeout', '10'],
            )
            try:
                assert proc.stdin is not None and proc.stdout is not None
                proc.stdin.write(json.dumps({'id': 'long1', 'audio': str(wav)}) + '\n')
                proc.stdin.flush()

                events = []
                while True:
                    line = proc.stdout.readline()
                    self.assertTrue(line, msg=f'worker closed early: {proc.stderr.read() if proc.stderr else ""}')
                    msg = json.loads(line)
                    events.append(msg)
                    if msg.get('type') != 'progress':
                        break

                progress_events = [e for e in events if e.get('type') == 'progress']
                final = events[-1]
                self.assertEqual(len(progress_events), 2)
                self.assertEqual(progress_events[0]['id'], 'long1')
                self.assertEqual(progress_events[0]['chunk_index'], 1)
                self.assertEqual(progress_events[0]['chunk_count'], 2)
                self.assertEqual(progress_events[0]['chunk_text'], '最初のチャンク')
                self.assertEqual(progress_events[1]['chunk_index'], 2)
                self.assertEqual(progress_events[1]['chunk_text'], '二つ目のチャンク')
                self.assertAlmostEqual(progress_events[1]['processed_sec'], 50.0, delta=0.1)
                self.assertEqual(final['id'], 'long1')
                self.assertEqual(final['text'], '最初のチャンク二つ目のチャンク。')
                self.assertEqual(final['punctuation'], 'applied')
                proc.stdin.close()
                proc.wait(timeout=3)
            finally:
                self._cleanup_proc(proc)

    def test_worker_returns_partial_text_when_later_chunk_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'long_fail.wav'
            write_silent_pcm16_wav(wav, seconds=50)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['前半のテキスト', '__FAIL__'],
                ['--models', str(root), '--worker', '--idle-timeout', '10'],
            )
            try:
                assert proc.stdin is not None and proc.stdout is not None
                proc.stdin.write(json.dumps({'id': 'fail1', 'audio': str(wav)}) + '\n')
                proc.stdin.flush()

                events = []
                while True:
                    line = proc.stdout.readline()
                    self.assertTrue(line)
                    msg = json.loads(line)
                    events.append(msg)
                    if msg.get('type') != 'progress':
                        break

                progress_events = [e for e in events if e.get('type') == 'progress']
                final = events[-1]
                self.assertEqual(len(progress_events), 1)
                self.assertEqual(final['id'], 'fail1')
                self.assertEqual(final['error'], 'RuntimeError')
                self.assertEqual(final['partial_text'], '前半のテキスト')
                self.assertEqual(final['completed_chunks'], 1)
                self.assertEqual(final['chunk_count'], 2)
                proc.stdin.close()
                proc.wait(timeout=3)
            finally:
                self._cleanup_proc(proc)

    def test_worker_returns_partial_text_when_punctuator_fails_after_asr(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'punct_fail.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['句読点前のテキスト'],
                ['--models', str(root), '--worker', '--idle-timeout', '10'],
                env_extra={'VOICEINK_TEST_FAIL_PUNCTUATOR': '1'},
            )
            try:
                assert proc.stdin is not None and proc.stdout is not None
                proc.stdin.write(json.dumps({'id': 'pfail1', 'audio': str(wav)}) + '\n')
                proc.stdin.flush()
                line = proc.stdout.readline()
                self.assertTrue(line)
                final = json.loads(line)
                self.assertEqual(final['id'], 'pfail1')
                self.assertEqual(final['error'], 'RuntimeError')
                self.assertEqual(final['partial_text'], '句読点前のテキスト')
                proc.stdin.close()
                proc.wait(timeout=3)
            finally:
                self._cleanup_proc(proc)

    def test_worker_eager_horizon_and_warmup_run_during_idle_startup(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                [''],
                ['--models', str(root), '--worker', '--idle-timeout', '0.35', '--eager-horizon', '--warmup', '1'],
            )
            try:
                proc.wait(timeout=3)
                self.assertEqual(proc.returncode, 0)
                counts = json.loads(state_file.read_text(encoding='utf-8'))
                self.assertEqual(counts['model_load'], 1)
                self.assertEqual(counts['model_free'], 1)
                self.assertEqual(counts['punctuator_init'], 1)
                self.assertEqual(counts['transcribe'], 1)
            finally:
                self._cleanup_proc(proc)

    def test_worker_eager_horizon_propagates_punctuator_failure_as_partial_text(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'eager_fail.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['並列初期化テスト'],
                ['--models', str(root), '--worker', '--idle-timeout', '10', '--eager-horizon'],
                env_extra={'VOICEINK_TEST_FAIL_PUNCTUATOR': '1'},
            )
            try:
                assert proc.stdin is not None and proc.stdout is not None
                proc.stdin.write(json.dumps({'id': 'epfail1', 'audio': str(wav)}) + '\n')
                proc.stdin.flush()
                line = proc.stdout.readline()
                self.assertTrue(line)
                final = json.loads(line)
                self.assertEqual(final['id'], 'epfail1')
                self.assertEqual(final['error'], 'RuntimeError')
                self.assertEqual(final['partial_text'], '並列初期化テスト')
                proc.stdin.close()
                proc.wait(timeout=3)
            finally:
                self._cleanup_proc(proc)

    def test_worker_skips_warmup_when_request_already_queued_on_stdin(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fake_horizon_dir(root)
            wav = root / 'queued.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'
            stdin_file = root / 'queued.jsonl'
            stdin_file.write_text(
                json.dumps({'id': 'q1', 'audio': str(wav)}) + '\n',
                encoding='utf-8',
            )

            proc = self._spawn(
                state_file,
                ['即時リクエスト'],
                ['--models', str(root), '--worker', '--idle-timeout', '10', '--eager-horizon', '--warmup', '1'],
            )
            try:
                # Feed the request immediately before waiting, and verify a pre-populated pipe reports pending input.
                r_fd, w_fd = os.pipe()
                try:
                    os.write(w_fd, b'{"id":"p"}\n')
                    with os.fdopen(r_fd, 'rb', buffering=0) as r_stream:
                        import transcribe
                        reader = transcribe._IdleLineReader(r_stream)
                        self.assertTrue(reader.has_pending_input())
                finally:
                    os.close(w_fd)

                assert proc.stdin is not None and proc.stdout is not None
                proc.stdin.write(stdin_file.read_text(encoding='utf-8'))
                proc.stdin.flush()
                line = proc.stdout.readline()
                self.assertTrue(line)
                reply = json.loads(line)
                self.assertEqual(reply['id'], 'q1')
                self.assertEqual(reply['text'], '即時リクエスト。')
                self.assertEqual(reply['punctuation'], 'applied')
                proc.stdin.close()
                proc.wait(timeout=3)
            finally:
                self._cleanup_proc(proc)

    def test_prepare_local_haas_runtime_precompiles_checked_hash_bytecode(self):
        repo_root = Path(__file__).resolve().parents[1]
        script = (repo_root / 'scripts/prepare-local-haas-runtime.py').read_text(encoding='utf-8')
        self.assertIn('compileall', script)
        self.assertIn('--invalidation-mode=checked-hash', script)
        self.assertIn('compile_bytecode(', script)


if __name__ == '__main__':
    unittest.main()
