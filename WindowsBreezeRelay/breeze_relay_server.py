#!/usr/bin/env python3
"""
折卷 DuoReader - Windows Breeze 异步批量语音合成中转服务 (v2: 固定声纹锚点 + 队列清理)
零第三方依赖（仅使用 Python 3 标准库），支持动态公网 IP + Token 鉴权 + SQLite 断点续跑 + 固定音色声纹锁定。

启动示例：
  python breeze_relay_server.py --port 7890 --breeze-url http://127.0.0.1:7860/v1/audio/speech --no-tunnel
"""

import argparse
import base64
import datetime
import io
import json
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = BASE_DIR / "relay_data"
AUDIO_DIR = DATA_DIR / "audio"
REFS_DIR = DATA_DIR / "refs"
ANCHORS_DIR = DATA_DIR / "anchors"
DB_PATH = DATA_DIR / "jobs.db"
BEACON_CFG_PATH = BASE_DIR / "beacon_config.json"
CLOUD_TUNNEL_CFG_PATH = BASE_DIR / "cloud_tunnel_config.json"
CLOUDFLARED_PATH = BASE_DIR / "cloudflared.exe"

CONFIG = {
    "breeze_url": "http://127.0.0.1:7860/v1/audio/speech",
    "upstream_mode": "breeze",  # "breeze" or "openai"
    "token": "",
    "sample_rate": 24000,
    "prefer_m4a": True,
    "port": 7890,
    "public_port": 7890,
    "enable_tunnel": True,
    "retain_days": 7,
    "pulled_retain_hours": 24,
    "max_cache_mb": 2048,
}

LIVE_ENDPOINTS = {
    "lanURL": "",
    "ipv4URL": "",
    "ipv6URL": "",
    "tunnelURL": "",
    "updatedAt": "",
}
ENDPOINTS_LOCK = threading.Lock()
BEACON_WAKE = threading.Event()

# Built-in fixed male anchor definitions (auto-generated on first use & saved permanently as WAV anchors!)
DEFAULT_ANCHOR_TEXT = "书接上回，大千世界风云变幻，山河万里尽在眼前。无论前路多少坎坷，且听我娓娓道来。"

BUILTIN_ANCHOR_SPECS = [
    {
        "id": "fixed_storyteller",
        "name": "沉稳说书男声（固定声纹）",
        "style_tag": "固定男声 · 推荐",
        "instruction": "声音低沉温暖、富有故事感和沧桑韵味的成熟中文男声，像专业有声书主播娓娓道来，咬字清晰，节奏沉稳。",
        "ref_text": DEFAULT_ANCHOR_TEXT,
        "cfg_scale": 1.5,
        "seed": 42,
        "is_builtin": 1,
    },
    {
        "id": "fixed_magnetic",
        "name": "低沉磁性男声（固定声纹）",
        "style_tag": "固定男声 · 深夜",
        "instruction": "低沉富有磁性的成熟男声，音色浑厚克制，吐字从容，适合修仙玄幻、权谋悬疑长篇有声书。",
        "ref_text": DEFAULT_ANCHOR_TEXT,
        "cfg_scale": 1.5,
        "seed": 108,
        "is_builtin": 1,
    },
    {
        "id": "fixed_xianxia",
        "name": "清朗青年男声（固定声纹）",
        "style_tag": "固定男声 · 青年",
        "instruction": "清朗沉静的青年中文男声，声音干净通透，语速平稳自然，带有书卷气与少年意气。",
        "ref_text": DEFAULT_ANCHOR_TEXT,
        "cfg_scale": 1.5,
        "seed": 256,
        "is_builtin": 1,
    },
]

HAS_FFMPEG = shutil.which("ffmpeg") is not None
DB_LOCK = threading.Lock()
BREEZE_GEN_LOCK = threading.Lock()
WAKE_EVENT = threading.Event()
CANCELLED_JOBS = set()


def now_iso():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def init_storage():
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    AUDIO_DIR.mkdir(parents=True, exist_ok=True)
    REFS_DIR.mkdir(parents=True, exist_ok=True)
    ANCHORS_DIR.mkdir(parents=True, exist_ok=True)
    with DB_LOCK:
        conn = sqlite3.connect(DB_PATH)
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS jobs (
                id TEXT PRIMARY KEY,
                batch_id TEXT,
                book_id TEXT NOT NULL,
                book_title TEXT NOT NULL,
                chapter_id TEXT NOT NULL,
                chapter_index INTEGER NOT NULL,
                chapter_title TEXT NOT NULL,
                paragraphs_json TEXT NOT NULL,
                profile_name TEXT,
                engine_mode TEXT DEFAULT 'breeze',
                instruction TEXT DEFAULT '',
                cfg_scale REAL DEFAULT 1.5,
                seed INTEGER,
                ref_audio_path TEXT,
                ref_text TEXT DEFAULT '',
                voice_anchor_id TEXT DEFAULT '',
                model_name TEXT DEFAULT 'breeze-tts-2',
                voice_name TEXT DEFAULT 'storyteller',
                max_chars INTEGER DEFAULT 160,
                pause_ms INTEGER DEFAULT 300,
                status TEXT DEFAULT 'queued',
                completed_paragraphs INTEGER DEFAULT 0,
                total_paragraphs INTEGER DEFAULT 0,
                error_message TEXT DEFAULT '',
                audio_filename TEXT DEFAULT '',
                duration REAL DEFAULT 0,
                file_size INTEGER DEFAULT 0,
                timeline_json TEXT DEFAULT '[]',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """
        )
        # Upgrade existing DB seamlessly if new columns were missing
        cols = [r[1] for r in conn.execute("PRAGMA table_info(jobs)").fetchall()]
        if "voice_anchor_id" not in cols:
            conn.execute("ALTER TABLE jobs ADD COLUMN voice_anchor_id TEXT DEFAULT ''")
        if "pulled_at" not in cols:
            conn.execute("ALTER TABLE jobs ADD COLUMN pulled_at TEXT DEFAULT ''")

        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS voice_anchors (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                style_tag TEXT DEFAULT '固定男声',
                instruction TEXT DEFAULT '',
                ref_text TEXT NOT NULL,
                audio_filename TEXT DEFAULT '',
                cfg_scale REAL DEFAULT 1.5,
                seed INTEGER DEFAULT 42,
                duration REAL DEFAULT 0,
                is_builtin INTEGER DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """
        )
        ts = now_iso()
        for spec in BUILTIN_ANCHOR_SPECS:
            existing = conn.execute(
                "SELECT id FROM voice_anchors WHERE id=?", (spec["id"],)
            ).fetchone()
            if not existing:
                conn.execute(
                    """
                    INSERT INTO voice_anchors (
                        id, name, style_tag, instruction, ref_text, audio_filename,
                        cfg_scale, seed, duration, is_builtin, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, '', ?, ?, 0, ?, ?, ?)
                    """,
                    (
                        spec["id"],
                        spec["name"],
                        spec["style_tag"],
                        spec["instruction"],
                        spec["ref_text"],
                        spec["cfg_scale"],
                        spec["seed"],
                        spec["is_builtin"],
                        ts,
                        ts,
                    ),
                )

        # Resume interrupted jobs after Windows restart
        conn.execute(
            "UPDATE jobs SET status='queued', completed_paragraphs=0 WHERE status='generating'"
        )
        conn.commit()
        conn.close()


def db_exec(sql, params=(), fetchone=False, fetchall=False):
    with DB_LOCK:
        conn = sqlite3.connect(DB_PATH)
        conn.row_factory = sqlite3.Row
        cur = conn.execute(sql, params)
        result = None
        if fetchone:
            row = cur.fetchone()
            result = dict(row) if row else None
        elif fetchall:
            result = [dict(r) for r in cur.fetchall()]
        conn.commit()
        conn.close()
        return result


def split_long_paragraph(text: str, max_len: int):
    text = text.strip()
    if len(text) <= max_len:
        return [text] if text else []
    seps = set("。！？；!?;…")
    chunks = []
    buf = []
    for ch in text:
        buf.append(ch)
        if (ch in seps and len(buf) >= max_len // 2) or len(buf) >= max_len:
            part = "".join(buf).strip()
            if part:
                chunks.append(part)
            buf = []
    rem = "".join(buf).strip()
    if rem:
        if chunks and len(chunks[-1]) + len(rem) <= max_len + 30:
            chunks[-1] += rem
        else:
            chunks.append(rem)
    return chunks


def extract_pcm_from_response(raw: bytes, fallback_rate: int, content_type: str = "", force_raw_pcm: bool = False):
    ct = (content_type or "").lower()
    # Explicit raw PCM (e.g. Breeze TTS 2 returns `audio/pcm`): NEVER run MP3 magic-byte guessing!
    # Raw 16-bit PCM negative samples like -1..-8192 frequently start with 0xFF 0xE0..0xFF, which
    # previously false-triggered MP3 sniffing and caused ffmpeg to fail with exit status 1!
    if force_raw_pcm or "audio/pcm" in ct or "audio/l16" in ct:
        if len(raw) >= 44 and raw[:4] == b"RIFF" and raw[8:12] == b"WAVE":
            try:
                with wave.open(io.BytesIO(raw), "rb") as wf:
                    if wf.getnchannels() == 1 and wf.getsampwidth() == 2:
                        return wf.readframes(wf.getnframes()), wf.getframerate()
            except Exception:
                pass
        even = (len(raw) // 2) * 2
        return raw[:even], fallback_rate

    if len(raw) >= 44 and raw[:4] == b"RIFF" and raw[8:12] == b"WAVE":
        try:
            with wave.open(io.BytesIO(raw), "rb") as wf:
                if wf.getnchannels() == 1 and wf.getsampwidth() == 2:
                    return wf.readframes(wf.getnframes()), wf.getframerate()
        except Exception:
            pass

    is_mp3_header = ("audio/mpeg" in ct or "audio/mp3" in ct)
    is_compressed = (
        raw[:3] == b"ID3"
        or (is_mp3_header and len(raw) >= 2 and raw[0] == 0xFF and (raw[1] & 0xE0) == 0xE0)
        or raw[:4] in (b"fLaC", b"OggS")
        or (len(raw) >= 8 and raw[4:8] == b"ftyp")
        or "audio/mp4" in ct
        or "audio/ogg" in ct
        or "audio/flac" in ct
    )
    if is_compressed and HAS_FFMPEG:
        try:
            proc = subprocess.run(
                [
                    "ffmpeg",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-i",
                    "pipe:0",
                    "-f",
                    "s16le",
                    "-acodec",
                    "pcm_s16le",
                    "-ac",
                    "1",
                    "-ar",
                    str(fallback_rate),
                    "pipe:1",
                ],
                input=raw,
                capture_output=True,
                check=True,
            )
            if proc.stdout:
                return proc.stdout, fallback_rate
        except Exception as exc:
            print(f"[PCM] ffmpeg decode fallback to raw PCM: {exc}", flush=True)

    even = (len(raw) // 2) * 2
    return raw[:even], fallback_rate


def ensure_breeze_warm():
    """Trigger lazy-loaded Breeze TTS /warm endpoint if present and wait until ready."""
    url = CONFIG["breeze_url"]
    if CONFIG["upstream_mode"] != "breeze":
        return
    base = url.split("/v1/")[0].rstrip("/")
    try:
        warm_req = urllib.request.Request(f"{base}/warm", data=b"", method="POST")
        with urllib.request.urlopen(warm_req, timeout=10) as _:
            pass
    except Exception:
        return
    for _ in range(60):
        try:
            with urllib.request.urlopen(f"{base}/health", timeout=5) as resp:
                if resp.status == 200:
                    return
        except urllib.error.HTTPError as e:
            if e.code not in (503, 425, 202):
                return
        except Exception:
            return
        time.sleep(2.0)


def write_wav(path: Path, pcm: bytes, sample_rate: int):
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm)


def call_breeze_raw(
    text: str,
    instruction: str,
    cfg_scale: float,
    seed,
    ref_audio_path: str | None = None,
    ref_text: str = "",
):
    """Low-level Breeze TTS 2 multipart call protected by single-GPU lock."""
    url = CONFIG["breeze_url"]
    fallback_rate = int(CONFIG["sample_rate"])

    boundary = f"DuoRelay-{uuid.uuid4().hex}"
    body = bytearray()

    def add_field(name, value):
        body.extend(f"--{boundary}\r\n".encode("utf-8"))
        body.extend(
            f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode("utf-8")
        )
        body.extend(f"{value}\r\n".encode("utf-8"))

    add_field("text", text)
    add_field("cfg_scale", f"{float(cfg_scale):.2f}")
    if instruction:
        add_field("instruction", instruction)
    if seed is not None:
        add_field("seed", str(seed))

    if ref_audio_path and os.path.isfile(ref_audio_path) and ref_text.strip():
        with open(ref_audio_path, "rb") as rf:
            ref_bytes = rf.read()
        fname = os.path.basename(ref_audio_path)
        ext = os.path.splitext(fname)[1].lower()
        mime = "audio/mpeg" if ext == ".mp3" else ("audio/mp4" if ext == ".m4a" else "audio/wav")
        body.extend(f"--{boundary}\r\n".encode("utf-8"))
        body.extend(
            f'Content-Disposition: form-data; name="ref_audio"; filename="{fname}"\r\n'.encode(
                "utf-8"
            )
        )
        body.extend(f"Content-Type: {mime}\r\n\r\n".encode("utf-8"))
        body.extend(ref_bytes)
        body.extend(b"\r\n")
        add_field("ref_text", ref_text.strip())

    body.extend(f"--{boundary}--\r\n".encode("utf-8"))
    req = urllib.request.Request(
        url,
        data=bytes(body),
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
        method="POST",
    )

    with BREEZE_GEN_LOCK:
        ensure_breeze_warm()
        for attempt in range(3):
            try:
                with urllib.request.urlopen(req, timeout=240) as resp:
                    ct = resp.headers.get("Content-Type", "")
                    raw = resp.read()
                    if not raw:
                        raise RuntimeError("Upstream TTS returned empty audio")
                    return extract_pcm_from_response(raw, fallback_rate, content_type=ct, force_raw_pcm=True)
            except urllib.error.HTTPError as e:
                if e.code == 409 and attempt < 2:
                    time.sleep(2.5)
                    continue
                raise


def materialize_anchor_audio(anchor_id: str, regenerate: bool = False) -> dict:
    """Ensure a fixed voice anchor has its permanent WAV reference clip on disk (generates once via Breeze)."""
    row = db_exec("SELECT * FROM voice_anchors WHERE id=?", (anchor_id,), fetchone=True)
    if not row:
        raise KeyError(f"Voice anchor '{anchor_id}' not found")

    existing_file = row.get("audio_filename") or ""
    existing_path = ANCHORS_DIR / existing_file if existing_file else None
    if not regenerate and existing_path and existing_path.is_file() and existing_path.stat().st_size > 2000:
        return row

    # Synthesize the clean 6-8s fixed anchor clip using Voice Design ONCE, then lock it permanently!
    anchor_seed = row.get("seed")
    if regenerate:
        anchor_seed = int(time.time() * 1000) % 100000
    pcm, rate = call_breeze_raw(
        text=row["ref_text"],
        instruction=row["instruction"] or "声音低沉温暖、富有故事感的中文男声。",
        cfg_scale=3.5,  # strong voice design ONLY when minting the initial anchor clip
        seed=anchor_seed if anchor_seed is not None else 42,
        ref_audio_path=None,
        ref_text="",
    )
    fname = f"{anchor_id}.wav"
    fpath = ANCHORS_DIR / fname
    write_wav(fpath, pcm, rate)
    dur = round(len(pcm) / float(rate * 2), 2)
    db_exec(
        "UPDATE voice_anchors SET audio_filename=?, duration=?, seed=?, updated_at=? WHERE id=?",
        (fname, dur, anchor_seed, now_iso(), anchor_id),
    )
    print(f"[Anchor] Locked fixed voice '{row['name']}' ({anchor_id}) -> {fname} ({dur}s)", flush=True)
    return db_exec("SELECT * FROM voice_anchors WHERE id=?", (anchor_id,), fetchone=True)


def resolve_job_voice_reference(job: dict):
    """
    Guarantee 100% consistent timbre across EVERY paragraph and EVERY chapter!
    Priority:
      1. Explicit uploaded ref_audio_path + ref_text on the job
      2. Selected fixed voice_anchor_id (auto-materializing its WAV once and reusing forever!)
      3. Default built-in 'fixed_storyteller' anchor (so Breeze NEVER drifts into random voices!)
    Returns (ref_audio_path, ref_text, effective_instruction, effective_cfg_scale, effective_seed).
    """
    ref_path = job.get("ref_audio_path")
    ref_text = (job.get("ref_text") or "").strip()
    instruction = (job.get("instruction") or "").strip()
    cfg_scale = float(job.get("cfg_scale") or 1.5)
    seed = job.get("seed") if job.get("seed") is not None else 42

    # 1. Explicit uploaded reference clip with matching ref_text
    if ref_path and os.path.isfile(ref_path) and ref_text:
        # Clamp cfg_scale to <= 2.2 in ref_edit_tata mode so instruction never distorts locked voice identity!
        safe_cfg = min(cfg_scale, 2.2)
        eff_inst = instruction or "保持参考音色，语调自然流畅，娓娓道来。"
        return ref_path, ref_text, eff_inst, safe_cfg, seed

    # 2. Fixed Voice Anchor (explicit or default 'fixed_storyteller')
    anchor_id = (job.get("voice_anchor_id") or "").strip() or "fixed_storyteller"
    anchor = db_exec("SELECT * FROM voice_anchors WHERE id=?", (anchor_id,), fetchone=True)
    if not anchor:
        anchor = db_exec("SELECT * FROM voice_anchors ORDER BY is_builtin DESC, created_at ASC LIMIT 1", fetchone=True)
    if anchor:
        anchor = materialize_anchor_audio(anchor["id"], regenerate=False)
        apath = str(ANCHORS_DIR / anchor["audio_filename"])
        # When locked to a voice anchor, keep cfg_scale gentle (1.0~2.0) so Breeze's ref_edit_tata
        # preserves the EXACT locked speaker timbre across 100% of paragraphs & chapters!
        safe_cfg = min(float(anchor.get("cfg_scale") or 1.5), 2.0)
        eff_inst = instruction if instruction else "保持参考音色，语速平稳自然，娓娓道来。"
        return apath, anchor["ref_text"], eff_inst, safe_cfg, (anchor.get("seed") or 42)

    return None, "", instruction, cfg_scale, seed


def call_upstream_tts(text: str, job: dict, resolved_voice: tuple):
    mode = (job.get("engine_mode") or CONFIG["upstream_mode"]).lower()
    fallback_rate = int(CONFIG["sample_rate"])

    if mode == "openai":
        url = CONFIG["breeze_url"]
        payload = {
            "model": job.get("model_name") or "tts-1",
            "input": text,
            "voice": job.get("voice_name") or "onyx",
            "response_format": "wav",
        }
        if job.get("instruction"):
            payload["instructions"] = job["instruction"]
        data = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=data,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=240) as resp:
            ct = resp.headers.get("Content-Type", "")
            raw = resp.read()
            if not raw:
                raise RuntimeError("Upstream TTS returned empty audio")
            return extract_pcm_from_response(raw, fallback_rate, content_type=ct, force_raw_pcm=False)

    ref_path, ref_text, eff_inst, eff_cfg, eff_seed = resolved_voice
    return call_breeze_raw(
        text=text,
        instruction=eff_inst,
        cfg_scale=eff_cfg,
        seed=eff_seed,
        ref_audio_path=ref_path,
        ref_text=ref_text,
    )


def worker_loop():
    print(
        f"[Relay Worker] Ready. Upstream={CONFIG['breeze_url']} | ffmpeg={HAS_FFMPEG}",
        flush=True,
    )
    while True:
        job = db_exec(
            "SELECT * FROM jobs WHERE status='queued' ORDER BY created_at ASC, chapter_index ASC LIMIT 1",
            fetchone=True,
        )
        if not job:
            WAKE_EVENT.wait(timeout=3.0)
            WAKE_EVENT.clear()
            continue

        job_id = job["id"]
        if job_id in CANCELLED_JOBS:
            CANCELLED_JOBS.discard(job_id)
            db_exec(
                "UPDATE jobs SET status='cancelled', updated_at=? WHERE id=?",
                (now_iso(), job_id),
            )
            continue

        paragraphs = json.loads(job["paragraphs_json"])
        total_paras = max(1, len(paragraphs))
        db_exec(
            "UPDATE jobs SET status='generating', completed_paragraphs=0, total_paragraphs=?, error_message='', updated_at=? WHERE id=?",
            (total_paras, now_iso(), job_id),
        )
        print(
            f"[Relay Worker] Start: {job['book_title']} - {job['chapter_title']} ({total_paras}段, anchor={job.get('voice_anchor_id') or 'fixed_storyteller'})",
            flush=True,
        )

        try:
            # Resolve & lock the fixed voice reference ONCE for the entire chapter!
            resolved_voice = resolve_job_voice_reference(job)

            stitched = bytearray()
            sample_rate = int(CONFIG["sample_rate"])
            max_chars = max(60, int(job.get("max_chars") or 160))
            pause_ms = max(0, int(job.get("pause_ms") or 300))
            current_time = 0.0
            segments = []

            for idx, para in enumerate(paragraphs):
                if job_id in CANCELLED_JOBS:
                    raise InterruptedError("Cancelled by user")

                db_exec(
                    "UPDATE jobs SET completed_paragraphs=?, updated_at=? WHERE id=?",
                    (idx, now_iso(), job_id),
                )

                clean = para.strip()
                if not clean:
                    continue

                seg_start = current_time
                for sub in split_long_paragraph(clean, max_chars):
                    if job_id in CANCELLED_JOBS:
                        raise InterruptedError("Cancelled by user")
                    pcm, rate = call_upstream_tts(sub, job, resolved_voice)
                    if not stitched:
                        sample_rate = rate
                    stitched.extend(pcm)
                    current_time += len(pcm) / float(sample_rate * 2)

                seg_end = current_time
                segments.append(
                    {
                        "paragraphIndex": idx,
                        "startTime": round(seg_start, 3),
                        "endTime": round(seg_end, 3),
                        "textPreview": clean[:40],
                    }
                )

                if idx + 1 < len(paragraphs) and pause_ms > 0:
                    sil_bytes = int(sample_rate * pause_ms / 1000) * 2
                    stitched.extend(b"\x00" * sil_bytes)
                    current_time += sil_bytes / float(sample_rate * 2)

            if not stitched:
                raise RuntimeError("No audio synthesized for chapter")

            wav_name = f"{job_id}.wav"
            wav_path = AUDIO_DIR / wav_name
            write_wav(wav_path, bytes(stitched), sample_rate)

            final_name = wav_name
            final_path = wav_path

            if CONFIG["prefer_m4a"] and HAS_FFMPEG:
                m4a_name = f"{job_id}.m4a"
                m4a_path = AUDIO_DIR / m4a_name
                try:
                    subprocess.run(
                        [
                            "ffmpeg",
                            "-y",
                            "-hide_banner",
                            "-loglevel",
                            "error",
                            "-i",
                            str(wav_path),
                            "-c:a",
                            "aac",
                            "-b:a",
                            "96k",
                            "-movflags",
                            "+faststart",
                            str(m4a_path),
                        ],
                        check=True,
                    )
                    wav_path.unlink(missing_ok=True)
                    final_name = m4a_name
                    final_path = m4a_path
                except Exception as exc:
                    print(f"[Relay Worker] ffmpeg m4a fallback to wav: {exc}", flush=True)

            file_size = final_path.stat().st_size
            db_exec(
                """
                UPDATE jobs
                SET status='completed', completed_paragraphs=?, audio_filename=?,
                    duration=?, file_size=?, timeline_json=?, updated_at=?
                WHERE id=?
                """,
                (
                    total_paras,
                    final_name,
                    round(current_time, 2),
                    file_size,
                    json.dumps(segments, ensure_ascii=False),
                    now_iso(),
                    job_id,
                ),
            )
            print(
                f"[Relay Worker] Done: {job['chapter_title']} ({current_time:.1f}s, {file_size/1024:.0f} KB)",
                flush=True,
            )

        except InterruptedError:
            CANCELLED_JOBS.discard(job_id)
            db_exec(
                "UPDATE jobs SET status='cancelled', updated_at=? WHERE id=?",
                (now_iso(), job_id),
            )
            print(f"[Relay Worker] Cancelled: {job['chapter_title']}", flush=True)
        except Exception as exc:
            db_exec(
                "UPDATE jobs SET status='failed', error_message=?, updated_at=? WHERE id=?",
                (str(exc)[:400], now_iso(), job_id),
            )
            print(f"[Relay Worker] Failed: {job['chapter_title']} -> {exc}", flush=True)


def serialize_job(row: dict):
    return {
        "id": row["id"],
        "batchId": row["batch_id"],
        "bookId": row["book_id"],
        "bookTitle": row["book_title"],
        "chapterId": row["chapter_id"],
        "chapterIndex": row["chapter_index"],
        "chapterTitle": row["chapter_title"],
        "profileName": row["profile_name"] or "Windows Breeze",
        "voiceAnchorId": row.get("voice_anchor_id") or "",
        "status": row["status"],
        "completedParagraphs": row["completed_paragraphs"],
        "totalParagraphs": row["total_paragraphs"],
        "errorMessage": row["error_message"] or "",
        "audioFileName": row["audio_filename"] or "",
        "duration": row["duration"] or 0.0,
        "fileSizeBytes": row["file_size"] or 0,
        "createdAt": row["created_at"],
        "updatedAt": row["updated_at"],
    }


def serialize_anchor(row: dict):
    fname = row.get("audio_filename") or ""
    ready = bool(fname and (ANCHORS_DIR / fname).is_file())
    return {
        "id": row["id"],
        "name": row["name"],
        "styleTag": row.get("style_tag") or "固定男声",
        "instruction": row.get("instruction") or "",
        "refText": row.get("ref_text") or DEFAULT_ANCHOR_TEXT,
        "cfgScale": float(row.get("cfg_scale") or 1.5),
        "seed": row.get("seed") if row.get("seed") is not None else 42,
        "duration": float(row.get("duration") or 0.0),
        "isReady": ready,
        "isBuiltin": bool(row.get("is_builtin")),
    }


class RelayHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        print(f"[HTTP] {self.address_string()} - {format % args}", flush=True)

    def read_json_body(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length > 0 else b"{}"
        return json.loads(raw.decode("utf-8"))

    def send_json(self, code: int, obj):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(data)

    def check_auth(self):
        required = CONFIG["token"]
        if not required:
            return True
        auth = self.headers.get("Authorization", "")
        if auth == f"Bearer {required}":
            return True
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if qs.get("token", [""])[0] == required:
            return True
        self.send_json(401, {"error": "Unauthorized: invalid or missing Bearer token"})
        return False

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/":
            rows = db_exec("SELECT status FROM jobs", fetchall=True)
            queued = sum(1 for r in rows if r["status"] == "queued")
            gen = sum(1 for r in rows if r["status"] == "generating")
            done = sum(1 for r in rows if r["status"] == "completed")
            anchors = db_exec("SELECT * FROM voice_anchors", fetchall=True)
            html = f"""<!doctype html><meta charset="utf-8"><title>折卷 Breeze 中转服务</title>
            <style>body{{font-family:system-ui;max-width:760px;margin:40px auto;padding:0 20px;line-height:1.6}}
            .card{{background:#f7f5f0;padding:16px 20px;border-radius:12px;margin:12px 0}} code{{background:#eae6de;padding:2px 6px;border-radius:4px}}</style>
            <h1>折卷 DuoReader · Windows Breeze 异步中转服务 (v2 固定声纹版)</h1>
            <div class="card"><b>状态：</b>运行中 | 上游引擎：<code>{CONFIG['breeze_url']}</code> | 压缩：<code>{'AAC M4A (ffmpeg)' if HAS_FFMPEG else 'WAV PCM'}</code><br>
            <b>任务统计：</b>合成中 {gen} / 排队 {queued} / 已完成 {done} | <b>固定音色库：</b>{len(anchors)} 个</div>"""
            data = html.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return

        if not self.check_auth():
            return

        if path == "/health" or path == "/api/health":
            counts = db_exec(
                "SELECT status, COUNT(*) as c FROM jobs GROUP BY status", fetchall=True
            )
            stats = {r["status"]: r["c"] for r in counts}
            anchors = db_exec("SELECT * FROM voice_anchors ORDER BY is_builtin DESC, created_at ASC", fetchall=True)
            audio_files = [p for p in AUDIO_DIR.iterdir() if p.is_file()] if AUDIO_DIR.is_dir() else []
            audio_mb = round(sum(p.stat().st_size for p in audio_files) / 1048576.0, 2)
            with ENDPOINTS_LOCK:
                ep = dict(LIVE_ENDPOINTS)
            self.send_json(
                200,
                {
                    "ok": True,
                    "service": "DuoReader Breeze Relay v3",
                    "upstreamURL": CONFIG["breeze_url"],
                    "ffmpegEnabled": HAS_FFMPEG and CONFIG["prefer_m4a"],
                    "queued": stats.get("queued", 0),
                    "generating": stats.get("generating", 0),
                    "completed": stats.get("completed", 0),
                    "failed": stats.get("failed", 0),
                    "anchorCount": len(anchors),
                    "audioDir": str(AUDIO_DIR),
                    "audioFileCount": len(audio_files),
                    "audioDiskMB": audio_mb,
                    "retainDays": int(CONFIG["retain_days"]),
                    "pulledRetainHours": int(CONFIG["pulled_retain_hours"]),
                    "maxCacheMB": int(CONFIG["max_cache_mb"]),
                    "lanURL": ep.get("lanURL", ""),
                    "ipv4URL": ep.get("ipv4URL", ""),
                    "ipv6URL": ep.get("ipv6URL", ""),
                    "tunnelURL": ep.get("tunnelURL", ""),
                },
            )
            return

        # Fixed Voice Anchors API
        if path == "/api/anchors":
            rows = db_exec(
                "SELECT * FROM voice_anchors ORDER BY is_builtin DESC, created_at ASC",
                fetchall=True,
            )
            self.send_json(200, {"anchors": [serialize_anchor(r) for r in rows]})
            return

        m_anc_aud = re.match(r"^/api/anchors/([^/]+)/audio$", path)
        if m_anc_aud:
            aid = m_anc_aud.group(1)
            try:
                anchor = materialize_anchor_audio(aid, regenerate=False)
            except KeyError:
                self.send_json(404, {"error": "Voice anchor not found"})
                return
            except Exception as exc:
                self.send_json(500, {"error": f"生成固定音色样本失败：{exc}"})
                return
            fpath = ANCHORS_DIR / anchor["audio_filename"]
            if not fpath.is_file():
                self.send_json(404, {"error": "Anchor audio missing"})
                return
            size = fpath.stat().st_size
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(size))
            self.end_headers()
            with open(fpath, "rb") as af:
                shutil.copyfileobj(af, self.wfile, length=65536)
            return

        if path == "/api/jobs":
            qs = urllib.parse.parse_qs(parsed.query)
            book_id = qs.get("bookId", [None])[0]
            if book_id:
                rows = db_exec(
                    "SELECT * FROM jobs WHERE book_id=? ORDER BY chapter_index ASC, created_at DESC LIMIT 1000",
                    (book_id,),
                    fetchall=True,
                )
            else:
                rows = db_exec(
                    "SELECT * FROM jobs ORDER BY created_at DESC LIMIT 1000", fetchall=True
                )
            self.send_json(200, {"jobs": [serialize_job(r) for r in rows]})
            return

        m_tl = re.match(r"^/api/jobs/([^/]+)/timeline$", path)
        if m_tl:
            job = db_exec("SELECT timeline_json FROM jobs WHERE id=?", (m_tl.group(1),), fetchone=True)
            if not job:
                self.send_json(404, {"error": "Job not found"})
                return
            self.send_json(200, {"segments": json.loads(job["timeline_json"] or "[]")})
            return

        m_aud = re.match(r"^/api/jobs/([^/]+)/audio$", path)
        if m_aud:
            job = db_exec("SELECT audio_filename FROM jobs WHERE id=?", (m_aud.group(1),), fetchone=True)
            if not job or not job["audio_filename"]:
                self.send_json(404, {"error": "Audio not ready"})
                return
            fpath = AUDIO_DIR / job["audio_filename"]
            if not fpath.is_file():
                self.send_json(404, {"error": "Audio file missing on disk"})
                return
            mime = "audio/mp4" if fpath.suffix.lower() == ".m4a" else "audio/wav"
            size = fpath.stat().st_size
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(size))
            self.send_header(
                "Content-Disposition", f'attachment; filename="{fpath.name}"'
            )
            self.end_headers()
            with open(fpath, "rb") as af:
                shutil.copyfileobj(af, self.wfile, length=65536)
            # Mark pulled timestamp so periodic auto-cleanup can reclaim pulled files after pulled_retain_hours!
            db_exec("UPDATE jobs SET pulled_at=? WHERE id=?", (now_iso(), m_aud.group(1)))
            return

        self.send_json(404, {"error": "Not found"})

    def do_POST(self):
        if not self.check_auth():
            return
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        # 1. Clear Queue History / Completed Jobs / Per-Book Cleanup
        if path == "/api/jobs/clear":
            try:
                body = self.read_json_body()
            except Exception as exc:
                self.send_json(400, {"error": f"Invalid JSON: {exc}"})
                return

            scope = (body.get("scope") or "history").lower()
            book_id = (body.get("bookId") or "").strip()

            where_clauses = []
            params = []
            if scope == "completed":
                where_clauses.append("status = 'completed'")
            elif scope == "history":
                where_clauses.append("status IN ('completed', 'failed', 'cancelled')")
            elif scope == "all":
                where_clauses.append("1=1")
            else:
                self.send_json(400, {"error": f"Unknown scope: {scope}"})
                return

            if book_id:
                where_clauses.append("book_id = ?")
                params.append(book_id)

            where_sql = " AND ".join(where_clauses)
            rows = db_exec(f"SELECT id, audio_filename, status FROM jobs WHERE {where_sql}", tuple(params), fetchall=True)
            for r in rows:
                if r["status"] in ("queued", "generating"):
                    CANCELLED_JOBS.add(r["id"])
                if r["audio_filename"]:
                    (AUDIO_DIR / r["audio_filename"]).unlink(missing_ok=True)
            db_exec(f"DELETE FROM jobs WHERE {where_sql}", tuple(params))
            self.send_json(200, {"ok": True, "deletedCount": len(rows), "scope": scope})
            return

        # 2. Generate or Regenerate a Permanent Fixed Voice Anchor on Windows
        if path == "/api/anchors/generate":
            try:
                body = self.read_json_body()
            except Exception as exc:
                self.send_json(400, {"error": f"Invalid JSON: {exc}"})
                return

            existing_id = (body.get("id") or "").strip()
            name = (body.get("name") or "").strip() or "自定义固定男声"
            instruction = (body.get("instruction") or "").strip() or "声音低沉温暖、富有故事感的中文男声，娓娓道来。"
            ref_text = (body.get("refText") or "").strip() or DEFAULT_ANCHOR_TEXT
            style_tag = (body.get("styleTag") or "").strip() or "自定义固定"
            seed = body.get("seed")

            if existing_id:
                row = db_exec("SELECT * FROM voice_anchors WHERE id=?", (existing_id,), fetchone=True)
                if not row:
                    self.send_json(404, {"error": "Anchor not found"})
                    return
                if body.get("instruction"):
                    db_exec("UPDATE voice_anchors SET instruction=?, updated_at=? WHERE id=?", (instruction, now_iso(), existing_id))
                try:
                    updated = materialize_anchor_audio(existing_id, regenerate=True)
                    self.send_json(200, {"ok": True, "anchor": serialize_anchor(updated)})
                except Exception as exc:
                    self.send_json(500, {"error": f"重新生成声纹失败：{exc}"})
                return

            aid = f"custom_{uuid.uuid4().hex[:8]}"
            ts = now_iso()
            db_exec(
                """
                INSERT INTO voice_anchors (
                    id, name, style_tag, instruction, ref_text, audio_filename,
                    cfg_scale, seed, duration, is_builtin, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, '', 1.5, ?, 0, 0, ?, ?)
                """,
                (aid, name, style_tag, instruction, ref_text, seed if seed is not None else int(time.time()) % 100000, ts, ts),
            )
            try:
                created = materialize_anchor_audio(aid, regenerate=False)
                self.send_json(200, {"ok": True, "anchor": serialize_anchor(created)})
            except Exception as exc:
                db_exec("DELETE FROM voice_anchors WHERE id=?", (aid,))
                self.send_json(500, {"error": f"生成固定音色失败：{exc}"})
            return

        # 3. Upload a User Audio Clip and Save as Permanent Fixed Voice Anchor
        if path == "/api/anchors/upload":
            try:
                body = self.read_json_body()
            except Exception as exc:
                self.send_json(400, {"error": f"Invalid JSON: {exc}"})
                return
            name = (body.get("name") or "").strip() or "上传克隆固定音色"
            ref_text = (body.get("refText") or "").strip()
            b64 = body.get("audioBase64") or ""
            orig_name = body.get("fileName") or "ref.wav"
            if not b64 or not ref_text:
                self.send_json(400, {"error": "请同时提供参考音频文件与对应朗读文本 (refText)"})
                return
            try:
                raw_bytes = base64.b64decode(b64)
            except Exception as exc:
                self.send_json(400, {"error": f"音频 Base64 解码失败：{exc}"})
                return
            aid = f"upload_{uuid.uuid4().hex[:8]}"
            ext = Path(orig_name).suffix.lower() or ".wav"
            target_wav = ANCHORS_DIR / f"{aid}.wav"
            tmp_path = ANCHORS_DIR / f"{aid}_raw{ext}"
            tmp_path.write_bytes(raw_bytes)
            dur = 0.0
            try:
                if HAS_FFMPEG:
                    subprocess.run(
                        [
                            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                            "-i", str(tmp_path), "-ac", "1", "-ar", "24000", "-sample_fmt", "s16",
                            str(target_wav),
                        ],
                        check=True,
                    )
                    tmp_path.unlink(missing_ok=True)
                else:
                    shutil.move(str(tmp_path), str(target_wav))
                with wave.open(str(target_wav), "rb") as wf:
                    dur = round(wf.getnframes() / float(wf.getframerate()), 2)
            except Exception:
                if tmp_path.exists():
                    shutil.move(str(tmp_path), str(target_wav))
            ts = now_iso()
            db_exec(
                """
                INSERT INTO voice_anchors (
                    id, name, style_tag, instruction, ref_text, audio_filename,
                    cfg_scale, seed, duration, is_builtin, created_at, updated_at
                ) VALUES (?, ?, '克隆固定', '保持参考音色，语速自然平稳，娓娓道来。', ?, ?, 1.4, 42, ?, 0, ?, ?)
                """,
                (aid, name, ref_text, target_wav.name, dur, ts, ts),
            )
            row = db_exec("SELECT * FROM voice_anchors WHERE id=?", (aid,), fetchone=True)
            self.send_json(200, {"ok": True, "anchor": serialize_anchor(row)})
            return

        # 4. Cancel Single Job
        m_cancel = re.match(r"^/api/jobs/([^/]+)/cancel$", path)
        if m_cancel:
            jid = m_cancel.group(1)
            CANCELLED_JOBS.add(jid)
            db_exec(
                "UPDATE jobs SET status='cancelled', updated_at=? WHERE id=? AND status='queued'",
                (now_iso(), jid),
            )
            self.send_json(200, {"ok": True, "id": jid})
            return

        # 5. Submit Batch Synthesis Job (Locked to Fixed Voice Anchor!)
        if path == "/api/jobs/batch":
            try:
                body = self.read_json_body()
            except Exception as exc:
                self.send_json(400, {"error": f"Invalid JSON: {exc}"})
                return

            book_id = body.get("bookId", "unknown")
            book_title = body.get("bookTitle", "未知小说")
            chapters = body.get("chapters", [])
            if not chapters:
                self.send_json(400, {"error": "chapters is empty"})
                return

            batch_id = f"batch_{uuid.uuid4().hex[:10]}"
            ref_path = None
            if body.get("refAudioBase64"):
                try:
                    ref_bytes = base64.b64decode(body["refAudioBase64"])
                    ext = Path(body.get("refAudioName") or "ref.wav").suffix or ".wav"
                    rf = REFS_DIR / f"{batch_id}{ext}"
                    rf.write_bytes(ref_bytes)
                    ref_path = str(rf)
                except Exception:
                    ref_path = None

            # Default to locked fixed_storyteller anchor if client didn't pass one
            voice_anchor_id = (body.get("voiceAnchorId") or "").strip() or "fixed_storyteller"
            profile_name = body.get("profileName") or "Windows Breeze"
            anchor_row = db_exec("SELECT name FROM voice_anchors WHERE id=?", (voice_anchor_id,), fetchone=True)
            if anchor_row and not ref_path and profile_name == "Windows Breeze":
                profile_name = f"Breeze · {anchor_row['name']}"

            skip_existing = bool(body.get("skipExisting", True))
            existing_chapter_ids = set()
            if skip_existing:
                existing_rows = db_exec(
                    "SELECT chapter_id, status, audio_filename FROM jobs WHERE book_id=? AND status IN ('queued', 'generating', 'completed')",
                    (book_id,),
                    fetchall=True,
                )
                for er in existing_rows:
                    st = er["status"]
                    if st in ("queued", "generating"):
                        existing_chapter_ids.add(er["chapter_id"])
                    elif st == "completed":
                        af = er["audio_filename"] or ""
                        if af and (AUDIO_DIR / af).exists():
                            existing_chapter_ids.add(er["chapter_id"])

            created_ids = []
            skipped_count = 0
            ts = now_iso()
            for ch in chapters:
                jid = f"job_{uuid.uuid4().hex[:12]}"
                cid = ch.get("chapterId") or jid
                if skip_existing and cid in existing_chapter_ids:
                    skipped_count += 1
                    continue
                if skip_existing:
                    existing_chapter_ids.add(cid)
                paras = ch.get("paragraphs") or []
                db_exec(
                    """
                    INSERT INTO jobs (
                        id, batch_id, book_id, book_title, chapter_id, chapter_index,
                        chapter_title, paragraphs_json, profile_name, engine_mode,
                        instruction, cfg_scale, seed, ref_audio_path, ref_text, voice_anchor_id,
                        model_name, voice_name, max_chars, pause_ms,
                        status, completed_paragraphs, total_paragraphs, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', 0, ?, ?, ?)
                    """,
                    (
                        jid,
                        batch_id,
                        book_id,
                        book_title,
                        cid,
                        int(ch.get("chapterIndex", 0)),
                        ch.get("title", "未命名章节"),
                        json.dumps(paras, ensure_ascii=False),
                        profile_name,
                        body.get("engineMode", CONFIG["upstream_mode"]),
                        body.get("instruction", ""),
                        float(body.get("cfgScale", 1.5)),
                        body.get("seed"),
                        ref_path,
                        body.get("refText", ""),
                        voice_anchor_id,
                        body.get("modelName", "breeze-tts-2"),
                        body.get("voiceName", "storyteller"),
                        int(body.get("maxCharsPerChunk", 160)),
                        int(body.get("paragraphPauseMs", 300)),
                        len(paras),
                        ts,
                        ts,
                    ),
                )
                created_ids.append(jid)

            if created_ids:
                WAKE_EVENT.set()
            self.send_json(
                200,
                {
                    "ok": True,
                    "batchId": batch_id,
                    "count": len(created_ids),
                    "skippedCount": skipped_count,
                    "jobIds": created_ids,
                    "voiceAnchorId": voice_anchor_id,
                },
            )
            return

        self.send_json(404, {"error": "Not found"})

    def do_DELETE(self):
        if not self.check_auth():
            return
        parsed = urllib.parse.urlparse(self.path)

        m_del = re.match(r"^/api/jobs/([^/]+)$", parsed.path)
        if m_del:
            jid = m_del.group(1)
            CANCELLED_JOBS.add(jid)
            row = db_exec("SELECT audio_filename FROM jobs WHERE id=?", (jid,), fetchone=True)
            if row and row["audio_filename"]:
                (AUDIO_DIR / row["audio_filename"]).unlink(missing_ok=True)
            db_exec("DELETE FROM jobs WHERE id=?", (jid,))
            self.send_json(200, {"ok": True, "deleted": jid})
            return

        m_anc = re.match(r"^/api/anchors/([^/]+)$", parsed.path)
        if m_anc:
            aid = m_anc.group(1)
            row = db_exec("SELECT * FROM voice_anchors WHERE id=?", (aid,), fetchone=True)
            if not row:
                self.send_json(404, {"error": "Anchor not found"})
                return
            if row.get("is_builtin"):
                self.send_json(400, {"error": "内置固定音色不可删除，可点击「重新抽卡」刷新音色"})
                return
            if row.get("audio_filename"):
                (ANCHORS_DIR / row["audio_filename"]).unlink(missing_ok=True)
            db_exec("DELETE FROM voice_anchors WHERE id=?", (aid,))
            self.send_json(200, {"ok": True, "deleted": aid})
            return

        self.send_json(404, {"error": "Not found"})


# ==============================================================================
# Dynamic Public IPv4/IPv6 Detection, Auto HTTPS Tunnel & Endpoint Beacon
# ==============================================================================

def _direct_http_get(url: str, timeout: float = 6.0) -> str:
    """Bypass any local proxy so we always detect the TRUE home broadband dynamic public IP!"""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(url, headers={"User-Agent": "DuoReaderRelay/3.0"})
    with opener.open(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", errors="ignore").strip()


def detect_lan_ipv4() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.168.1.1", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect(("223.5.5.5", 80))
            ip = s.getsockname()[0]
            s.close()
            return ip
        except Exception:
            return "127.0.0.1"


def detect_public_ipv4() -> str:
    probes = [
        "http://members.3322.org/dyndns/getip",
        "http://4.ipw.cn",
        "http://api4.ipify.org",
    ]
    for url in probes:
        try:
            ip = _direct_http_get(url, timeout=5.0)
            if re.match(r"^\d{1,3}(\.\d{1,3}){3}$", ip):
                return ip
        except Exception:
            continue
    return ""


def detect_public_ipv6() -> str:
    # 1. On Windows, strongly prefer the permanent (non-Random) Preferred global unicast IPv6 (2xxx::/3xxx::)
    #    so the published IPv6 doesn't rotate every few hours like Windows temporary privacy addresses!
    if os.name == "nt":
        try:
            ps = (
                "Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue "
                "| Where-Object { $_.AddressState -eq 'Preferred' -and $_.SuffixOrigin -ne 'Random' "
                "-and ($_.IPAddress -like '2*' -or $_.IPAddress -like '3*') } "
                "| Select-Object -First 1 -ExpandProperty IPAddress"
            )
            out = subprocess.check_output(
                ["powershell", "-NoProfile", "-Command", ps],
                text=True,
                timeout=6,
                stderr=subprocess.DEVNULL,
            ).strip()
            if ":" in out and not out.lower().startswith(("fe80", "fc", "fd", "::1")):
                return out
        except Exception:
            pass

    # 2. Direct public IPv6 probe fallback
    for url in ["https://api6.ipify.org", "http://6.ipw.cn"]:
        try:
            ip = _direct_http_get(url, timeout=5.0)
            if ":" in ip and not ip.lower().startswith(("fe80", "fc", "fd", "::1")):
                return ip
        except Exception:
            continue

    # 3. Fallback: read global unicast IPv6 from local OS route (skip link-local fe80 & private ULA fc/fd!)
    try:
        s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        s.connect(("2400:3200::1", 53))
        ip = s.getsockname()[0]
        s.close()
        if ":" in ip and not ip.lower().startswith(("fe80", "fc", "fd", "::1")):
            return ip
    except Exception:
        pass
    return ""


def run_periodic_cleanup_once():
    """
    Automatic disk hygiene for Windows Relay (NEVER touches fixed voice anchors or queued/generating jobs!):
    1. Remove completed/failed/cancelled jobs older than --retain-days (default 7d)
    2. Remove completed jobs already pulled by iPhone more than --pulled-retain-hours ago (default 24h)
    3. Enforce --max-cache-mb cap (default 2048 MB) by pruning oldest completed audio first
    4. Remove orphaned files in relay_data/audio and relay_data/refs not referenced by any active DB row
    """
    now_dt = datetime.datetime.now(datetime.timezone.utc)
    retain_days = max(1, int(CONFIG.get("retain_days", 7)))
    pulled_hours = max(1, int(CONFIG.get("pulled_retain_hours", 24)))
    max_cache_bytes = max(100, int(CONFIG.get("max_cache_mb", 2048))) * 1024 * 1024

    cutoff_old = (now_dt - datetime.timedelta(days=retain_days)).isoformat()
    cutoff_pulled = (now_dt - datetime.timedelta(hours=pulled_hours)).isoformat()

    removed_jobs = 0
    freed_bytes = 0

    def delete_job_row(row):
        nonlocal removed_jobs, freed_bytes
        fname = row.get("audio_filename") or ""
        if fname:
            fp = AUDIO_DIR / fname
            if fp.is_file():
                try:
                    freed_bytes += fp.stat().st_size
                    fp.unlink(missing_ok=True)
                except Exception:
                    pass
        db_exec("DELETE FROM jobs WHERE id=?", (row["id"],))
        removed_jobs += 1

    # 1. Expired history (> retain_days)
    old_rows = db_exec(
        "SELECT id, audio_filename FROM jobs WHERE status IN ('completed','failed','cancelled') AND updated_at < ?",
        (cutoff_old,),
        fetchall=True,
    )
    for r in old_rows:
        delete_job_row(r)

    # 2. Already pulled by phone (> pulled_retain_hours)
    pulled_rows = db_exec(
        "SELECT id, audio_filename FROM jobs WHERE status='completed' AND pulled_at != '' AND pulled_at < ?",
        (cutoff_pulled,),
        fetchall=True,
    )
    for r in pulled_rows:
        delete_job_row(r)

    # 3. Enforce max disk cap by pruning oldest completed jobs first
    if AUDIO_DIR.is_dir():
        total_bytes = sum(p.stat().st_size for p in AUDIO_DIR.iterdir() if p.is_file())
        if total_bytes > max_cache_bytes:
            oldest_done = db_exec(
                "SELECT id, audio_filename FROM jobs WHERE status='completed' ORDER BY updated_at ASC",
                fetchall=True,
            )
            for r in oldest_done:
                if total_bytes <= max_cache_bytes:
                    break
                fname = r.get("audio_filename") or ""
                if fname:
                    fp = AUDIO_DIR / fname
                    if fp.is_file():
                        total_bytes -= fp.stat().st_size
                delete_job_row(r)

    # 4. Sweep orphan files in audio/ and stale temporary refs/ (> 7 days and unused)
    active_audio_names = {
        r["audio_filename"]
        for r in db_exec("SELECT audio_filename FROM jobs WHERE audio_filename != ''", fetchall=True)
    }
    if AUDIO_DIR.is_dir():
        for fp in AUDIO_DIR.iterdir():
            if fp.is_file() and fp.name not in active_audio_names:
                age_sec = time.time() - fp.stat().st_mtime
                if age_sec > 3600:
                    try:
                        freed_bytes += fp.stat().st_size
                        fp.unlink(missing_ok=True)
                    except Exception:
                        pass

    active_ref_paths = {
        r["ref_audio_path"]
        for r in db_exec("SELECT ref_audio_path FROM jobs WHERE ref_audio_path IS NOT NULL AND ref_audio_path != ''", fetchall=True)
    }
    if REFS_DIR.is_dir():
        for fp in REFS_DIR.iterdir():
            if fp.is_file() and str(fp) not in active_ref_paths:
                age_sec = time.time() - fp.stat().st_mtime
                if age_sec > 86400:
                    try:
                        freed_bytes += fp.stat().st_size
                        fp.unlink(missing_ok=True)
                    except Exception:
                        pass

    if removed_jobs > 0 or freed_bytes > 0:
        try:
            with DB_LOCK:
                conn = sqlite3.connect(DB_PATH)
                conn.execute("VACUUM")
                conn.close()
        except Exception:
            pass
        print(
            f"[AutoCleanup] Pruned {removed_jobs} expired/pulled jobs, freed {freed_bytes / 1048576.0:.2f} MB",
            flush=True,
        )


def cleanup_loop():
    """Runs automatic audio cache cleanup every 6 hours."""
    time.sleep(15.0)
    while True:
        try:
            run_periodic_cleanup_once()
        except Exception as exc:
            print(f"[AutoCleanup] Error: {exc}", flush=True)
        time.sleep(6 * 3600)


def _probe_public_relay_health(public_url: str, token: str) -> bool:
    url = f"{public_url.rstrip('/')}/api/health"
    headers = {"User-Agent": "DuoReaderRelayWatchdog/3.0"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    for use_direct in (True, False):
        try:
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({})) if use_direct else urllib.request.build_opener()
            with opener.open(req, timeout=8.0) as resp:
                if 200 <= resp.status < 300:
                    data = json.loads(resp.read().decode("utf-8", errors="ignore"))
                    if data.get("ok"):
                        return True
        except Exception:
            continue
    return False


def cloud_ssh_tunnel_loop():
    """
    Maintains a permanent, auto-healing reverse SSH tunnel to the user's mainland China HTTPS relay
    Configure your own HTTPS reverse proxy.
    Connects directly by IP (bypassing router Clash Fake-IP) with active end-to-end HTTPS health checks!
    """
    try:
        cfg = json.loads(CLOUD_TUNNEL_CFG_PATH.read_text(encoding="utf-8-sig"))
    except Exception as exc:
        print(f"[CloudTunnel] Failed to read {CLOUD_TUNNEL_CFG_PATH}: {exc}", flush=True)
        return

    ssh_host = (cfg.get("ssh_host") or "").strip()
    ssh_port = int(cfg.get("ssh_port") or 22)
    ssh_user = (cfg.get("ssh_user") or "").strip()
    ssh_key = (cfg.get("ssh_key") or "").strip()
    remote_port = int(cfg.get("remote_port") or 18790)
    public_url = (cfg.get("public_url") or "").strip().rstrip("/")
    local_port = int(CONFIG["port"])

    if not ssh_host or not ssh_user or not ssh_key or not public_url:
        print("[CloudTunnel] Incomplete cloud_tunnel_config.json; skipping.", flush=True)
        return

    ssh_bin = r"C:\Windows\System32\OpenSSH\ssh.exe"
    if not os.path.isfile(ssh_bin):
        ssh_bin = shutil.which("ssh") or "ssh"

    with ENDPOINTS_LOCK:
        LIVE_ENDPOINTS["tunnelURL"] = public_url
        LIVE_ENDPOINTS["updatedAt"] = now_iso()
    BEACON_WAKE.set()

    creation_flags = 0x08000000 if os.name == "nt" else 0  # CREATE_NO_WINDOW

    while True:
        watchdog_stop = threading.Event()
        try:
            env = os.environ.copy()
            for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
                env.pop(k, None)

            cmd = [
                ssh_bin,
                "-N",
                "-T",
                "-o", "ExitOnForwardFailure=yes",
                "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=3",
                "-o", "TCPKeepAlive=yes",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=accept-new",
                "-o", "ConnectTimeout=10",
                "-p", str(ssh_port),
                "-i", ssh_key,
                "-R", f"127.0.0.1:{remote_port}:127.0.0.1:{local_port}",
                f"{ssh_user}@{ssh_host}",
            ]
            print(
                f"[CloudTunnel] Opening permanent HTTPS tunnel {public_url} <- {ssh_host}:{remote_port} -> 127.0.0.1:{local_port}",
                flush=True,
            )
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="ignore",
                env=env,
                creationflags=creation_flags,
            )

            def _e2e_watchdog():
                if watchdog_stop.wait(20.0):
                    return
                fails = 0
                while not watchdog_stop.is_set() and proc.poll() is None:
                    if _probe_public_relay_health(public_url, CONFIG.get("token", "")):
                        fails = 0
                    else:
                        fails += 1
                        print(f"[CloudTunnel] Watchdog: {public_url}/api/health failed ({fails}/3)", flush=True)
                        if fails >= 3:
                            print("[CloudTunnel] Watchdog: tunnel stalled for 90s, restarting ssh...", flush=True)
                            try:
                                proc.terminate()
                                time.sleep(2.0)
                                if proc.poll() is None:
                                    proc.kill()
                            except Exception:
                                pass
                            return
                    if watchdog_stop.wait(30.0):
                        return

            threading.Thread(target=_e2e_watchdog, daemon=True).start()

            assert proc.stdout is not None
            for line in proc.stdout:
                s = line.strip()
                if s:
                    print(f"[CloudTunnel/ssh] {s}", flush=True)
            rc = proc.wait()
            print(f"[CloudTunnel] SSH exited (rc={rc}), reconnecting in 5s...", flush=True)
        except Exception as exc:
            print(f"[CloudTunnel] Supervisor error: {exc}, retrying in 8s...", flush=True)
        finally:
            watchdog_stop.set()
        time.sleep(5.0)


def _cloudflared_is_ready(metrics_port: int = 20241) -> bool:
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(f"http://127.0.0.1:{metrics_port}/ready", timeout=4.0) as resp:
            return 200 <= resp.status < 300
    except Exception:
        return False


def tunnel_supervisor_loop():
    """Supervises cloudflared quick HTTPS tunnel with active /ready health watchdog so dead Fake-IP/edge drops auto-heal!"""
    cf_bin = str(CLOUDFLARED_PATH) if CLOUDFLARED_PATH.is_file() else shutil.which("cloudflared")
    if not cf_bin:
        print("[Tunnel] cloudflared not installed; skipping HTTPS quick tunnel.", flush=True)
        return

    port = int(CONFIG["port"])
    metrics_port = 20241
    url_re = re.compile(r"https://[a-zA-Z0-9-]+\.trycloudflare\.com")
    while True:
        watchdog_stop = threading.Event()
        try:
            env = os.environ.copy()
            # Keep cloudflared direct without local HTTP proxy interference
            for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
                env.pop(k, None)
            cmd = [
                cf_bin,
                "tunnel",
                "--url",
                f"http://127.0.0.1:{port}",
                "--metrics",
                f"127.0.0.1:{metrics_port}",
                "--no-autoupdate",
                "--protocol",
                "http2",
            ]
            print(f"[Tunnel] Starting cloudflared quick HTTPS tunnel -> 127.0.0.1:{port}", flush=True)
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="ignore",
                env=env,
            )

            # Active health watchdog: if router Fake-IP expires or Cloudflare edge drops (503 / 0 connections),
            # automatically restart cloudflared after 3 consecutive failed checks (3 min) so we never trigger 429 rate limits!
            def _watchdog():
                # Give initial startup 45s to register edge connection
                if watchdog_stop.wait(45.0):
                    return
                consecutive_failures = 0
                while not watchdog_stop.is_set() and proc.poll() is None:
                    if _cloudflared_is_ready(metrics_port):
                        consecutive_failures = 0
                    else:
                        consecutive_failures += 1
                        print(f"[Tunnel] Watchdog: /ready failed ({consecutive_failures}/3)", flush=True)
                        if consecutive_failures >= 3:
                            print("[Tunnel] Watchdog: cloudflared unhealthy (0 HA connections for 3m), restarting...", flush=True)
                            try:
                                proc.terminate()
                                time.sleep(2.0)
                                if proc.poll() is None:
                                    proc.kill()
                            except Exception:
                                pass
                            return
                    if watchdog_stop.wait(60.0):
                        return

            wd_thread = threading.Thread(target=_watchdog, daemon=True)
            wd_thread.start()

            assert proc.stdout is not None
            saw_rate_limit = False
            recent_lines = []
            for line in proc.stdout:
                stripped = line.strip()
                if stripped:
                    recent_lines.append(stripped)
                    if len(recent_lines) > 8:
                        recent_lines.pop(0)
                if "ERR " in line or "429" in line or "Registered tunnel connection" in line or "failed" in line.lower():
                    print(f"[Tunnel/cf] {stripped}", flush=True)
                if "429" in line:
                    saw_rate_limit = True
                m = url_re.search(line)
                if m:
                    found_url = m.group(0).strip()
                    # Ignore Cloudflare's own API endpoint `https://api.trycloudflare.com`!
                    if found_url.lower() == "https://api.trycloudflare.com" or "-" not in found_url:
                        continue
                    with ENDPOINTS_LOCK:
                        changed = LIVE_ENDPOINTS.get("tunnelURL") != found_url
                        LIVE_ENDPOINTS["tunnelURL"] = found_url
                        LIVE_ENDPOINTS["updatedAt"] = now_iso()
                    if changed:
                        print(f"[Tunnel] Live HTTPS endpoint: {found_url}", flush=True)
                        BEACON_WAKE.set()
            rc = proc.wait()
            if rc != 0 and recent_lines:
                print(f"[Tunnel] Last cloudflared output: {' | '.join(recent_lines[-3:])}", flush=True)
            backoff = 120.0 if saw_rate_limit else 30.0
            print(f"[Tunnel] cloudflared exited (rc={rc}), restarting in {int(backoff)}s...", flush=True)
            time.sleep(backoff)
            continue
        except Exception as exc:
            print(f"[Tunnel] Supervisor error: {exc}, retrying in 20s...", flush=True)
        finally:
            watchdog_stop.set()
        time.sleep(20.0)


def publish_beacon_gist(endpoints: dict) -> bool:
    """Publishes non-secret dynamic endpoint URLs to the user's private unlisted GitHub Gist."""
    if not BEACON_CFG_PATH.is_file():
        return False
    try:
        cfg = json.loads(BEACON_CFG_PATH.read_text(encoding="utf-8-sig"))
        gist_id = (cfg.get("gist_id") or "").strip()
        filename = (cfg.get("filename") or "duoreader_endpoints.json").strip()
        gh_token = (cfg.get("github_token") or "").strip()
        if not gist_id or not gh_token:
            return False

        payload = {
            "files": {
                filename: {
                    "content": json.dumps(endpoints, ensure_ascii=False, indent=2)
                }
            }
        }
        data = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            f"https://api.github.com/gists/{gist_id}",
            data=data,
            headers={
                "Authorization": f"Bearer {gh_token}",
                "Accept": "application/vnd.github+json",
                "Content-Type": "application/json",
                "User-Agent": "DuoReaderRelay/3.0",
            },
            method="PATCH",
        )
        # Try direct first, then default env proxy if needed
        for use_direct in (True, False):
            try:
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({})) if use_direct else urllib.request.build_opener()
                with opener.open(req, timeout=15) as resp:
                    if 200 <= resp.status < 300:
                        print(
                            f"[Beacon] Updated dynamic endpoints -> LAN={endpoints['lanURL']} | V4={endpoints['ipv4URL']} | V6={endpoints['ipv6URL']} | Tunnel={endpoints['tunnelURL']}",
                            flush=True,
                        )
                        return True
            except Exception:
                continue
    except Exception as exc:
        print(f"[Beacon] Failed to publish Gist: {exc}", flush=True)
    return False


def beacon_publisher_loop():
    """Refreshes home LAN IP, dynamic public IPv4/IPv6, and tunnel URL every 60s and publishes on change."""
    last_published_signature = ""
    while True:
        try:
            port = int(CONFIG["port"])
            pub_port = int(CONFIG["public_port"])
            lan_ip = detect_lan_ipv4()
            pub_v4 = detect_public_ipv4()
            pub_v6 = detect_public_ipv6()

            with ENDPOINTS_LOCK:
                LIVE_ENDPOINTS["lanURL"] = f"http://{lan_ip}:{port}" if lan_ip else ""
                LIVE_ENDPOINTS["ipv4URL"] = f"http://{pub_v4}:{pub_port}" if pub_v4 else ""
                LIVE_ENDPOINTS["ipv6URL"] = f"http://[{pub_v6}]:{pub_port}" if pub_v6 else ""
                LIVE_ENDPOINTS["updatedAt"] = now_iso()
                snapshot = dict(LIVE_ENDPOINTS)

            sig = f"{snapshot['lanURL']}|{snapshot['ipv4URL']}|{snapshot['ipv6URL']}|{snapshot['tunnelURL']}"
            if sig != last_published_signature:
                if publish_beacon_gist(snapshot):
                    last_published_signature = sig
        except Exception as exc:
            print(f"[Beacon] Loop error: {exc}", flush=True)

        BEACON_WAKE.wait(timeout=60.0)
        BEACON_WAKE.clear()


class DualStackThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    address_family = socket.AF_INET6

    def server_bind(self):
        # Accept BOTH IPv4 and IPv6 connections on the same port!
        try:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        except Exception:
            pass
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


class FastThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def server_bind(self):
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


def main():
    parser = argparse.ArgumentParser(description="折卷 DuoReader Windows Breeze 异步批量合成中转服务 v3")
    parser.add_argument("--host", default="::", help="监听地址，默认 :: (双栈 IPv4+IPv6)")
    parser.add_argument("--port", type=int, default=7890, help="监听端口，默认 7890")
    parser.add_argument("--public-port", type=int, default=7890, help="路由器公网映射外部端口，默认 7890")
    parser.add_argument(
        "--breeze-url",
        default="http://127.0.0.1:7860/v1/audio/speech",
        help="本机 Breeze TTS 2 或 OpenAI 兼容 TTS 地址",
    )
    parser.add_argument("--upstream-mode", choices=["breeze", "openai"], default="breeze")
    parser.add_argument("--token", default=os.getenv("RELAY_TOKEN", ""), help="访问密钥")
    parser.add_argument("--no-m4a", action="store_true", help="禁用 ffmpeg 自动转 M4A")
    parser.add_argument("--no-tunnel", action="store_true", help="禁用内置 cloudflared 自动公网 HTTPS 通道")
    parser.add_argument("--retain-days", type=int, default=7, help="未拉取历史音频最长保留天数，默认 7 天")
    parser.add_argument("--pulled-retain-hours", type=int, default=24, help="手机已拉取音频自动清理延迟（小时），默认 24 小时")
    parser.add_argument("--max-cache-mb", type=int, default=2048, help="电脑端音频缓存最大占用 (MB)，默认 2048 MB")
    args = parser.parse_args()
    if not args.token.strip():
        parser.error("Set RELAY_TOKEN before starting the relay")

    CONFIG["breeze_url"] = args.breeze_url
    CONFIG["upstream_mode"] = args.upstream_mode
    CONFIG["token"] = args.token
    CONFIG["prefer_m4a"] = not args.no_m4a
    CONFIG["port"] = args.port
    CONFIG["public_port"] = args.public_port
    CONFIG["enable_tunnel"] = not args.no_tunnel
    CONFIG["retain_days"] = args.retain_days
    CONFIG["pulled_retain_hours"] = args.pulled_retain_hours
    CONFIG["max_cache_mb"] = args.max_cache_mb

    init_storage()
    worker = threading.Thread(target=worker_loop, daemon=True)
    worker.start()

    if CLOUD_TUNNEL_CFG_PATH.is_file():
        threading.Thread(target=cloud_ssh_tunnel_loop, daemon=True).start()
    elif CONFIG["enable_tunnel"]:
        threading.Thread(target=tunnel_supervisor_loop, daemon=True).start()
    threading.Thread(target=beacon_publisher_loop, daemon=True).start()
    threading.Thread(target=cleanup_loop, daemon=True).start()

    try:
        if ":" in args.host:
            server = DualStackThreadingHTTPServer((args.host, args.port), RelayHandler)
        else:
            server = FastThreadingHTTPServer((args.host, args.port), RelayHandler)
    except Exception:
        server = FastThreadingHTTPServer(("0.0.0.0", args.port), RelayHandler)

    tunnel_label = (
        "已开启 (自建 HTTPS 中转 + 断线自愈)"
        if CLOUD_TUNNEL_CFG_PATH.is_file()
        else ("已开启 (cloudflared + 动态公网IP信标)" if CONFIG["enable_tunnel"] else "仅直连")
    )
    print("============================================================", flush=True)
    print("  折卷 DuoReader · Windows Breeze 异步中转服务 v3 已启动", flush=True)
    print(f"  监听地址: [{args.host}]:{args.port} (IPv4 + IPv6 双栈)", flush=True)
    print(f"  上游 TTS: {CONFIG['breeze_url']} ({CONFIG['upstream_mode']})", flush=True)
    print(f"  固定声纹库: {ANCHORS_DIR}", flush=True)
    print(f"  自动公网通道: {tunnel_label}", flush=True)
    print(f"  音频压缩: {'AAC M4A (96kbps)' if (HAS_FFMPEG and CONFIG['prefer_m4a']) else 'WAV 24kHz PCM'}", flush=True)
    print("============================================================", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n正在安全退出中转服务...")
        server.shutdown()


if __name__ == "__main__":
    main()
