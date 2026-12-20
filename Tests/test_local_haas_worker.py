"""Unit tests for the Local HaaS native worker and its wire protocol."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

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


def write_silent_pcm16_wav(path: Path, seconds: int, rate: int = 16000) -> None:
    import wave
    with wave.open(str(path), 'wb') as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(rate)
        wav.writeframes(b'\x00\x00' * (seconds * rate))


# Subprocess harness that installs the mock speech.cpp C ABI before invoking transcribe.main().
SUBPROCESS_HARNESS = textwrap.dedent(
    """
    import atexit
    import ctypes
    import json
    from pathlib import Path
    import sys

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

    sys.path.insert(0, runtime_dir)
    import transcribe
    transcribe.main()
    """
)


class TranscribeWorkerTests(unittest.TestCase):
    def _spawn(self, state_file: Path, responses: list[str], cli_args: list[str], *, stdin=subprocess.PIPE):
        return subprocess.Popen(
            [
                sys.executable,
                '-c',
                SUBPROCESS_HARNESS,
                str(RUNTIME_DIR),
                str(state_file),
                json.dumps(responses, ensure_ascii=False),
                *cli_args,
            ],
            stdin=stdin,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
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

    def test_native_punctuation_is_preserved_in_worker_and_oneshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wav = root / 'native.wav'
            write_pcm16_wav(wav)
            state = root / 'state.json'
            old_data = root / 'Horizon' / 'old-weight.fixture'
            old_data.parent.mkdir()
            old_data.write_bytes(b'legacy cache stays untouched')
            text = 'ええと、バージョン2.5.4はGitHubですか？'
            for flags in (['--audio', str(wav)], ['--worker']):
                with self.subTest(flags=flags):
                    proc = self._spawn(state, [text], ['--models', str(root), *flags])
                    try:
                        request = json.dumps({'audio': str(wav)}) + '\n' if '--worker' in flags else None
                        stdout, stderr = proc.communicate(input=request, timeout=5)
                        self.assertEqual(proc.returncode, 0, stderr)
                        self.assertEqual(json.loads(stdout), {'text': text, 'punctuation': 'unchanged'})
                        self.assertEqual(json.loads(state.read_text())['transcribe'], 1)
                        self.assertEqual(old_data.read_bytes(), b'legacy cache stays untouched')
                    finally:
                        self._cleanup_proc(proc)

    def test_removed_comparison_flags_are_rejected_without_loading_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for flag in ('--comparison-horizon', '--eager-horizon'):
                with self.subTest(flag=flag):
                    state = root / 'state.json'
                    proc = self._spawn(state, [''], ['--models', str(root), '--worker', flag])
                    try:
                        stdout, stderr = proc.communicate(timeout=5)
                        self.assertNotEqual(proc.returncode, 0)
                        self.assertEqual(stdout, '')
                        self.assertIn('unrecognized arguments', stderr)
                        self.assertEqual(json.loads(state.read_text())['model_load'], 0)
                    finally:
                        self._cleanup_proc(proc)

    def test_oneshot_empty_or_whitespace_output_normalizes_to_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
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
                self.assertEqual(counts['transcribe'], 1)

    def test_oneshot_mode_does_not_add_punctuation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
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
            self.assertEqual(payload, {'text': '今日は晴れ', 'punctuation': 'unchanged'})

    def test_worker_reuses_model_handles_empty_guard_and_exits_on_eof(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wav = root / 'speech.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['   ', '今日は晴れ。', '今日は晴れ。', '明日の会議？'],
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
                self.assertEqual(replies[1], {'id': 'r1', 'text': '今日は晴れ。', 'punctuation': 'unchanged'})
                self.assertEqual(replies[2], {'id': 'r2', 'text': '今日は晴れ。', 'punctuation': 'unchanged'})
                self.assertEqual(replies[3], {'id': 'r3', 'text': '明日の会議？', 'punctuation': 'unchanged'})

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
            finally:
                self._cleanup_proc(proc)

    def test_worker_exits_on_idle_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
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
                self.assertEqual(counts['transcribe'], 0)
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
            wav = root / 'long.wav'
            write_silent_pcm16_wav(wav, seconds=50)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                ['最初のチャンク、', '二つ目のチャンク？'],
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
                self.assertEqual(progress_events[0]['chunk_text'], '最初のチャンク、')
                self.assertEqual(progress_events[1]['chunk_index'], 2)
                self.assertEqual(progress_events[1]['chunk_text'], '二つ目のチャンク？')
                self.assertAlmostEqual(progress_events[1]['processed_sec'], 50.0, delta=0.1)
                self.assertEqual(final['id'], 'long1')
                self.assertEqual(final['text'], '最初のチャンク、二つ目のチャンク？')
                self.assertEqual(final['punctuation'], 'unchanged')
                proc.stdin.close()
                proc.wait(timeout=3)
            finally:
                self._cleanup_proc(proc)

    def test_worker_returns_partial_text_when_later_chunk_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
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

    def test_worker_warmup_runs_during_idle_startup(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state_file = root / 'state.json'

            proc = self._spawn(
                state_file,
                [''],
                ['--models', str(root), '--worker', '--idle-timeout', '0.35', '--warmup', '1'],
            )
            try:
                proc.wait(timeout=3)
                self.assertEqual(proc.returncode, 0)
                counts = json.loads(state_file.read_text(encoding='utf-8'))
                self.assertEqual(counts['model_load'], 1)
                self.assertEqual(counts['model_free'], 1)
                self.assertEqual(counts['transcribe'], 1)
            finally:
                self._cleanup_proc(proc)

    def test_worker_skips_warmup_when_request_already_queued_on_stdin(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wav = root / 'queued.wav'
            write_pcm16_wav(wav)
            state_file = root / 'state.json'
            stdin_file = root / 'queued.jsonl'
            stdin_file.write_text(
                json.dumps({'id': 'q1', 'audio': str(wav)}) + '\n',
                encoding='utf-8',
            )

            # A prefilled input descriptor deterministically queues the request before startup.
            with stdin_file.open() as queued:
                proc = self._spawn(
                    state_file,
                    ['即時リクエスト？', '__FAIL__'],
                    ['--models', str(root), '--worker', '--idle-timeout', '10', '--warmup', '1'],
                    stdin=queued,
                )
                try:
                    stdout, stderr = proc.communicate(timeout=5)
                    self.assertEqual(proc.returncode, 0, stderr)
                    self.assertEqual(
                        json.loads(stdout),
                        {'id': 'q1', 'text': '即時リクエスト？', 'punctuation': 'unchanged'},
                    )
                    self.assertEqual(json.loads(state_file.read_text())['transcribe'], 1)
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
