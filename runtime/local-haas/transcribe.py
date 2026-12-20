"""Offline recognition worker. Loads only bundled code and verified local model data."""
import argparse
import ctypes as c
import json
import os
from pathlib import Path
import select
import struct
import sys
import threading
import time

# -I excludes both the working directory and PYTHONPATH; allow only this bundled directory.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from horizon_punctuation import Punctuator


def read_wave(path):
    import numpy as np
    # The app passes PCM WAV; handle integer, float and WAVE_FORMAT_EXTENSIBLE from imports too.
    with open(path, 'rb') as stream:
        if stream.read(4) != b'RIFF': raise ValueError('Expected PCM WAVE audio')
        stream.read(4)
        if stream.read(4) != b'WAVE': raise ValueError('Expected WAVE audio')
        fmt, audio = None, None
        while header := stream.read(8):
            if len(header) != 8: raise ValueError('Truncated WAVE header')
            kind, size = struct.unpack('<4sI', header)
            if kind == b'fmt ': fmt = stream.read(size)
            elif kind == b'data': audio = stream.read(size)
            else: stream.seek(size, 1)
            if size % 2: stream.seek(1, 1)
            if fmt is not None and audio is not None: break
    if fmt is None or audio is None: raise ValueError('Missing WAVE data')
    if len(fmt) < 16: raise ValueError('Truncated WAVE format')
    kind, channels, rate, _, _, bits = struct.unpack_from('<HHIIHH', fmt)
    if kind == 0xfffe and len(fmt) >= 40: kind = struct.unpack_from('<H', fmt, 24)[0]
    if channels < 1 or rate < 1: raise ValueError('Invalid WAVE format')
    if kind == 3 and bits == 32: samples = np.frombuffer(audio, dtype='<f4')
    elif kind == 1 and bits in (16, 32):
        samples = np.frombuffer(audio, dtype='<i2' if bits == 16 else '<i4').astype(np.float32) / (2 ** (bits - 1))
    elif kind == 1 and bits == 24:
        raw = np.frombuffer(audio, dtype=np.uint8).reshape(-1, 3).astype(np.int32)
        values = raw[:, 0] | (raw[:, 1] << 8) | (raw[:, 2] << 16)
        samples = ((values ^ 0x800000) - 0x800000).astype(np.float32) / 8388608
    else: raise ValueError('Unsupported PCM WAVE format')
    samples = np.ascontiguousarray(samples.reshape(-1, channels).mean(axis=1), dtype=np.float32)
    if not samples.size or not np.isfinite(samples).all(): raise ValueError('Invalid audio samples')
    return samples, rate


LONG_AUDIO_THRESHOLD_SECONDS = 30.0
CHUNK_TARGET_SECONDS = 25.0
CHUNK_SEARCH_WINDOW_SECONDS = 2.5
CHUNK_MIN_TAIL_SECONDS = 5.0


class PartialTranscriptionError(RuntimeError):
    def __init__(self, cause, *, partial_text, completed_chunks, chunk_count):
        super().__init__(str(cause))
        self.cause = cause
        self.partial_text = partial_text
        self.completed_chunks = completed_chunks
        self.chunk_count = chunk_count


def split_audio_chunks(
    samples,
    rate,
    *,
    threshold_sec=LONG_AUDIO_THRESHOLD_SECONDS,
    target_sec=CHUNK_TARGET_SECONDS,
    search_window_sec=CHUNK_SEARCH_WINDOW_SECONDS,
    min_tail_sec=CHUNK_MIN_TAIL_SECONDS,
):
    import numpy as np

    total = int(samples.size)
    if total <= 0:
        return []
    threshold = int(round(threshold_sec * rate))
    if total <= threshold:
        return [(0, total)]

    target_len = max(1, int(round(target_sec * rate)))
    window = int(round(search_window_sec * rate))
    min_tail = int(round(min_tail_sec * rate))
    frame_len = max(1, int(round(0.05 * rate)))

    chunks = []
    pos = 0
    while pos < total:
        remaining = total - pos
        if remaining <= target_len + min_tail:
            chunks.append((pos, total))
            break

        ideal = pos + target_len
        search_start = max(pos + min_tail, ideal - window)
        search_end = min(total - min_tail, ideal + window)
        split_at = ideal
        if search_end - search_start >= frame_len:
            region = samples[search_start:search_end]
            n_frames = region.size // frame_len
            if n_frames > 0:
                framed = region[: n_frames * frame_len].reshape(n_frames, frame_len)
                energies = np.mean(framed * framed, axis=1)
                # Break ties in favor of the frame closest to the ideal target boundary.
                centers = search_start + (np.arange(n_frames) * frame_len) + (frame_len // 2)
                min_energy = float(energies.min())
                near_min = np.where(energies <= min_energy + 1e-12)[0]
                best_idx = int(near_min[np.argmin(np.abs(centers[near_min] - ideal))])
                split_at = int(centers[best_idx])

        chunks.append((pos, split_at))
        pos = split_at
    return chunks


class SpeechRecognizer:
    def __init__(self, library, model_path):
        lib = c.CDLL(str(library))

        def bind(name, args, result=c.c_int):
            function = getattr(lib, name)
            function.argtypes, function.restype = args, result
            return function

        ptr, ptrptr = c.c_void_p, c.POINTER(c.c_void_p)
        self._last_error = bind('speech_last_error', [], c.c_char_p)
        load = bind('speech_model_load', [c.c_char_p, ptr, ptrptr])
        self._free_model = bind('speech_model_free', [ptr], None)
        self._new_request = bind('speech_request_new', [ptr, ptrptr])
        self._free_request = bind('speech_request_free', [ptr], None)
        self._audio = bind('speech_request_set_audio', [ptr, c.POINTER(c.c_float), c.c_size_t, c.c_int])
        self._transcribe = bind('speech_transcribe', [ptr])
        self._result = bind('speech_request_result', [ptr], ptr)
        self._text = bind('speech_result_text', [ptr], c.c_char_p)
        if lib.speech_api_version_major() != 4:
            raise RuntimeError('Unsupported speech API')
        self._model = ptr()
        self._check(load(os.fsencode(model_path), None, c.byref(self._model)))

    def _check(self, status):
        if status != 0:
            raise RuntimeError((self._last_error() or b'Recognition failed').decode())

    def transcribe_samples(self, samples, rate):
        import numpy as np

        contiguous = np.ascontiguousarray(samples, dtype=np.float32)
        request = c.c_void_p()
        try:
            self._check(self._new_request(self._model, c.byref(request)))
            self._check(
                self._audio(
                    request,
                    contiguous.ctypes.data_as(c.POINTER(c.c_float)),
                    contiguous.size,
                    rate,
                )
            )
            self._check(self._transcribe(request))
            return (self._text(self._result(request)) or b'').decode('utf-8')
        finally:
            self._free_request(request)

    def transcribe(self, audio_path):
        samples, rate = read_wave(audio_path)
        return self.transcribe_samples(samples, rate)

    def transcribe_chunked(self, audio_path, *, on_chunk=None):
        samples, rate = read_wave(audio_path)
        chunks = split_audio_chunks(samples, rate)
        chunk_count = len(chunks)
        total_sec = samples.size / float(rate)
        completed_texts = []
        started_at = time.monotonic()

        for index, (start, end) in enumerate(chunks, start=1):
            try:
                piece = self.transcribe_samples(samples[start:end], rate)
            except Exception as error:
                joined = _join_chunks(completed_texts)
                if joined.strip():
                    raise PartialTranscriptionError(
                        error,
                        partial_text=joined,
                        completed_chunks=index - 1,
                        chunk_count=chunk_count,
                    ) from error
                raise
            completed_texts.append(piece)
            if on_chunk is not None and chunk_count > 1:
                on_chunk(
                    chunk_index=index,
                    chunk_count=chunk_count,
                    processed_sec=end / float(rate),
                    total_sec=total_sec,
                    elapsed_sec=time.monotonic() - started_at,
                    chunk_text=piece,
                )
        return _join_chunks(completed_texts), chunk_count

    def close(self):
        if self._model:
            self._free_model(self._model)
            self._model = c.c_void_p()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()


def _join_chunks(pieces):
    out = []
    for piece in pieces:
        if not piece:
            continue
        # Insert a space only when adjacent chunks split ASCII words/numbers so Japanese stays unspaced.
        if out and out[-1][-1].isascii() and out[-1][-1].isalnum() and piece[0].isascii() and piece[0].isalnum():
            out.append(' ')
        out.append(piece)
    return ''.join(out)


def recognize(library, model_path, audio_path):
    with SpeechRecognizer(library, model_path) as recognizer:
        return recognizer.transcribe(audio_path)


def _format_transcription(original, get_punctuator, request_id=None):
    # The app uses native punctuation. Keep Horizon only for explicit local comparison runs.
    if not original or not original.strip():
        payload = {'text': '', 'punctuation': 'unchanged'}
    elif get_punctuator is None:
        payload = {'text': original, 'punctuation': 'unchanged'}
    else:
        # Never silently mark incomplete punctuation as success.
        punctuated = get_punctuator()(original)
        payload = {'text': punctuated, 'punctuation': 'applied' if original != punctuated else 'unchanged'}
    if request_id is not None:
        payload['id'] = request_id
    return payload


class _IdleLineReader:
    """Read newline-delimited UTF-8 lines directly from a pipe FD so select() never misses buffered bytes."""

    def __init__(self, stream):
        self._fd = stream.fileno()
        self._buffer = bytearray()

    def has_pending_input(self):
        if self._buffer:
            return True
        ready, _, _ = select.select([self._fd], [], [], 0.0)
        return bool(ready)

    def readline(self, timeout):
        deadline = None if timeout is None or timeout <= 0 else time.monotonic() + timeout
        while True:
            newline = self._buffer.find(b'\n')
            if newline != -1:
                line = bytes(self._buffer[:newline + 1])
                del self._buffer[:newline + 1]
                return line.decode('utf-8')
            remaining = None if deadline is None else max(0.0, deadline - time.monotonic())
            if deadline is not None and remaining == 0.0:
                return None
            ready, _, _ = select.select([self._fd], [], [], remaining)
            if not ready:
                return None
            chunk = os.read(self._fd, 4096)
            if not chunk:
                if self._buffer:
                    line = bytes(self._buffer)
                    self._buffer.clear()
                    return line.decode('utf-8')
                return ''
            self._buffer.extend(chunk)


def run_worker(library, model_path, horizon_dir, idle_timeout, *, eager_horizon=False, warmup_runs=0):
    punctuator = None
    punctuator_error = None
    punctuator_ready = threading.Event()
    horizon_thread = None

    def _load_horizon_in_background():
        nonlocal punctuator, punctuator_error
        try:
            punctuator = Punctuator(horizon_dir)
        except Exception as error:
            punctuator_error = error
        finally:
            punctuator_ready.set()

    if eager_horizon and horizon_dir is not None:
        # Overlap Horizon ONNX session initialization with HaaS model loading so cold starts do not serialize both.
        horizon_thread = threading.Thread(target=_load_horizon_in_background, daemon=True)
        horizon_thread.start()

    def get_punctuator():
        nonlocal punctuator
        if horizon_thread is not None:
            punctuator_ready.wait()
            if punctuator_error is not None:
                raise punctuator_error
            return punctuator
        if punctuator is None:
            punctuator = Punctuator(horizon_dir)
        return punctuator

    reader = _IdleLineReader(sys.stdin)
    try:
        with SpeechRecognizer(library, model_path) as recognizer:
            if warmup_runs > 0 and not reader.has_pending_input():
                import numpy as np
                # Warm Metal/graph pipelines during recording idle time; skip immediately if a real request is already waiting.
                silence = np.zeros(8000, dtype=np.float32)
                for _ in range(warmup_runs):
                    if reader.has_pending_input():
                        break
                    try:
                        recognizer.transcribe_samples(silence, 16000)
                    except Exception:
                        break
            while True:
                raw_line = reader.readline(idle_timeout)
                # Exit cleanly on either idle timeout (None) or parent pipe EOF ('').
                if raw_line is None or raw_line == '':
                    break
                stripped = raw_line.strip()
                if not stripped:
                    continue
                request_id = None
                try:
                    request = json.loads(stripped)
                    if not isinstance(request, dict):
                        raise ValueError('Invalid request payload')
                    if request.get('cmd') == 'shutdown':
                        break
                    request_id = request.get('id')
                    audio_path = request.get('audio')
                    if not audio_path:
                        raise ValueError('Missing audio path')

                    def emit_progress(*, chunk_index, chunk_count, processed_sec, total_sec, elapsed_sec, chunk_text):
                        event = {
                            'type': 'progress',
                            'chunk_index': chunk_index,
                            'chunk_count': chunk_count,
                            'processed_sec': round(processed_sec, 3),
                            'total_sec': round(total_sec, 3),
                            'elapsed_sec': round(elapsed_sec, 3),
                            'chunk_text': chunk_text,
                        }
                        if request_id is not None:
                            event['id'] = request_id
                        print(json.dumps(event, ensure_ascii=False), flush=True)

                    original, chunk_count = recognizer.transcribe_chunked(Path(audio_path), on_chunk=emit_progress)
                    try:
                        response = _format_transcription(
                            original, get_punctuator if horizon_dir is not None else None, request_id=request_id
                        )
                    except Exception as punct_error:
                        if original and original.strip():
                            raise PartialTranscriptionError(
                                punct_error,
                                partial_text=original,
                                completed_chunks=chunk_count,
                                chunk_count=chunk_count,
                            ) from punct_error
                        raise
                except PartialTranscriptionError as error:
                    # Surface already-recognized chunks via structured protocol fields so Swift can save partial history.
                    response = {
                        'error': type(error.cause).__name__,
                        'partial_text': error.partial_text,
                        'completed_chunks': error.completed_chunks,
                        'chunk_count': error.chunk_count,
                    }
                    if request_id is not None:
                        response['id'] = request_id
                except Exception as error:
                    # Do not emit recognized text or arbitrary input values in diagnostics.
                    response = {'error': type(error).__name__}
                    if request_id is not None:
                        response['id'] = request_id
                print(json.dumps(response, ensure_ascii=False), flush=True)
    finally:
        if horizon_thread is not None:
            horizon_thread.join(timeout=5.0)


def monitor_parent(parent):
    while True:
        time.sleep(1)
        if os.getppid() != parent: os._exit(1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--models', type=Path, required=True)
    parser.add_argument('--audio', type=Path)
    parser.add_argument('--worker', action='store_true')
    parser.add_argument('--idle-timeout', type=float, default=60.0)
    parser.add_argument('--comparison-horizon', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--eager-horizon', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--warmup', type=int, default=0)
    args = parser.parse_args()

    root = Path(__file__).resolve().parent
    library = root / 'libspeech.4.dylib'
    # This pinned Haas v1.5 route uses speech.cpp's default verbatim mode.
    # Autokoe's existing filler ON/OFF and custom list own all cleanup.
    haas_model = args.models / 'HaaS/Haas-629M-ja-v1.5-Q4_K.gguf'
    horizon_dir = args.models / 'Horizon' if args.comparison_horizon else None

    if args.worker:
        run_worker(
            library,
            haas_model,
            horizon_dir,
            args.idle_timeout,
            eager_horizon=args.eager_horizon,
            warmup_runs=max(0, args.warmup),
        )
        return

    if args.audio is None:
        parser.error('--audio is required unless --worker is set')

    threading.Thread(target=monitor_parent, args=(os.getppid(),), daemon=True).start()
    original = recognize(library, haas_model, args.audio)
    result = _format_transcription(original, (lambda: Punctuator(horizon_dir)) if horizon_dir is not None else None)
    print(json.dumps(result, ensure_ascii=False), flush=True)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        # Do not emit recognized text or arbitrary input values in diagnostics.
        print(json.dumps({'error': type(error).__name__}), flush=True)
        sys.exit(1)
