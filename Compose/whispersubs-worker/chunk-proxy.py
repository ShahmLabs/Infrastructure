#!/usr/bin/env python3
"""Chunking SRT proxy for the existing WhisperSubs worker. Python standard library only."""
import audioop
import email.policy
import email.parser
import http.client
import io
import json
import os
import re
import tempfile
import threading
import urllib.parse
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from whisper_admission import Client as AWACClient, keyfile as awac_keyfile

UPSTREAM_HOST = os.environ.get('UPSTREAM_HOST', 'whisper-subs-worker')
UPSTREAM_PORT = int(os.environ.get('UPSTREAM_PORT', '8080'))
CHUNK_SECONDS = int(os.environ.get('CHUNK_SECONDS', '120'))
MAX_BYTES = int(os.environ.get('MAX_UPLOAD_BYTES', str(350 * 1024 * 1024)))
MAX_CUE_SECONDS = float(os.environ.get('MAX_CUE_SECONDS', '15'))
SILENCE_RMS = int(os.environ.get('SILENCE_RMS', '35'))
MIN_TAIL_SECONDS = float(os.environ.get('MIN_TAIL_SECONDS', '0.10'))
lock = threading.Lock()
STAMP = re.compile(r'^(\d{2,}):(\d\d):(\d\d)[,.](\d\d\d)$')
TIMING = re.compile(r'^\s*(\d{2,}:\d\d:\d\d[,.]\d\d\d)\s*-->\s*(\d{2,}:\d\d:\d\d[,.]\d\d\d)\s*$')

def seconds(stamp):
    m = STAMP.fullmatch(stamp.strip())
    if not m:
        raise ValueError('Malformed SRT timestamp: ' + repr(stamp))
    h, mi, s, ms = map(int, m.groups())
    if mi >= 60 or s >= 60:
        raise ValueError('Out of range SRT timestamp')
    return h * 3600 + mi * 60 + s + ms / 1000

def stamp(seconds_value):
    t = round(max(0.0, seconds_value) * 1000)
    return f'{t//3600000:02}:{(t//60000)%60:02}:{(t//1000)%60:02},{t%1000:03}'

def split_long_cue(start, end, text):
    """Split an overlong cue without losing text. Durations are proportional to word count.

    No invented speech timestamps: this is an approximate subdivision of one existing cue.
    """
    duration = end - start
    if duration <= MAX_CUE_SECONDS:
        return [(start, end, text)]
    words = text.split()
    count = int(__import__('math').ceil(duration / MAX_CUE_SECONDS))
    if len(words) < count:
        # Preserve real text and timestamps instead of failing the full file.
        # A long cue is valid SRT, even when it exceeds the preferred display duration.
        print(f'[chunk-proxy] retaining unsplittable long cue duration={duration:.2f}s words={len(words)}', flush=True)
        return [(start, end, text)]
    # Prefer word boundaries, retaining all tokens in the original order.
    groups = []
    for idx in range(count):
        a = round(idx * len(words) / count)
        b = round((idx + 1) * len(words) / count)
        groups.append(' '.join(words[a:b]))
    result = []
    for idx, group in enumerate(groups):
        a = start + duration * idx / count
        b = start + duration * (idx + 1) / count
        if b - a > MAX_CUE_SECONDS + 1e-7 or not group:
            raise ValueError('Unsafe long-cue split')
        result.append((a, b, group))
    print(f'[chunk-proxy] split overlong cue duration={duration:.2f}s into {count} cues', flush=True)
    return result

def parse_srt(body, chunk_duration, allow_empty=False):
    value = body.decode('utf-8-sig', errors='replace').replace('\r\n', '\n').strip()
    if not value:
        if allow_empty:
            print('[chunk-proxy] empty SRT accepted for low-energy chunk', flush=True)
            return []
        raise ValueError('Empty SRT output for non-silent audio')
    blocks = re.split(r'\n\s*\n', value)
    cues = []
    dropped_zero = 0
    for block in blocks:
        lines = block.splitlines()
        if lines and lines[0].strip().isdigit():
            lines = lines[1:]
        if len(lines) < 2:
            raise ValueError('Invalid SRT cue block')
        m = TIMING.fullmatch(lines[0])
        if not m:
            raise ValueError('Invalid SRT timing: ' + repr(lines[0][:150]))
        start, end = seconds(m.group(1)), seconds(m.group(2))
        # whisper.cpp sometimes emits an empty-duration cue after millisecond rounding.
        # Discard only that unusable cue, not the whole 2-minute chunk.
        if end <= start:
            if end == start:
                dropped_zero += 1
                continue
            raise ValueError(f'Reversed cue duration: {start:.2f}-{end:.2f} sec')
        if start < 0:
            raise ValueError(f'Negative cue start: {start:.2f} sec')
        # Whisper can return cues that extend beyond the actual (short final) chunk.
        # Remove fully out-of-range cues and trim only cues that start inside audio.
        if start >= chunk_duration:
            print(f'[chunk-proxy] discarded cue outside audio start={start:.2f}s chunk={chunk_duration:.2f}s', flush=True)
            continue
        if end > chunk_duration:
            print(f'[chunk-proxy] clipped cue end={end:.2f}s to chunk={chunk_duration:.2f}s', flush=True)
            end = chunk_duration
        if end - start < 0.001:
            dropped_zero += 1
            continue
        text = '\n'.join(lines[1:]).strip()
        if not text:
            raise ValueError('Empty SRT cue text')
        cues.extend(split_long_cue(start, end, text))
    for i in range(1, len(cues)):
        if cues[i][0] + .05 < cues[i-1][0]:
            raise ValueError('Non-monotonic SRT timestamps')
    if dropped_zero:
        print(f'[chunk-proxy] filtered zero-duration cues={dropped_zero}', flush=True)
    if not cues and not allow_empty:
        raise ValueError('No valid SRT cues for non-silent audio')
    return cues

def multipart_parts(raw, content_type):
    # Parse only headers as MIME. Decoding the WAV as email text multiplies peak RAM.
    parser = email.parser.BytesHeaderParser(policy=email.policy.default)
    msg = parser.parsebytes(b'Content-Type: ' + content_type.encode('latin1') + b'\r\n\r\n')
    boundary = msg.get_boundary()
    if msg.get_content_type() != 'multipart/form-data' or not boundary or len(boundary) > 70:
        raise ValueError('Expected multipart form-data')
    marker = b'--' + boundary.encode('ascii')
    parts = {}
    offset = 0
    while raw.startswith(marker, offset):
        offset += len(marker)
        if raw.startswith(b'--', offset):
            break
        if not raw.startswith(b'\r\n', offset):
            raise ValueError('Malformed multipart separator')
        offset += 2
        end = raw.find(b'\r\n\r\n', offset, offset + 16384)
        if end < 0:
            raise ValueError('Missing multipart headers')
        part = parser.parsebytes(raw[offset:end+4])
        start = end + 4
        end = raw.find(b'\r\n' + marker, start)
        if end < 0:
            raise ValueError('Incomplete multipart upload')
        name = part.get_param('name', header='content-disposition')
        if name:
            parts[name] = (raw[start:end], part.get_filename(), part.get_content_type())
        offset = end + 2
    if 'file' not in parts:
        raise ValueError('Missing file upload')
    return parts

def form_data(parts, audio):
    boundary = 'wschunk' + os.urandom(12).hex()
    out = io.BytesIO()
    for name, (data, filename, ct) in parts.items():
        if name == 'file':
            data, filename, ct = audio, 'audio.wav', 'audio/wav'
        out.write(f'--{boundary}\r\n'.encode())
        out.write(f'Content-Disposition: form-data; name="{name}"'.encode())
        if filename:
            out.write(f'; filename="{filename}"'.encode())
        out.write(b'\r\n')
        if filename:
            out.write(f'Content-Type: {ct}\r\n'.encode())
        out.write(b'\r\n')
        out.write(data)
        out.write(b'\r\n')
    out.write(f'--{boundary}--\r\n'.encode())
    return out.getvalue(), f'multipart/form-data; boundary={boundary}'

def upstream(path, data=None, content_type=None, method='POST'):
    conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=900)
    try:
        headers = {}
        if content_type:
            headers['Content-Type'] = content_type
        conn.request(method, path, body=data, headers=headers)
        resp = conn.getresponse()
        body = resp.read(MAX_BYTES + 1)
        if len(body) > MAX_BYTES:
            raise ValueError('Upstream response too large')
        return resp.status, dict(resp.getheaders()), body
    finally:
        conn.close()

def wav_data(audio):
    with wave.open(io.BytesIO(audio), 'rb') as w:
        ch, rate, width, count = w.getnchannels(), w.getframerate(), w.getsampwidth(), w.getnframes()
        if ch != 1 or width != 2 or rate != 16000 or w.getcomptype() != 'NONE':
            raise ValueError(f'Expected PCM 16kHz mono 16-bit WAV, got {rate}Hz {ch}ch {width}B')
        samples = w.readframes(count)
    return samples, rate, count

def wav_chunk(samples, rate, start_frame, end_frame):
    buf = io.BytesIO()
    with wave.open(buf, 'wb') as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(samples[start_frame*2:end_frame*2])
    return buf.getvalue()

class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, fmt, *args):
        print(f'[chunk-proxy] {self.address_string()} {fmt % args}', flush=True)
    def send_bytes(self, status, content, ctype='text/plain; charset=utf-8'):
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(content)))
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(content)
    def do_HEAD(self):
        self.do_GET()
    def do_GET(self):
        if self.path not in ('/health', '/', '/v1/audio/transcriptions', '/v1/audio/translations'):
            return self.send_bytes(404, b'Not found')
        try:
            code, _, body = upstream('/health', method='GET')
            self.send_bytes(code, body, 'application/json')
        except Exception as exc:
            self.send_bytes(503, json.dumps({'status':'error','error':str(exc)}).encode(), 'application/json')
    def do_POST(self):
        if self.path not in ('/v1/audio/transcriptions', '/v1/audio/translations'):
            return self.send_bytes(404, b'Not found')
        try:
            client = AWACClient(os.environ['AWAC_ADMISSION_HOST'], int(os.environ['AWAC_ADMISSION_PORT']), awac_keyfile(os.environ['AWAC_ADMISSION_KEY']))
            admission = client.command('enter')
        except Exception:
            self.close_connection = True
            return self.send_bytes(503, b'AWAC admission unavailable')
        if not admission['admitted']:
            self.close_connection = True
            return self.send_bytes(503, b'AWAC training maintenance')
        self.awac_uncertain = False
        try:
            self._awac_post()
        finally:
            if not self.awac_uncertain:
                # If release cannot be confirmed, host retains the ticket or has already released it.
                try: client.command('leave', admission['token'])
                except Exception: print('[chunk-proxy] AWAC ticket release unconfirmed', flush=True)
    def _awac_upstream(self, *args):
        self.awac_uncertain = True
        result = upstream(*args)
        if result[0] == 200:
            self.awac_uncertain = False
        return result
    def _awac_post(self):
        if self.path not in ('/v1/audio/transcriptions', '/v1/audio/translations'):
            return self.send_bytes(404, b'Not found')
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if length <= 0 or length > MAX_BYTES:
                return self.send_bytes(413, b'Invalid or oversized upload')
            with lock:
                raw = self.rfile.read(length)
                ct = self.headers.get('Content-Type', '')
                parts = multipart_parts(raw, ct)
                requested_format = parts.get('response_format', (b'srt', None, None))[0].decode(errors='replace').strip()
                if requested_format != 'srt':
                    status, headers, result = self._awac_upstream(self.path, raw, ct)
                    return self.send_bytes(status, result, headers.get('Content-Type', 'text/plain'))
                del raw
                samples, rate, frames = wav_data(parts['file'][0])
                parts['file'] = (b'', 'audio.wav', 'audio/wav')
                duration = frames / rate
                print(f'[chunk-proxy] request={self.path}, audio={duration:.1f}s, chunk_size={CHUNK_SECONDS}s', flush=True)
                all_cues = []
                start = 0
                idx = 0
                while start < frames:
                    end = min(frames, start + CHUNK_SECONDS * rate)
                    # Merge a tiny remainder with the preceding full chunk.
                    # Otherwise whisper.cpp receives <100ms of audio and rejects it.
                    if 0 < frames - end < max(1, round(MIN_TAIL_SECONDS * rate)):
                        print(f'[chunk-proxy] merged trailing {(frames-end)/rate:.3f}s into chunk={idx}', flush=True)
                        end = frames
                    # No overlapping samples. Every output cue offset is calculated from the exact audio frame.
                    segment = wav_chunk(samples, rate, start, end)
                    chunk_samples = samples[start*2:end*2]
                    low_energy = audioop.rms(chunk_samples, 2) <= SILENCE_RMS
                    if low_energy:
                        print(f'[chunk-proxy] silent chunk={idx} rms={audioop.rms(chunk_samples, 2)} skipped', flush=True)
                        start = end
                        idx += 1
                        continue
                    payload, content_type = form_data(parts, segment)
                    code, _, result = self._awac_upstream(self.path, payload, content_type)
                    if code != 200:
                        raise ValueError(f'Upstream HTTP {code} chunk {idx}: {result[:250]!r}')
                    cues = parse_srt(result, (end-start) / rate)
                    offset = start / rate
                    for cue_start, cue_end, text in cues:
                        begin = offset + cue_start
                        finish = offset + cue_end
                        if all_cues and begin < all_cues[-1][1]:
                            # Cross-boundary cues may touch; trim previous endpoint, never move the current text.
                            prev = all_cues[-1]
                            if begin <= prev[0]:
                                raise ValueError('Overlapping cues across chunks')
                            all_cues[-1] = (prev[0], begin, prev[2])
                        all_cues.append((begin, finish, text))
                    print(f'[chunk-proxy] chunk={idx} offset={offset:.1f}s cues={len(cues)}', flush=True)
                    start = end
                    idx += 1
                if not all_cues:
                    raise ValueError('No subtitle cues generated for this audio')
                text = '\n\n'.join(f'{i}\n{stamp(a)} --> {stamp(b)}\n{content}' for i, (a,b,content) in enumerate(all_cues, 1)) + '\n'
                self.send_bytes(200, text.encode('utf-8'), 'text/plain; charset=utf-8')
        except Exception as exc:
            print('[chunk-proxy] ERROR: '+repr(exc), flush=True)
            self.send_bytes(502, json.dumps({'error':str(exc)}).encode(), 'application/json')

if __name__ == '__main__':
    print(f'[chunk-proxy] serving port 8080 upstream={UPSTREAM_HOST}:{UPSTREAM_PORT} chunk={CHUNK_SECONDS}s', flush=True)
    ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
