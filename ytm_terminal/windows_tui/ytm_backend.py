"""YouTube Music search, recommendations, stream resolution, and portable storage."""

from __future__ import annotations

import bisect
import hashlib
import hmac
import json
import math
import os
import random
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from collections import OrderedDict
from contextlib import closing
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable, Sequence

import yt_dlp
import re
import requests
from ytmusicapi import YTMusic

from google_sync import (
    DpapiSecureVault,
    GoogleSyncResult,
    GoogleSyncService,
    GoogleSyncStatus,
    InMemorySecureVault,
    SecureVault,
)

APP_VERSION = "1.5.0"
DEFAULT_GITHUB_REPO = "CagatayKoroglu/Amoled-Player-yt-dlp"
AUTO_UPDATE_CHECK_INTERVAL_SECONDS = 6 * 3600

PREF_GITHUB_UPDATE_REPO = "github_update_repo"
PREF_AUTO_UPDATE_ENABLED = "auto_update_enabled"
PREF_AUTO_UPDATE_DOWNLOAD = "auto_update_download"
PREF_LAST_UPDATE_CHECK_TS = "last_update_check_ts"
PREF_LOUDNESS_NORMALIZATION_ENABLED = "loudness_normalization_enabled"
PREF_REPEAT_MODE = "repeat_mode"
PREF_SPONSORBLOCK_MODE = "sponsorblock_mode"
PREF_AUDIO_CACHE_MAX_MB = "audio_cache_max_mb"

REPEAT_MODES: tuple[str, ...] = ("off", "all", "one")
SPONSORBLOCK_MODES: tuple[str, ...] = ("prompt", "auto", "off")
AUDIO_CACHE_LIMIT_OPTIONS_MB: tuple[int, ...] = (0, 200, 500, 1024)
DEFAULT_AUDIO_CACHE_MAX_MB = 500

_SPONSORBLOCK_API_BASE = "https://api.sponsor.ajay.app/api/skipSegments"
_SPONSORBLOCK_CATEGORIES: tuple[str, ...] = ("music_offtopic", "sponsor")
_SPONSORBLOCK_ALLOWED_CATEGORIES = frozenset(_SPONSORBLOCK_CATEGORIES)
_SPONSORBLOCK_PREFIX_RE = re.compile(r"^[0-9a-f]{4}$")
_SPONSORBLOCK_TIMEOUT_SECONDS = 4.0
_SPONSORBLOCK_MAX_BYTES = 64 * 1024
_SPONSORBLOCK_CACHE_MAX_ENTRIES = 50
_SPONSORBLOCK_CACHE_TTL_SECONDS = 3600

_AUDIO_CACHE_ALLOWED_EXTS = frozenset({".webm", ".m4a"})
_AUDIO_CACHE_MAX_FILE_BYTES = 60 * 1024 * 1024
_AUDIO_CACHE_MAX_REDIRECTS = 5
_AUDIO_CACHE_TIMEOUT_SECONDS = 20.0
_AUDIO_CACHE_CHUNK_BYTES = 64 * 1024

_LYRICS_API_GET_URL = "https://lrclib.net/api/get"
_LYRICS_API_SEARCH_URL = "https://lrclib.net/api/search"
_LYRICS_TIMEOUT_SECONDS = 5.0
_LYRICS_MAX_BYTES = 512 * 1024
_LYRICS_CACHE_MAX_ENTRIES = 30
_LYRICS_DURATION_TOLERANCE_SECONDS = 4.0
_LRC_TAG_RE = re.compile(r"\[(\d{1,3}):([0-5]\d)(?:[.:](\d{1,3}))?\]")
_LRC_META_RE = re.compile(r"^\[[a-zA-Z]+:.*\]$")

_STREAM_CACHE_MAX_ENTRIES = 50
_STREAM_CACHE_TTL_SECONDS = 1200  # 20 minutes
_INNERTUBE_TIMEOUT_SECONDS = 4.0
_ALLOWED_STREAM_HOST_SUFFIXES = (".googlevideo.com", ".youtube.com")
_ALLOWED_STREAM_EXACT_HOSTS = frozenset({"googlevideo.com", "youtube.com"})

_VISIONOS_UA_102 = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 "
    "(KHTML, like Gecko) Version/26.0 Safari/605.1.15"
)
_VISIONOS_UA_01 = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6) AppleWebKit/605.1.15 "
    "(KHTML, like Gecko) Version/17.5 Safari/605.1.15"
)
_ANDROID_VR_UA_65 = (
    "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; "
    "eureka-user Build/SQ3A.220605.009.A1) gzip"
)
_ANDROID_VR_UA_43 = (
    "com.google.android.apps.youtube.vr.oculus/1.43.32 (Linux; U; Android 12; "
    "en_US; Quest 3; Build/SQ3A.220605.009.A1; Cronet/107.0.5284.2)"
)

_INNERTUBE_CLIENTS: tuple[dict, ...] = (
    {
        "key": "VISIONOS:1.02",
        "clientId": "101",
        "clientName": "VISIONOS",
        "clientVersion": "1.02",
        "endpoint": "https://music.youtube.com/youtubei/v1/player?prettyPrint=false",
        "origin": "https://music.youtube.com",
        "userAgent": _VISIONOS_UA_102,
        "extraContext": {
            "osName": "visionOS",
            "osVersion": "26.5.23O471",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice17,1",
        },
    },
    {
        "key": "ANDROID_VR:1.65.10",
        "clientId": "28",
        "clientName": "ANDROID_VR",
        "clientVersion": "1.65.10",
        "endpoint": "https://music.youtube.com/youtubei/v1/player?prettyPrint=false",
        "origin": "https://music.youtube.com",
        "userAgent": _ANDROID_VR_UA_65,
        "extraContext": {
            "osName": "Android",
            "osVersion": "12L",
            "deviceMake": "Oculus",
            "deviceModel": "Quest 3",
            "androidSdkVersion": 32,
            "userAgent": _ANDROID_VR_UA_65,
        },
    },
    {
        "key": "VISIONOS:0.1",
        "clientId": "101",
        "clientName": "VISIONOS",
        "clientVersion": "0.1",
        "endpoint": "https://music.youtube.com/youtubei/v1/player?prettyPrint=false",
        "origin": "https://music.youtube.com",
        "userAgent": _VISIONOS_UA_01,
        "extraContext": {
            "osName": "VISION_OS",
            "osVersion": "1.3",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice14,1",
            "platform": "MOBILE",
        },
    },
    {
        "key": "ANDROID_VR:1.43.32",
        "clientId": "28",
        "clientName": "ANDROID_VR",
        "clientVersion": "1.43.32",
        "endpoint": "https://www.youtube.com/youtubei/v1/player?prettyPrint=false",
        "origin": "https://www.youtube.com",
        "userAgent": _ANDROID_VR_UA_43,
        "extraContext": {
            "osName": "Android",
            "osVersion": "12",
            "deviceMake": "Oculus",
            "deviceModel": "Quest 3",
            "androidSdkVersion": 32,
        },
    },
)

VIDEO_ID_RE = re.compile(r"^[A-Za-z0-9_-]{6,32}$")
_LOUDNESS_FILTER_RE = re.compile(r"^volume=-?\d{1,2}\.\d{2}dB$")
_ALLOWED_YOUTUBE_LINK_HOSTS = frozenset(
    {
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "music.youtube.com",
        "youtu.be",
    }
)
_GITHUB_REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
_GIST_ID_RE = re.compile(r"^[a-fA-F0-9]+$")
_SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
_SHA256_LOWER_RE = re.compile(r"^[a-f0-9]{64}$")
_URL_REDACT_RE = re.compile(r"https?://\S+", re.IGNORECASE)
_QUALITY_LABEL_RE = re.compile(r"[^A-Za-z0-9 ]+")
_ITAG_NOMINAL_BITRATE_BPS: dict[int, int] = {
    139: 48_000,
    140: 128_000,
    141: 256_000,
    249: 50_000,
    250: 70_000,
    251: 160_000,
}
_GITHUB_UPDATE_HOSTS = frozenset(
    {
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    }
)
_MAX_UPDATE_BYTES = 200 * 1024 * 1024
_MAX_UPDATE_REDIRECTS = 5
_MAX_GIST_BYTES = 5 * 1024 * 1024
_MAX_LOCAL_BACKUP_BYTES = 5 * 1024 * 1024
_MAX_LAN_BODY_BYTES = 2 * 1024 * 1024
_LAN_MAX_CONCURRENT = 4
_LAN_SOCKET_TIMEOUT = 10
_LAN_MAX_PIN_ATTEMPTS = 5
_LAN_LOCKOUT_SECONDS = 60.0
_MAX_SYNC_FAVORITES = 5000
_MAX_SYNC_ARTISTS = 2000
_MAX_SYNC_BLOCKED = 2000
_MAX_SYNC_PLAYLISTS = 500
_MAX_SYNC_PLAYLIST_TRACKS = 2000
_K_GITHUB_TOKEN = "github_token"


def is_valid_video_id(video_id: object) -> bool:
    return isinstance(video_id, str) and bool(VIDEO_ID_RE.match(video_id))


def extract_youtube_video_id(text: object) -> str | None:
    """Strictly parse a YouTube or YouTube Music https:// link and return its video ID."""
    if not isinstance(text, str) or _has_control_chars(text):
        return None
    cleaned = text.strip()
    if not cleaned or any(ch.isspace() for ch in cleaned):
        return None
    if not cleaned.lower().startswith("https://"):
        return None
    try:
        parsed = urllib.parse.urlparse(cleaned)
    except ValueError:
        return None
    if parsed.scheme.lower() != "https" or not parsed.hostname:
        return None
    if parsed.username is not None or parsed.password is not None:
        return None
    if parsed.port not in (None, 443):
        return None
    host = parsed.hostname.lower().rstrip(".")
    if host not in _ALLOWED_YOUTUBE_LINK_HOSTS:
        return None

    parts = [p for p in parsed.path.split("/") if p]
    candidate: str | None = None
    if host == "youtu.be":
        if parts:
            candidate = parts[0]
    else:
        if parsed.path.rstrip("/") == "/watch":
            qs = urllib.parse.parse_qs(parsed.query)
            vals = qs.get("v") or []
            if vals:
                candidate = vals[0]
        elif len(parts) >= 2 and parts[0] in ("shorts", "live", "embed"):
            candidate = parts[1]

    if candidate and is_valid_video_id(candidate):
        return candidate
    return None


def loudness_db_to_volume_filter(
    loudness_db: float | None,
    *,
    enabled: bool = True,
) -> str | None:
    """Convert YouTube loudnessDb to a safe, clamped ffplay volume filter ([-12.0, 0.0] dB)."""
    if not enabled or loudness_db is None or isinstance(loudness_db, bool):
        return None
    try:
        value = float(loudness_db)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(value):
        return None
    delta = max(-12.0, min(0.0, -value))
    rounded = round(delta, 2)
    if rounded >= 0.0:
        return None
    flt = f"volume={rounded:.2f}dB"
    if not _LOUDNESS_FILTER_RE.fullmatch(flt):
        return None
    return flt


def normalize_repeat_mode(value: object) -> str:
    if isinstance(value, str):
        norm = value.strip().lower()
        if norm in REPEAT_MODES:
            return norm
    return "off"


def next_repeat_mode(mode: object) -> str:
    cur = normalize_repeat_mode(mode)
    idx = REPEAT_MODES.index(cur)
    return REPEAT_MODES[(idx + 1) % len(REPEAT_MODES)]


def normalize_sponsorblock_mode(value: object) -> str:
    if isinstance(value, str):
        norm = value.strip().lower()
        if norm in SPONSORBLOCK_MODES:
            return norm
    return "prompt"


def next_sponsorblock_mode(mode: object) -> str:
    cur = normalize_sponsorblock_mode(mode)
    idx = SPONSORBLOCK_MODES.index(cur)
    return SPONSORBLOCK_MODES[(idx + 1) % len(SPONSORBLOCK_MODES)]


def normalize_audio_cache_max_mb(value: object) -> int:
    if isinstance(value, bool) or value is None:
        return DEFAULT_AUDIO_CACHE_MAX_MB
    try:
        parsed = int(str(value).strip())
    except (TypeError, ValueError):
        return DEFAULT_AUDIO_CACHE_MAX_MB
    if parsed in AUDIO_CACHE_LIMIT_OPTIONS_MB:
        return parsed
    return DEFAULT_AUDIO_CACHE_MAX_MB


def _read_capped_response_bytes(resp: requests.Response, max_bytes: int) -> bytes:
    """Read an HTTP response body enforcing a hard byte cap."""
    cl_raw = resp.headers.get("Content-Length") if getattr(resp, "headers", None) else None
    if cl_raw is not None:
        try:
            if int(str(cl_raw).strip()) > max_bytes:
                raise ValueError("Yanıt boyutu sınırı aştı.")
        except ValueError as exc:
            if "sınırı aştı" in str(exc):
                raise
    buf = bytearray()
    for chunk in resp.iter_content(chunk_size=16 * 1024):
        if not chunk:
            continue
        buf.extend(chunk)
        if len(buf) > max_bytes:
            raise ValueError("Yanıt boyutu sınırı aştı.")
    return bytes(buf)


def sponsor_category_label(category: str) -> str:
    if category == "music_offtopic":
        return "Müzik dışı bölüm"
    if category == "sponsor":
        return "Sponsor"
    return "Bölüm"


@dataclass(frozen=True)
class SponsorSegment:
    start: float
    end: float
    category: str
    uuid: str


def _merge_sponsor_segments(segments: Sequence[SponsorSegment]) -> list[SponsorSegment]:
    if not segments:
        return []
    ordered = sorted(segments, key=lambda s: (s.start, s.end))
    merged: list[SponsorSegment] = [ordered[0]]
    for seg in ordered[1:]:
        prev = merged[-1]
        if seg.start <= prev.end:
            cat = prev.category if prev.category == "music_offtopic" else seg.category
            merged[-1] = SponsorSegment(
                start=prev.start,
                end=max(prev.end, seg.end),
                category=cat,
                uuid=prev.uuid,
            )
        else:
            merged.append(seg)
    return merged


def find_active_sponsor_segment(
    segments: Sequence[SponsorSegment],
    position_seconds: float,
    handled_uuids: set[str] | frozenset[str] = frozenset(),
) -> SponsorSegment | None:
    """Return the first unhandled SponsorSegment containing position_seconds (no-loop safe)."""
    if not segments or isinstance(position_seconds, bool):
        return None
    try:
        pos = float(position_seconds)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(pos) or pos < 0.0:
        return None
    for seg in segments:
        if seg.uuid in handled_uuids:
            continue
        if seg.start <= pos < seg.end:
            return seg
    return None


class SponsorBlockClient:
    """Privacy-preserving SponsorBlock client using 4-hex-char SHA-256 k-anonymity."""

    def __init__(
        self,
        *,
        http_session: requests.Session | None = None,
        timeout: float = _SPONSORBLOCK_TIMEOUT_SECONDS,
        max_bytes: int = _SPONSORBLOCK_MAX_BYTES,
        cache_max_entries: int = _SPONSORBLOCK_CACHE_MAX_ENTRIES,
        cache_ttl_seconds: float = _SPONSORBLOCK_CACHE_TTL_SECONDS,
    ) -> None:
        self._http = http_session if http_session is not None else requests.Session()
        self._timeout = float(timeout)
        self._max_bytes = int(max_bytes)
        self._cache_max_entries = max(1, int(cache_max_entries))
        self._cache_ttl_seconds = float(cache_ttl_seconds)
        self._cache: OrderedDict[str, tuple[tuple[SponsorSegment, ...], float]] = OrderedDict()
        self._lock = threading.Lock()

    @staticmethod
    def hash_prefix(video_id: str) -> str:
        digest = hashlib.sha256(video_id.encode("utf-8")).hexdigest().lower()
        prefix = digest[:4]
        if not _SPONSORBLOCK_PREFIX_RE.fullmatch(prefix):
            raise ValueError("Geçersiz önek.")
        return prefix

    @classmethod
    def parse_response(cls, data: object, video_id: str) -> list[SponsorSegment]:
        if not isinstance(data, list):
            return []
        valid: list[SponsorSegment] = []
        for entry in data:
            if not isinstance(entry, dict):
                continue
            if entry.get("videoID") != video_id:
                continue
            raw_segments = entry.get("segments")
            if not isinstance(raw_segments, list):
                continue
            for raw in raw_segments:
                if not isinstance(raw, dict):
                    continue
                category = str(raw.get("category") or "").strip()
                if category not in _SPONSORBLOCK_ALLOWED_CATEGORIES:
                    continue
                bounds = raw.get("segment")
                if not isinstance(bounds, (list, tuple)) or len(bounds) < 2:
                    continue
                start_raw, end_raw = bounds[0], bounds[1]
                if isinstance(start_raw, bool) or isinstance(end_raw, bool):
                    continue
                try:
                    start = float(start_raw)
                    end = float(end_raw)
                except (TypeError, ValueError):
                    continue
                if not (math.isfinite(start) and math.isfinite(end)):
                    continue
                if start < 0.0 or start >= end:
                    continue
                uuid = str(raw.get("UUID") or "").strip()
                if not uuid:
                    uuid = f"{category}:{start:.2f}:{end:.2f}"
                valid.append(
                    SponsorSegment(start=start, end=end, category=category, uuid=uuid)
                )
        return _merge_sponsor_segments(valid)

    def _get_cached(self, video_id: str) -> list[SponsorSegment] | None:
        now = time.monotonic()
        with self._lock:
            entry = self._cache.get(video_id)
            if entry is None:
                return None
            segs, ts = entry
            if (now - ts) >= self._cache_ttl_seconds:
                self._cache.pop(video_id, None)
                return None
            self._cache.move_to_end(video_id)
            return list(segs)

    def _put_cached(self, video_id: str, segments: Sequence[SponsorSegment]) -> None:
        now = time.monotonic()
        with self._lock:
            self._cache[video_id] = (tuple(segments), now)
            self._cache.move_to_end(video_id)
            while len(self._cache) > self._cache_max_entries:
                self._cache.popitem(last=False)

    def fetch_segments(self, video_id: str) -> list[SponsorSegment]:
        """Fetch skip segments fail-open using only first 4 SHA-256 hex chars."""
        if not is_valid_video_id(video_id):
            return []
        cached = self._get_cached(video_id)
        if cached is not None:
            return cached

        prefix = self.hash_prefix(video_id)
        categories_param = json.dumps(list(_SPONSORBLOCK_CATEGORIES), separators=(",", ":"))
        url = f"{_SPONSORBLOCK_API_BASE}/{prefix}"
        resp: requests.Response | None = None
        try:
            resp = self._http.get(
                url,
                params={"categories": categories_param},
                headers={"User-Agent": f"YTM-Terminal/{APP_VERSION}"},
                timeout=self._timeout,
                stream=True,
                allow_redirects=False,
            )
            if resp.status_code == 404:
                self._put_cached(video_id, ())
                return []
            if resp.status_code != 200:
                return []
            body = _read_capped_response_bytes(resp, self._max_bytes)
            data = json.loads(body.decode("utf-8"))
            segments = self.parse_response(data, video_id)
            self._put_cached(video_id, segments)
            return segments
        except Exception:
            return []
        finally:
            if resp is not None:
                try:
                    resp.close()
                except Exception:
                    pass


def _is_confined_regular_file(
    raw_path: str | Path,
    allowed_dir: str | Path,
    *,
    allowed_exts: frozenset[str] = _AUDIO_CACHE_ALLOWED_EXTS,
    must_exist: bool = True,
) -> Path:
    """Strictly confine a path directly inside allowed_dir with zero symlink/traversal escape."""
    try:
        raw_str = os.fspath(raw_path)
    except TypeError:
        raise ValueError("Geçersiz dosya yolu.") from None
    if not isinstance(raw_str, str) or not raw_str or _has_control_chars(raw_str):
        raise ValueError("Geçersiz dosya yolu.")
    if raw_str.lstrip().startswith("-"):
        raise ValueError("Geçersiz dosya yolu.")

    candidate = Path(raw_str)
    if candidate.name.startswith("-"):
        raise ValueError("Geçersiz dosya adı.")
    if ".." in candidate.parts:
        raise ValueError("Dizin dışına erişim engellendi.")

    try:
        root_str = os.fspath(allowed_dir)
    except TypeError:
        raise ValueError("Geçersiz önbellek dizini.") from None
    if not isinstance(root_str, str) or not root_str or _has_control_chars(root_str):
        raise ValueError("Geçersiz önbellek dizini.")

    root_resolved = Path(os.path.realpath(root_str))
    if must_exist and not root_resolved.is_dir():
        raise ValueError("Önbellek dizini bulunamadı.")

    if candidate.is_symlink():
        raise ValueError("Sembolik bağlantılara izin verilmiyor.")

    if candidate.is_absolute():
        abs_candidate = Path(os.path.abspath(raw_str))
    else:
        abs_candidate = Path(os.path.abspath(os.path.join(str(root_resolved), raw_str)))
    if abs_candidate.is_symlink():
        raise ValueError("Sembolik bağlantılara izin verilmiyor.")

    resolved = Path(os.path.realpath(abs_candidate))
    if resolved.name.startswith("-") or _has_control_chars(str(resolved)):
        raise ValueError("Geçersiz dosya yolu.")
    if resolved.parent != root_resolved:
        raise ValueError("Dosya önbellek dizini dışındadır.")
    if resolved.suffix.lower() not in allowed_exts:
        raise ValueError("Yalnızca .webm veya .m4a dosyalarına izin verilir.")
    if must_exist and not resolved.is_file():
        raise ValueError("Önbellek dosyası bulunamadı.")
    return resolved


def _detect_audio_cache_ext(content_type: str | None, url: str) -> str:
    ct = (content_type or "").split(";", 1)[0].strip().lower()
    if ct:
        if ct.startswith(("text/", "image/")) or ct in (
            "application/json",
            "application/xml",
            "application/javascript",
            "application/xhtml+xml",
        ):
            raise ValueError("Geçersiz ses içerik türü.")
        if "webm" in ct or "opus" in ct:
            return ".webm"
        if "mp4" in ct or "m4a" in ct or "aac" in ct:
            return ".m4a"
    try:
        parsed = urllib.parse.urlparse(url)
        path_lower = parsed.path.lower()
        if path_lower.endswith(".m4a"):
            return ".m4a"
        if path_lower.endswith(".webm"):
            return ".webm"
        qs = urllib.parse.parse_qs(parsed.query)
        mime = (qs.get("mime") or [""])[0].lower()
        if "mp4" in mime or "m4a" in mime or "aac" in mime:
            return ".m4a"
        if "webm" in mime or "opus" in mime:
            return ".webm"
    except Exception:
        pass
    return ".webm"


class AudioCacheManager:
    """Portable offline audio cache confined to <db_dir>/audio_cache/ with LRU eviction."""

    def __init__(
        self,
        cache_dir: str | Path,
        *,
        max_mb: int = DEFAULT_AUDIO_CACHE_MAX_MB,
        max_bytes: int | None = None,
        max_file_bytes: int = _AUDIO_CACHE_MAX_FILE_BYTES,
        http_session: requests.Session | None = None,
        timeout: float = _AUDIO_CACHE_TIMEOUT_SECONDS,
    ) -> None:
        self.cache_dir = Path(cache_dir)
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self._max_file_bytes = int(max_file_bytes)
        if max_bytes is not None:
            self._max_bytes = max(0, int(max_bytes))
            self._max_mb = max(0, int(round(self._max_bytes / (1024 * 1024))))
        else:
            self._max_mb = normalize_audio_cache_max_mb(max_mb)
            self._max_bytes = self._max_mb * 1024 * 1024
        self._http = http_session if http_session is not None else requests.Session()
        self._timeout = float(timeout)
        self._lock = threading.Lock()
        self._active_downloads: set[str] = set()
        self.cleanup_orphan_parts()

    @property
    def max_mb(self) -> int:
        with self._lock:
            return self._max_mb

    @property
    def max_bytes(self) -> int:
        with self._lock:
            return self._max_bytes

    def set_max_mb(self, max_mb: int) -> int:
        normalized = normalize_audio_cache_max_mb(max_mb)
        with self._lock:
            self._max_mb = normalized
            self._max_bytes = normalized * 1024 * 1024
        self.evict_to_limit()
        return normalized

    def _root_resolved(self) -> Path:
        return Path(os.path.realpath(str(self.cache_dir)))

    def _iter_cache_files_locked(self) -> list[tuple[Path, int, float]]:
        root = self._root_resolved()
        if not root.is_dir():
            return []
        entries: list[tuple[Path, int, float]] = []
        try:
            for item in root.iterdir():
                if item.is_symlink() or not item.is_file():
                    continue
                if item.name.startswith("-") or _has_control_chars(item.name):
                    continue
                if item.suffix.lower() not in _AUDIO_CACHE_ALLOWED_EXTS:
                    continue
                resolved = Path(os.path.realpath(str(item)))
                if resolved.parent != root:
                    continue
                try:
                    st = resolved.stat()
                except OSError:
                    continue
                entries.append((resolved, int(st.st_size), float(st.st_mtime)))
        except OSError:
            return []
        return entries

    def cleanup_orphan_parts(self) -> int:
        removed = 0
        with self._lock:
            root = self._root_resolved()
            if not root.is_dir():
                return 0
            try:
                for item in root.iterdir():
                    if item.is_symlink() or not item.is_file():
                        continue
                    if not item.name.endswith(".part"):
                        continue
                    resolved = Path(os.path.realpath(str(item)))
                    if resolved.parent != root:
                        continue
                    try:
                        resolved.unlink()
                        removed += 1
                    except OSError:
                        continue
            except OSError:
                return removed
        return removed

    def _find_cached_locked(self, video_id: str) -> Path | None:
        if not is_valid_video_id(video_id):
            return None
        root = self._root_resolved()
        for ext in (".webm", ".m4a"):
            candidate = root / f"{video_id}{ext}"
            if not candidate.exists() and not candidate.is_symlink():
                continue
            try:
                confined = _is_confined_regular_file(
                    candidate, root, allowed_exts=_AUDIO_CACHE_ALLOWED_EXTS, must_exist=True
                )
                if confined.stat().st_size > 0:
                    return confined
            except (ValueError, OSError):
                continue
        return None

    def has_cached(self, video_id: str) -> bool:
        with self._lock:
            return self._find_cached_locked(video_id) is not None

    def get_cached_path(self, video_id: str, *, touch: bool = True) -> Path | None:
        with self._lock:
            path = self._find_cached_locked(video_id)
            if path is not None and touch:
                try:
                    os.utime(path, None)
                except OSError:
                    pass
            return path

    def get_stats(self) -> dict[str, int]:
        with self._lock:
            files = self._iter_cache_files_locked()
            total_bytes = sum(sz for _, sz, _ in files)
            return {
                "file_count": len(files),
                "total_bytes": total_bytes,
                "max_bytes": self._max_bytes,
                "max_mb": self._max_mb,
            }

    def get_total_bytes(self) -> int:
        return self.get_stats()["total_bytes"]

    def get_file_count(self) -> int:
        return self.get_stats()["file_count"]

    def evict_to_limit(self, max_bytes: int | None = None) -> int:
        evicted = 0
        with self._lock:
            limit = self._max_bytes if max_bytes is None else max(0, int(max_bytes))
            files = self._iter_cache_files_locked()
            total = sum(sz for _, sz, _ in files)
            if total <= limit:
                return 0
            files.sort(key=lambda item: (item[2], item[0].name))
            for path, size, _ in files:
                if total <= limit:
                    break
                try:
                    path.unlink()
                    total -= size
                    evicted += 1
                except OSError:
                    continue
        return evicted

    def remove(self, video_id: str) -> bool:
        if not is_valid_video_id(video_id):
            return False
        removed = False
        with self._lock:
            root = self._root_resolved()
            for ext in (".webm", ".m4a"):
                candidate = root / f"{video_id}{ext}"
                if candidate.is_symlink():
                    continue
                if candidate.is_file():
                    try:
                        resolved = _is_confined_regular_file(
                            candidate, root, allowed_exts=_AUDIO_CACHE_ALLOWED_EXTS, must_exist=True
                        )
                        resolved.unlink()
                        removed = True
                    except (ValueError, OSError):
                        continue
        return removed

    def clear(self) -> int:
        removed = 0
        with self._lock:
            for path, _, _ in self._iter_cache_files_locked():
                try:
                    path.unlink()
                    removed += 1
                except OSError:
                    continue
        removed += self.cleanup_orphan_parts()
        return removed

    def _open_allowed_stream(
        self, url: str, *, user_agent: str | None = None
    ) -> tuple[requests.Response, str]:
        current = url.strip() if isinstance(url, str) else ""
        if not is_allowed_stream_url(current):
            raise ValueError("Yalnızca güvenilir HTTPS ses akışları önbelleğe alınabilir.")

        headers: dict[str, str] = {}
        ua = user_agent or user_agent_for_stream_url(current)
        if ua and not _has_control_chars(ua) and not ua.strip().startswith("-"):
            headers["User-Agent"] = ua.strip()

        for _ in range(_AUDIO_CACHE_MAX_REDIRECTS + 1):
            resp = self._http.get(
                current,
                headers=headers,
                timeout=self._timeout,
                stream=True,
                allow_redirects=False,
            )
            if resp.status_code in (301, 302, 303, 307, 308):
                loc = resp.headers.get("Location")
                try:
                    resp.close()
                except Exception:
                    pass
                if not loc or not isinstance(loc, str) or _has_control_chars(loc):
                    raise ValueError("Geçersiz yönlendirme adresi.")
                next_url = urllib.parse.urljoin(current, loc.strip())
                if not is_allowed_stream_url(next_url):
                    raise ValueError("Güvenilmeyen yönlendirme adresi engellendi.")
                current = next_url
                continue
            if resp.status_code != 200:
                status = resp.status_code
                try:
                    resp.close()
                except Exception:
                    pass
                raise RuntimeError(f"Ses indirilemedi (HTTP {status}).")
            return resp, current
        raise RuntimeError("Çok fazla yönlendirme.")

    def download_track(
        self,
        video_id: str,
        url: str,
        *,
        user_agent: str | None = None,
    ) -> Path:
        if not is_valid_video_id(video_id):
            raise ValueError("Geçersiz video kimliği.")
        if not is_allowed_stream_url(url):
            raise ValueError("Yalnızca güvenilir HTTPS ses akışları önbelleğe alınabilir.")

        with self._lock:
            if self._max_bytes <= 0:
                raise ValueError("Çevrimdışı önbellek kapalı (0 MB).")
            max_allowed_bytes = min(self._max_file_bytes, self._max_bytes)
            if video_id in self._active_downloads:
                raise RuntimeError("Bu şarkı zaten indiriliyor.")
            self._active_downloads.add(video_id)

        part_path: Path | None = None
        resp: requests.Response | None = None
        try:
            resp, final_url = self._open_allowed_stream(url, user_agent=user_agent)
            cl_raw = resp.headers.get("Content-Length") if getattr(resp, "headers", None) else None
            if cl_raw is not None:
                try:
                    declared = int(str(cl_raw).strip())
                except ValueError:
                    declared = -1
                if declared > self._max_file_bytes:
                    raise ValueError("Dosya boyutu 60 MiB sınırını aşıyor.")
                if declared > max_allowed_bytes:
                    raise ValueError("Dosya boyutu önbellek limitini aşıyor.")

            content_type = resp.headers.get("Content-Type") if getattr(resp, "headers", None) else None
            ext = _detect_audio_cache_ext(content_type, final_url)
            root = self._root_resolved()
            root.mkdir(parents=True, exist_ok=True)
            final_path = root / f"{video_id}{ext}"
            part_path = root / f"{video_id}{ext}.part"
            if part_path.is_symlink() or final_path.is_symlink():
                raise ValueError("Sembolik bağlantılara izin verilmiyor.")
            if Path(os.path.realpath(str(part_path))).parent != root:
                raise ValueError("Geçersiz önbellek yolu.")

            total_read = 0
            with open(part_path, "wb") as fh:
                for chunk in resp.iter_content(chunk_size=_AUDIO_CACHE_CHUNK_BYTES):
                    if not chunk:
                        continue
                    total_read += len(chunk)
                    if total_read > self._max_file_bytes:
                        raise ValueError("Dosya boyutu 60 MiB sınırını aşıyor.")
                    if total_read > max_allowed_bytes:
                        raise ValueError("Dosya boyutu önbellek limitini aşıyor.")
                    fh.write(chunk)
                fh.flush()
                try:
                    os.fsync(fh.fileno())
                except OSError:
                    pass

            if total_read <= 0:
                raise RuntimeError("İndirilen ses dosyası boş.")

            os.replace(part_path, final_path)
            part_path = None
            os.utime(final_path, None)

            # Remove stale alternate-extension copy of the same video_id
            for other_ext in _AUDIO_CACHE_ALLOWED_EXTS:
                if other_ext == ext:
                    continue
                other = root / f"{video_id}{other_ext}"
                if other.is_file() and not other.is_symlink():
                    try:
                        other.unlink()
                    except OSError:
                        pass

            self.evict_to_limit()
            return _is_confined_regular_file(
                final_path, root, allowed_exts=_AUDIO_CACHE_ALLOWED_EXTS, must_exist=True
            )
        finally:
            if resp is not None:
                try:
                    resp.close()
                except Exception:
                    pass
            if part_path is not None:
                try:
                    if not part_path.is_symlink() and part_path.exists():
                        part_path.unlink()
                except OSError:
                    pass
            with self._lock:
                self._active_downloads.discard(video_id)


@dataclass(frozen=True)
class LyricLine:
    time_seconds: float
    text: str


@dataclass(frozen=True)
class LyricsResult:
    synced_lines: tuple[LyricLine, ...] = ()
    plain_lyrics: str | None = None
    source: str = "lrclib"
    instrumental: bool = False

    @property
    def has_synced(self) -> bool:
        return bool(self.synced_lines)

    @property
    def has_any(self) -> bool:
        return bool(self.synced_lines) or bool(self.plain_lyrics and self.plain_lyrics.strip())


def parse_lrc(lrc: str | None) -> list[LyricLine]:
    """Parse LRC synced lyrics supporting multi-tags, millis, metadata skipping, and malformed lines."""
    if not isinstance(lrc, str) or not lrc:
        return []
    cleaned = lrc.replace("\x00", "")
    parsed: list[tuple[float, int, str]] = []
    seq = 0
    for raw_line in cleaned.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        matches = list(_LRC_TAG_RE.finditer(line))
        if not matches:
            # Skip metadata headers like [ar:...], [ti:...], [offset:...] and untagged lines
            continue
        # Only consume contiguous leading timestamp tags (supports [00:10][01:20]text)
        leading_matches: list[re.Match[str]] = []
        cursor = 0
        for m in matches:
            if m.start() != cursor:
                break
            leading_matches.append(m)
            cursor = m.end()
        if not leading_matches:
            continue
        text = line[cursor:].strip()
        if not text:
            continue
        for m in leading_matches:
            try:
                mins = int(m.group(1))
                secs = int(m.group(2))
                frac_str = m.group(3)
                if mins < 0 or secs < 0 or secs >= 60:
                    continue
                frac = 0.0
                if frac_str is not None:
                    frac = int(frac_str) / (10 ** len(frac_str))
                ts = mins * 60.0 + secs + frac
                if not math.isfinite(ts) or ts < 0.0:
                    continue
                parsed.append((ts, seq, text))
                seq += 1
            except (TypeError, ValueError):
                continue
    parsed.sort(key=lambda item: (item[0], item[1]))
    return [LyricLine(time_seconds=ts, text=txt) for ts, _, txt in parsed]


def active_lyric_line_index(lines: Sequence[LyricLine], position_s: float) -> int:
    """Binary search for the active lyric line index at position_s; returns -1 before first line."""
    if not lines or isinstance(position_s, bool):
        return -1
    try:
        pos = float(position_s)
    except (TypeError, ValueError):
        return -1
    if not math.isfinite(pos) or pos < 0.0:
        return -1
    times = [line.time_seconds for line in lines]
    idx = bisect.bisect_right(times, pos) - 1
    return idx if idx >= 0 else -1


class LyricsClient:
    """On-demand LRCLIB synced lyrics client with bounded LRU cache and hard byte cap."""

    def __init__(
        self,
        *,
        http_session: requests.Session | None = None,
        timeout: float = _LYRICS_TIMEOUT_SECONDS,
        max_bytes: int = _LYRICS_MAX_BYTES,
        cache_max_entries: int = _LYRICS_CACHE_MAX_ENTRIES,
    ) -> None:
        self._http = http_session if http_session is not None else requests.Session()
        self._timeout = float(timeout)
        self._max_bytes = int(max_bytes)
        self._cache_max_entries = max(1, int(cache_max_entries))
        self._cache: OrderedDict[tuple[str, str, int], LyricsResult] = OrderedDict()
        self._lock = threading.Lock()

    @staticmethod
    def _clean_plain(value: object) -> str | None:
        if not isinstance(value, str):
            return None
        cleaned = value.replace("\x00", "").replace("\r\n", "\n").replace("\r", "\n").strip()
        return cleaned or None

    @classmethod
    def _build_result(cls, item: dict) -> LyricsResult:
        instrumental = bool(item.get("instrumental"))
        synced_raw = item.get("syncedLyrics")
        plain_raw = item.get("plainLyrics")
        synced = tuple(parse_lrc(synced_raw)) if isinstance(synced_raw, str) else ()
        plain = cls._clean_plain(plain_raw)
        return LyricsResult(
            synced_lines=synced,
            plain_lyrics=plain,
            source="lrclib",
            instrumental=instrumental,
        )

    def _get_json_capped(self, url: str, params: dict[str, str]) -> tuple[int, object]:
        resp: requests.Response | None = None
        try:
            resp = self._http.get(
                url,
                params=params,
                headers={"User-Agent": f"YTM-Terminal/{APP_VERSION}"},
                timeout=self._timeout,
                stream=True,
                allow_redirects=False,
            )
            status = resp.status_code
            if status != 200:
                return status, None
            body = _read_capped_response_bytes(resp, self._max_bytes)
            return 200, json.loads(body.decode("utf-8"))
        finally:
            if resp is not None:
                try:
                    resp.close()
                except Exception:
                    pass

    @classmethod
    def _pick_search_candidate(
        cls,
        items: object,
        duration_seconds: int | None,
    ) -> LyricsResult | None:
        if not isinstance(items, list) or not items:
            return None
        candidates: list[tuple[int, float, LyricsResult]] = []
        target_dur = float(duration_seconds) if (duration_seconds and duration_seconds > 0) else None
        for entry in items:
            if not isinstance(entry, dict):
                continue
            cand_dur_raw = entry.get("duration")
            diff = 0.0
            if target_dur is not None:
                if isinstance(cand_dur_raw, bool) or cand_dur_raw is None:
                    continue
                try:
                    cand_dur = float(cand_dur_raw)
                except (TypeError, ValueError):
                    continue
                if not math.isfinite(cand_dur):
                    continue
                diff = abs(cand_dur - target_dur)
                if diff > _LYRICS_DURATION_TOLERANCE_SECONDS:
                    continue
            res = cls._build_result(entry)
            if not res.has_any and not res.instrumental:
                continue
            priority = 0 if res.has_synced else (1 if res.plain_lyrics else 2)
            candidates.append((priority, diff, res))
        if not candidates:
            return None
        candidates.sort(key=lambda item: (item[0], item[1]))
        return candidates[0][2]

    def fetch_lyrics(
        self,
        title: str,
        artist: str,
        duration_seconds: int | None = None,
    ) -> LyricsResult:
        """Fetch lyrics on-demand from LRCLIB (/api/get with /api/search ±4s fallback)."""
        clean_title = (title or "").replace("\x00", "").strip()
        clean_artist = (artist or "").replace("\x00", "").strip()
        if not clean_title:
            return LyricsResult(source="lrclib")

        dur_int = int(duration_seconds) if (duration_seconds and duration_seconds > 0) else 0
        key = (clean_title.lower(), clean_artist.lower(), dur_int)
        with self._lock:
            cached = self._cache.get(key)
            if cached is not None:
                self._cache.move_to_end(key)
                return cached

        result: LyricsResult | None = None
        saw_network_error = False

        # 1. Exact lookup via /api/get
        get_params: dict[str, str] = {
            "track_name": clean_title,
            "artist_name": clean_artist,
        }
        if dur_int > 0:
            get_params["duration"] = str(dur_int)
        try:
            status, payload = self._get_json_capped(_LYRICS_API_GET_URL, get_params)
            if status == 200 and isinstance(payload, dict):
                cand = self._build_result(payload)
                if cand.has_any or cand.instrumental:
                    result = cand
        except Exception:
            saw_network_error = True

        # 2. Fallback via /api/search with ±4s duration matching
        if result is None or (not result.has_synced and not result.instrumental):
            try:
                status, payload = self._get_json_capped(
                    _LYRICS_API_SEARCH_URL,
                    {"track_name": clean_title, "artist_name": clean_artist},
                )
                if status == 200:
                    fallback = self._pick_search_candidate(
                        payload, dur_int if dur_int > 0 else None
                    )
                    if fallback is not None:
                        if result is None or (fallback.has_synced and not result.has_synced):
                            result = fallback
            except Exception:
                saw_network_error = True

        final_res = result if result is not None else LyricsResult(source="lrclib")
        if result is not None or not saw_network_error:
            with self._lock:
                self._cache[key] = final_res
                self._cache.move_to_end(key)
                while len(self._cache) > self._cache_max_entries:
                    self._cache.popitem(last=False)
        return final_res


def sanitize_error_message(message: object, max_len: int = 160) -> str:
    """Strip any upstream signed URLs and control characters from user-facing error text."""
    text = str(message or "").replace("\r", " ").replace("\n", " ").replace("\x00", "")
    text = _URL_REDACT_RE.sub("[redacted-url]", text).strip()
    if len(text) > max_len:
        text = text[: max_len - 1].rstrip() + "…"
    return text or "Bilinmeyen hata"


def _has_control_chars(value: str) -> bool:
    return "\r" in value or "\n" in value or "\x00" in value


def is_allowed_stream_url(url: object) -> bool:
    if not isinstance(url, str):
        return False
    if _has_control_chars(url):
        return False
    cleaned = url.strip()
    if not cleaned or cleaned.startswith("-"):
        return False
    try:
        parsed = urllib.parse.urlparse(cleaned)
    except ValueError:
        return False
    if parsed.scheme.lower() != "https" or not parsed.hostname:
        return False
    if parsed.username is not None or parsed.password is not None:
        return False
    if parsed.port not in (None, 443):
        return False
    host = parsed.hostname.lower().rstrip(".")
    return host in _ALLOWED_STREAM_EXACT_HOSTS or host.endswith(
        _ALLOWED_STREAM_HOST_SUFFIXES
    )


def _format_audio_quality_label(
    codec_or_mime: str | None,
    *,
    bitrate_bps: int | None = None,
    abr_kbps: float | None = None,
    itag: int | None = None,
) -> str | None:
    raw = (codec_or_mime or "").lower()
    codec = ""
    if "opus" in raw or "webm" in raw:
        codec = "OPUS"
    elif "mp4a" in raw or "aac" in raw or "m4a" in raw or "audio/mp4" in raw:
        codec = "AAC"
    elif "vorbis" in raw or "ogg" in raw:
        codec = "OGG"
    elif "flac" in raw:
        codec = "FLAC"
    elif "mp3" in raw or "mpeg" in raw:
        codec = "MP3"

    kbps = 0
    if abr_kbps is not None and abr_kbps > 0:
        kbps = int(round(abr_kbps))
    elif bitrate_bps is not None and bitrate_bps > 0:
        kbps = int(round(bitrate_bps / 1000.0))
    elif itag in _ITAG_NOMINAL_BITRATE_BPS:
        kbps = int(round(_ITAG_NOMINAL_BITRATE_BPS[itag] / 1000.0))

    label = f"{codec} {kbps}k" if (codec and kbps > 0) else (codec or (f"{kbps}k" if kbps > 0 else ""))
    cleaned = _QUALITY_LABEL_RE.sub("", label).strip()
    return cleaned or None


def _is_track_in_blocked_artists(track: Track, blocked_artists: tuple) -> bool:
    for entry in blocked_artists:
        if isinstance(entry, tuple):
            if len(entry) >= 3:
                bid, bname = entry[1], entry[2]
            elif len(entry) == 2:
                bid, bname = entry[0], entry[1]
            else:
                continue
            if LocalStore._artist_matches_blocked(
                str(bid) if bid else None,
                str(bname or ""),
                track.artist_id,
                track.artist,
            ):
                return True
        elif isinstance(entry, str):
            if LocalStore._artist_matches_blocked(
                None,
                entry,
                track.artist_id,
                track.artist,
            ):
                return True
    return False


def shuffle_tracks(
    tracks: list[Track] | tuple[Track, ...],
    blocked_artists: object = None,
    rng: random.Random | None = None,
    *,
    is_blocked: Callable[[Track], bool] | None = None,
) -> list[Track]:
    """Return a deduplicated, blocked-artist-filtered, CSPRNG-shuffled copy of tracks."""
    if not tracks:
        return []
    blocked_tuple = tuple(blocked_artists) if blocked_artists else ()
    combined: list[Track] = []
    seen: set[str] = set()
    for track in tracks:
        if not isinstance(track, Track):
            continue
        vid = (track.video_id or "").strip()
        if not vid or vid in seen:
            continue
        if is_blocked is not None and is_blocked(track):
            continue
        if blocked_tuple and _is_track_in_blocked_artists(track, blocked_tuple):
            continue
        seen.add(vid)
        combined.append(track)
    if len(combined) > 1:
        shuffler = rng if rng is not None else random.SystemRandom()
        shuffler.shuffle(combined)
    return combined


def shuffle_upcoming_queue(
    queue: list[Track] | tuple[Track, ...],
    current_index: int,
    rng: random.Random | None = None,
    *,
    blocked_artists: object = None,
    deduplicate: bool = True,
    is_blocked: Callable[[Track], bool] | None = None,
) -> tuple[list[Track], int]:
    """Shuffle upcoming queue tracks after current_index without interrupting playback.

    Scrubs duplicates (when deduplicate=True) and blocked tracks (when blocked_artists
    or is_blocked is supplied) from the upcoming segment while preserving 0..current_index.
    If no track is active (current_index out of range), cleans and shuffles the whole copy.
    Returns (new_queue, shuffled_count).
    """
    items = list(queue) if queue else []
    if not items:
        return ([], 0)
    blocked_tuple = tuple(blocked_artists) if blocked_artists else ()
    shuffler = rng if rng is not None else random.SystemRandom()

    def _filter_segment(segment: list[Track], initial_seen: set[str]) -> list[Track]:
        cleaned: list[Track] = []
        seen = set(initial_seen)
        for track in segment:
            if not isinstance(track, Track):
                continue
            vid = (track.video_id or "").strip()
            if deduplicate:
                if not vid or vid in seen:
                    continue
            if is_blocked is not None and is_blocked(track):
                continue
            if blocked_tuple and _is_track_in_blocked_artists(track, blocked_tuple):
                continue
            if deduplicate:
                seen.add(vid)
            cleaned.append(track)
        return cleaned

    if 0 <= current_index < len(items):
        prefix = items[: current_index + 1]
        prefix_seen = (
            {(t.video_id or "").strip() for t in prefix if isinstance(t, Track) and (t.video_id or "").strip()}
            if deduplicate
            else set()
        )
        upcoming = _filter_segment(items[current_index + 1 :], prefix_seen)
        if len(upcoming) <= 1:
            return (prefix + upcoming, 0)
        shuffler.shuffle(upcoming)
        return (prefix + upcoming, len(upcoming))

    cleaned_all = _filter_segment(items, set())
    if len(cleaned_all) <= 1:
        return (cleaned_all, 0)
    shuffler.shuffle(cleaned_all)
    return (cleaned_all, len(cleaned_all))


def collect_artist_shuffle_tracks(
    profile: dict,
    *,
    is_blocked: Callable[[Track], bool] | None = None,
    rng: random.Random | None = None,
) -> list[Track]:
    """Gather all artist tracks across profile buckets, dedupe by video_id, filter blocked, and shuffle."""
    if not isinstance(profile, dict):
        return []
    raw_combined: list[Track] = []
    for keys in (("all", "all_tracks"), ("popular", "popular_tracks"), ("latest", "latest_tracks")):
        for key in keys:
            raw_list = profile.get(key)
            if isinstance(raw_list, list):
                raw_combined.extend(raw_list)
    return shuffle_tracks(raw_combined, rng=rng, is_blocked=is_blocked)


def user_agent_for_stream_url(url: str) -> str | None:
    try:
        qs = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)
    except Exception:
        return None
    client = (qs.get("c") or [""])[0].strip().upper()
    if client == "VISIONOS":
        return _VISIONOS_UA_102
    if client == "ANDROID_VR":
        return _ANDROID_VR_UA_65
    return None

DISCOVER_GENRES: tuple[str, ...] = (
    "Tümü",
    "Türkçe Pop",
    "Türkçe Rap",
    "Türkçe Rock",
    "Alternatif",
    "Elektronik",
    "Akustik",
    "Global Hit",
    "Chill",
)

_GENRE_QUERIES: dict[str, tuple[str, str]] = {
    "Türkçe Pop": ("yeni türkçe pop şarkılar 2026", "türkçe pop sanatçıları"),
    "Türkçe Rap": ("yeni türkçe rap şarkılar 2026", "türkçe rap sanatçıları"),
    "Türkçe Rock": ("yeni türkçe rock şarkılar", "türkçe rock grupları"),
    "Alternatif": ("türkçe alternatif indie yeni şarkılar", "türkçe alternatif sanatçılar"),
    "Elektronik": ("new electronic dance music 2026", "electronic music artists"),
    "Akustik": ("türkçe akustik canlı şarkılar", "türkçe akustik sanatçılar"),
    "Global Hit": ("global top hits 2026", "top pop artists 2026"),
    "Chill": ("chill indie lofi mix 2026", "indie chill artists"),
}


def _parse_semver(version: str) -> tuple[int, ...]:
    cleaned = version.strip().lstrip("vV")
    core = cleaned.split("-", 1)[0].split("+", 1)[0]
    if not core:
        return (0,)
    parts: list[int] = []
    for part in core.split("."):
        digits = ""
        for ch in part:
            if ch.isdigit():
                digits += ch
            else:
                break
        parts.append(int(digits) if digits else 0)
    return tuple(parts) if parts else (0,)


def compare_versions(v1: str, v2: str) -> int:
    """Compare two semver-like strings. Returns 1 if v1 > v2, -1 if v1 < v2, 0 if equal."""
    p1 = list(_parse_semver(v1))
    p2 = list(_parse_semver(v2))
    max_len = max(len(p1), len(p2))
    p1.extend([0] * (max_len - len(p1)))
    p2.extend([0] * (max_len - len(p2)))
    if p1 > p2:
        return 1
    if p1 < p2:
        return -1
    return 0


def is_newer_version(latest: str, current: str = APP_VERSION) -> bool:
    return compare_versions(latest, current) > 0


@dataclass(frozen=True)
class Track:
    video_id: str
    title: str
    artist: str
    duration_seconds: int | None = None
    source_type: str = "SONG"
    artist_id: str | None = None

    @staticmethod
    def format_duration(seconds: int | None) -> str:
        if seconds is None or seconds <= 0:
            return "--:--"
        hours = seconds // 3600
        mins = (seconds % 3600) // 60
        secs = seconds % 60
        if hours > 0:
            return f"{hours:02d}:{mins:02d}:{secs:02d}"
        return f"{mins:02d}:{secs:02d}"

    @property
    def formatted_duration(self) -> str:
        return self.format_duration(self.duration_seconds)


def _parse_duration_text(text: str | None) -> int | None:
    if not text or ":" not in text:
        return None
    parts = text.strip().split(":")
    try:
        nums = [int(p) for p in parts]
    except ValueError:
        return None
    if len(nums) == 2:
        return nums[0] * 60 + nums[1]
    if len(nums) == 3:
        return nums[0] * 3600 + nums[1] * 60 + nums[2]
    return None


def _app_base_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


class LocalStore:
    """Portable SQLite store kept in ./data/ytm_terminal.db next to the app."""

    def __init__(
        self,
        db_path: Path | None = None,
        backup_path: Path | None = None,
    ) -> None:
        if db_path is None:
            data_dir = _app_base_dir() / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            db_path = data_dir / "ytm_terminal.db"
        self.db_path = Path(db_path)
        if backup_path is None:
            self.backup_path = self.db_path.parent / "backups" / "ytm_library_backup.json"
        else:
            self.backup_path = Path(backup_path)
        self._lock = threading.Lock()
        self._backup_lock = threading.Lock()
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        return sqlite3.connect(self.db_path)

    def _init_db(self) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS favorites (
                    video_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    artist TEXT NOT NULL,
                    duration_seconds INTEGER,
                    source_type TEXT NOT NULL,
                    added_at INTEGER NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS history (
                    video_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    artist TEXT NOT NULL,
                    duration_seconds INTEGER,
                    source_type TEXT NOT NULL,
                    played_at INTEGER NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS playlists (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL,
                    created_at INTEGER NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS playlist_tracks (
                    playlist_id INTEGER NOT NULL,
                    video_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    artist TEXT NOT NULL,
                    duration_seconds INTEGER,
                    source_type TEXT NOT NULL,
                    added_at INTEGER NOT NULL,
                    PRIMARY KEY (playlist_id, video_id)
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS followed_artists (
                    artist_id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    followed_at INTEGER NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS blocked_artists (
                    artist_key TEXT PRIMARY KEY,
                    artist_id TEXT,
                    name TEXT NOT NULL,
                    blocked_at INTEGER NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS app_prefs (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """
            )

    def get_pref(self, key: str) -> str | None:
        with self._lock, closing(self._connect()) as conn:
            row = conn.execute(
                "SELECT value FROM app_prefs WHERE key = ? LIMIT 1",
                (key,),
            ).fetchone()
        return str(row[0]) if row else None

    def set_pref(self, key: str, value: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "INSERT OR REPLACE INTO app_prefs (key, value) VALUES (?, ?)",
                (key, value),
            )

    def delete_pref(self, key: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM app_prefs WHERE key = ?",
                (key,),
            )

    def get_bool_pref(self, key: str, default: bool = True) -> bool:
        raw = self.get_pref(key)
        if raw is None:
            return default
        norm = raw.strip().lower()
        if norm in ("1", "true", "yes", "on"):
            return True
        if norm in ("0", "false", "no", "off"):
            return False
        return default

    def set_bool_pref(self, key: str, value: bool) -> None:
        self.set_pref(key, "1" if value else "0")

    def get_favorites(self) -> list[Track]:
        with self._lock, closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT video_id, title, artist, duration_seconds, source_type "
                "FROM favorites ORDER BY added_at DESC"
            ).fetchall()
        return [
            Track(
                video_id=r[0],
                title=r[1],
                artist=r[2],
                duration_seconds=r[3],
                source_type=r[4],
            )
            for r in rows
        ]

    def get_playlists(self) -> list[tuple[int, str, int]]:
        with self._lock, closing(self._connect()) as conn:
            rows = conn.execute(
                """
                SELECT p.id, p.name, COUNT(pt.video_id)
                FROM playlists p
                LEFT JOIN playlist_tracks pt ON pt.playlist_id = p.id
                GROUP BY p.id, p.name
                ORDER BY p.created_at DESC
                """
            ).fetchall()
        return [(int(r[0]), str(r[1]), int(r[2])) for r in rows]

    def create_playlist(self, name: str) -> int:
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("Liste adı boş olamaz")
        with self._lock, closing(self._connect()) as conn, conn:
            cur = conn.execute(
                "INSERT INTO playlists (name, created_at) VALUES (?, ?)",
                (clean_name, int(time.time())),
            )
            pid = int(cur.lastrowid)
        self._auto_backup()
        return pid

    def delete_playlist(self, playlist_id: int) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM playlist_tracks WHERE playlist_id = ?",
                (playlist_id,),
            )
            conn.execute("DELETE FROM playlists WHERE id = ?", (playlist_id,))
        self._auto_backup()

    def get_playlist_tracks(self, playlist_id: int) -> list[Track]:
        with self._lock, closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT video_id, title, artist, duration_seconds, source_type "
                "FROM playlist_tracks WHERE playlist_id = ? ORDER BY added_at ASC",
                (playlist_id,),
            ).fetchall()
        return [
            Track(
                video_id=r[0],
                title=r[1],
                artist=r[2],
                duration_seconds=r[3],
                source_type=r[4],
            )
            for r in rows
        ]

    def add_track_to_playlist(self, playlist_id: int, track: Track) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO playlist_tracks
                (playlist_id, video_id, title, artist, duration_seconds, source_type, added_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    playlist_id,
                    track.video_id,
                    track.title,
                    track.artist,
                    track.duration_seconds,
                    track.source_type,
                    int(time.time()),
                ),
            )
        self._auto_backup()

    def remove_track_from_playlist(self, playlist_id: int, video_id: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM playlist_tracks WHERE playlist_id = ? AND video_id = ?",
                (playlist_id, video_id),
            )
        self._auto_backup()

    def get_followed_artists(self) -> list[tuple[str, str]]:
        with self._lock, closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT artist_id, name FROM followed_artists ORDER BY followed_at DESC"
            ).fetchall()
        return [(str(r[0]), str(r[1])) for r in rows]

    def is_artist_followed(self, artist_id: str | None, name: str) -> bool:
        norm = name.strip().lower()
        for aid, aname in self.get_followed_artists():
            if (artist_id and aid == artist_id) or aname.strip().lower() == norm:
                return True
        return False

    def follow_artist(self, artist_id: str, name: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO followed_artists (artist_id, name, followed_at)
                VALUES (?, ?, ?)
                """,
                (artist_id, name.strip(), int(time.time())),
            )
        self._auto_backup()

    def unfollow_artist(self, artist_id: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM followed_artists WHERE artist_id = ?",
                (artist_id,),
            )
        self._auto_backup()

    @staticmethod
    def _blocked_key(artist_id: str | None, name: str) -> str:
        clean_id = (artist_id or "").strip()
        if clean_id:
            return clean_id
        return f"name:{name.strip().lower()}"

    @staticmethod
    def _artist_matches_blocked(
        blocked_id: str | None,
        blocked_name: str,
        target_id: str | None,
        target_name: str,
    ) -> bool:
        b_id = (blocked_id or "").strip()
        t_id = (target_id or "").strip()
        if b_id and t_id and b_id == t_id:
            return True
        b_norm = blocked_name.strip().lower()
        t_norm = target_name.strip().lower()
        if not b_norm:
            return False
        if t_norm == b_norm:
            return True
        parts = re.split(
            r"\s*(?:,|&|\bfeat\.?|\bft\.?|\bve\b|\bx\b|\|)\s*",
            t_norm,
        )
        return any(p.strip() == b_norm for p in parts)

    def get_blocked_artists(self) -> list[tuple[str, str | None, str]]:
        with self._lock, closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT artist_key, artist_id, name FROM blocked_artists ORDER BY blocked_at DESC"
            ).fetchall()
        return [(str(r[0]), str(r[1]) if r[1] else None, str(r[2])) for r in rows]

    def is_artist_blocked(self, artist_id: str | None, name: str) -> bool:
        for _, bid, bname in self.get_blocked_artists():
            if self._artist_matches_blocked(bid, bname, artist_id, name):
                return True
        return False

    def is_track_blocked(self, track: Track) -> bool:
        return self.is_artist_blocked(track.artist_id, track.artist)

    def block_artist(self, artist_id: str | None, name: str) -> tuple[str, str | None, str]:
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("Sanatçı adı boş olamaz")
        clean_id = (artist_id or "").strip() or None
        key = self._blocked_key(clean_id, clean_name)
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO blocked_artists (artist_key, artist_id, name, blocked_at)
                VALUES (?, ?, ?, ?)
                """,
                (key, clean_id, clean_name, int(time.time())),
            )
            if clean_id:
                conn.execute("DELETE FROM followed_artists WHERE artist_id = ?", (clean_id,))
            conn.execute(
                "DELETE FROM followed_artists WHERE LOWER(name) = LOWER(?)",
                (clean_name,),
            )
        self._auto_backup()
        return (key, clean_id, clean_name)

    def unblock_artist(
        self,
        artist_key: str | None = None,
        artist_id: str | None = None,
        name: str | None = None,
    ) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            if artist_key and artist_key.strip():
                conn.execute(
                    "DELETE FROM blocked_artists WHERE artist_key = ?",
                    (artist_key.strip(),),
                )
            else:
                if artist_id and artist_id.strip():
                    cid = artist_id.strip()
                    conn.execute(
                        "DELETE FROM blocked_artists WHERE artist_id = ? OR artist_key = ?",
                        (cid, cid),
                    )
                if name and name.strip():
                    cname = name.strip()
                    conn.execute(
                        "DELETE FROM blocked_artists WHERE LOWER(name) = LOWER(?) OR artist_key = ?",
                        (cname, f"name:{cname.lower()}"),
                    )
        self._auto_backup()

    def export_sync_snapshot(self) -> dict:
        favs = [
            {
                "videoId": t.video_id,
                "title": t.title,
                "artist": t.artist,
                "durationSeconds": t.duration_seconds,
                "sourceType": t.source_type,
            }
            for t in self.get_favorites()
        ]
        artists = [
            {"artistId": aid, "name": name}
            for aid, name in self.get_followed_artists()
        ]
        blocked = [
            {
                "artistKey": key,
                **({"artistId": aid} if aid else {}),
                "name": name,
            }
            for key, aid, name in self.get_blocked_artists()
        ]
        playlists = []
        for pid, name, _ in self.get_playlists():
            tracks = [
                {
                    "videoId": t.video_id,
                    "title": t.title,
                    "artist": t.artist,
                    "durationSeconds": t.duration_seconds,
                    "sourceType": t.source_type,
                }
                for t in self.get_playlist_tracks(pid)
            ]
            playlists.append({"name": name, "tracks": tracks})
        return {
            "favorites": favs,
            "followedArtists": artists,
            "blockedArtists": blocked,
            "playlists": playlists,
        }

    def is_library_empty(self) -> bool:
        """Return True only when favorites, followed_artists, blocked_artists, and playlists are all empty."""
        with self._lock, closing(self._connect()) as conn:
            for table in ("favorites", "followed_artists", "blocked_artists", "playlists"):
                row = conn.execute(f"SELECT 1 FROM {table} LIMIT 1").fetchone()
                if row is not None:
                    return False
        return True

    def write_local_backup(self) -> Path:
        """Atomically write non-sensitive library snapshot (zero tokens/secrets) to data/backups/."""
        snapshot = self.export_sync_snapshot()
        safe_payload = {
            "favorites": snapshot.get("favorites", []),
            "followedArtists": snapshot.get("followedArtists", []),
            "blockedArtists": snapshot.get("blockedArtists", []),
            "playlists": snapshot.get("playlists", []),
        }
        raw = json.dumps(safe_payload, ensure_ascii=False, indent=2).encode("utf-8")
        if len(raw) > _MAX_LOCAL_BACKUP_BYTES:
            raise ValueError("Yerel yedek dosyası boyut sınırını (5 MiB) aşıyor.")

        backup_dir = self.backup_path.parent
        with self._backup_lock:
            backup_dir.mkdir(parents=True, exist_ok=True)
            fd, tmp_name = tempfile.mkstemp(
                prefix=".ytm_backup_",
                suffix=".tmp",
                dir=str(backup_dir),
            )
            tmp_path = Path(tmp_name)
            try:
                with os.fdopen(fd, "wb") as f:
                    f.write(raw)
                    f.flush()
                    os.fsync(f.fileno())
                os.replace(tmp_path, self.backup_path)
            except Exception:
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError:
                    pass
                raise
        return self.backup_path

    def _auto_backup(self) -> bool:
        """Best-effort atomic auto-backup after library mutations; never disrupts user actions."""
        try:
            self.write_local_backup()
            return True
        except Exception:
            return False

    def has_local_backup(self) -> bool:
        """Return True when a valid, non-empty local library backup within the 5 MiB cap exists."""
        try:
            if not self.backup_path.is_file():
                return False
            size = self.backup_path.stat().st_size
            if size <= 0 or size > _MAX_LOCAL_BACKUP_BYTES:
                return False
            with open(self.backup_path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, dict):
                return False
            for key in ("favorites", "followedArtists", "blockedArtists", "playlists"):
                val = data.get(key)
                if isinstance(val, list) and len(val) > 0:
                    return True
            return False
        except Exception:
            return False

    def restore_local_backup(self) -> int:
        """Safely merge local library backup (enforcing 5 MiB cap) and return restored item count."""
        if not self.backup_path.is_file():
            raise FileNotFoundError("Yerel kütüphane yedeği bulunamadı.")
        size = self.backup_path.stat().st_size
        if size > _MAX_LOCAL_BACKUP_BYTES:
            raise ValueError("Yerel yedek dosyası boyut sınırını (5 MiB) aşıyor.")
        with open(self.backup_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("Geçersiz yerel yedek dosyası.")

        filtered = {
            "favorites": data.get("favorites") if isinstance(data.get("favorites"), list) else [],
            "followedArtists": data.get("followedArtists") if isinstance(data.get("followedArtists"), list) else [],
            "blockedArtists": data.get("blockedArtists") if isinstance(data.get("blockedArtists"), list) else [],
            "playlists": data.get("playlists") if isinstance(data.get("playlists"), list) else [],
        }
        before_favs = len(self.get_favorites())
        before_artists = len(self.get_followed_artists())
        before_blocked = len(self.get_blocked_artists())
        before_playlists = len(self.get_playlists())

        self.merge_sync_snapshot(filtered)

        after_favs = len(self.get_favorites())
        after_artists = len(self.get_followed_artists())
        after_blocked = len(self.get_blocked_artists())
        after_playlists = len(self.get_playlists())
        return max(
            0,
            (after_favs - before_favs)
            + (after_artists - before_artists)
            + (after_blocked - before_blocked)
            + (after_playlists - before_playlists),
        )

    @staticmethod
    def _clean_sync_str(value: object, max_len: int) -> str | None:
        if not isinstance(value, str):
            return None
        cleaned = value.strip()
        if not cleaned or len(cleaned) > max_len:
            return None
        return cleaned

    @staticmethod
    def _clean_sync_duration(value: object) -> int | None:
        if value is None or isinstance(value, bool):
            return None
        if isinstance(value, int) and 0 <= value <= 604800:
            return value
        return None

    def merge_sync_snapshot(self, data: dict) -> None:
        if not isinstance(data, dict):
            raise ValueError("Geçersiz senkronizasyon verisi.")
        now = int(time.time())
        raw_favs = data.get("favorites")
        raw_artists = data.get("followedArtists")
        raw_blocked = data.get("blockedArtists")
        raw_playlists = data.get("playlists")

        with self._lock, closing(self._connect()) as conn, conn:
            if isinstance(raw_favs, list):
                for item in raw_favs[:_MAX_SYNC_FAVORITES]:
                    if not isinstance(item, dict):
                        continue
                    vid = item.get("videoId")
                    if not is_valid_video_id(vid):
                        continue
                    title = self._clean_sync_str(item.get("title"), 300)
                    artist = self._clean_sync_str(item.get("artist"), 200)
                    if not title or not artist:
                        continue
                    source_type = self._clean_sync_str(item.get("sourceType"), 32) or "SONG"
                    conn.execute(
                        """
                        INSERT OR IGNORE INTO favorites
                        (video_id, title, artist, duration_seconds, source_type, added_at)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                        (
                            vid,
                            title,
                            artist,
                            self._clean_sync_duration(item.get("durationSeconds")),
                            source_type,
                            now,
                        ),
                    )

            if isinstance(raw_artists, list):
                for art in raw_artists[:_MAX_SYNC_ARTISTS]:
                    if not isinstance(art, dict):
                        continue
                    aid = self._clean_sync_str(art.get("artistId"), 128)
                    name = self._clean_sync_str(art.get("name"), 200)
                    if not aid or not name:
                        continue
                    conn.execute(
                        """
                        INSERT OR IGNORE INTO followed_artists (artist_id, name, followed_at)
                        VALUES (?, ?, ?)
                        """,
                        (aid, name, now),
                    )

            if isinstance(raw_blocked, list):
                for b in raw_blocked[:_MAX_SYNC_BLOCKED]:
                    if not isinstance(b, dict):
                        continue
                    bname = self._clean_sync_str(b.get("name"), 200)
                    if not bname:
                        continue
                    baid = self._clean_sync_str(b.get("artistId"), 128)
                    bkey = (
                        self._clean_sync_str(b.get("artistKey"), 256)
                        or self._blocked_key(baid, bname)
                    )
                    conn.execute(
                        """
                        INSERT OR IGNORE INTO blocked_artists (artist_key, artist_id, name, blocked_at)
                        VALUES (?, ?, ?, ?)
                        """,
                        (bkey, baid, bname, now),
                    )

            if isinstance(raw_playlists, list):
                for pl in raw_playlists[:_MAX_SYNC_PLAYLISTS]:
                    if not isinstance(pl, dict):
                        continue
                    pl_name = self._clean_sync_str(pl.get("name"), 200)
                    if not pl_name:
                        continue
                    row = conn.execute(
                        "SELECT id FROM playlists WHERE LOWER(name) = LOWER(?) LIMIT 1",
                        (pl_name,),
                    ).fetchone()
                    if row:
                        pid = int(row[0])
                    else:
                        cur = conn.execute(
                            "INSERT INTO playlists (name, created_at) VALUES (?, ?)",
                            (pl_name, now),
                        )
                        pid = int(cur.lastrowid)

                    raw_tracks = pl.get("tracks")
                    if not isinstance(raw_tracks, list):
                        continue
                    for t in raw_tracks[:_MAX_SYNC_PLAYLIST_TRACKS]:
                        if not isinstance(t, dict):
                            continue
                        vid = t.get("videoId")
                        if not is_valid_video_id(vid):
                            continue
                        title = self._clean_sync_str(t.get("title"), 300)
                        artist = self._clean_sync_str(t.get("artist"), 200)
                        if not title or not artist:
                            continue
                        source_type = self._clean_sync_str(t.get("sourceType"), 32) or "SONG"
                        conn.execute(
                            """
                            INSERT OR IGNORE INTO playlist_tracks
                            (playlist_id, video_id, title, artist, duration_seconds, source_type, added_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                pid,
                                vid,
                                title,
                                artist,
                                self._clean_sync_duration(t.get("durationSeconds")),
                                source_type,
                                now,
                            ),
                        )
        self._auto_backup()

    def is_favorite(self, video_id: str) -> bool:
        with self._lock, closing(self._connect()) as conn:
            row = conn.execute(
                "SELECT 1 FROM favorites WHERE video_id = ? LIMIT 1",
                (video_id,),
            ).fetchone()
        return row is not None

    def toggle_favorite(self, track: Track) -> bool:
        with self._lock, closing(self._connect()) as conn, conn:
            exists = conn.execute(
                "SELECT 1 FROM favorites WHERE video_id = ? LIMIT 1",
                (track.video_id,),
            ).fetchone()
            if exists:
                conn.execute(
                    "DELETE FROM favorites WHERE video_id = ?",
                    (track.video_id,),
                )
                is_fav = False
            else:
                conn.execute(
                    """
                    INSERT OR REPLACE INTO favorites
                    (video_id, title, artist, duration_seconds, source_type, added_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    (
                        track.video_id,
                        track.title,
                        track.artist,
                        track.duration_seconds,
                        track.source_type,
                        int(time.time()),
                    ),
                )
                is_fav = True
        self._auto_backup()
        return is_fav

    def record_history(self, track: Track) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO history
                (video_id, title, artist, duration_seconds, source_type, played_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                (
                    track.video_id,
                    track.title,
                    track.artist,
                    track.duration_seconds,
                    track.source_type,
                    int(time.time()),
                ),
            )

    def get_recent_history(self, limit: int = 20) -> list[Track]:
        with self._lock, closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT video_id, title, artist, duration_seconds, source_type "
                "FROM history ORDER BY played_at DESC LIMIT ?",
                (limit,),
            ).fetchall()
        return [
            Track(
                video_id=r[0],
                title=r[1],
                artist=r[2],
                duration_seconds=r[3],
                source_type=r[4],
            )
            for r in rows
        ]


class YtmBackend:
    """Anonymous YouTube Music API + fast InnerTube extractor with yt-dlp fallback."""

    def __init__(self) -> None:
        self._ytm = YTMusic()
        self._http = requests.Session()
        self._url_cache: OrderedDict[tuple[str, bool], tuple[str, float]] = OrderedDict()
        self._quality_cache: OrderedDict[tuple[str, bool], str] = OrderedDict()
        self._loudness_cache: OrderedDict[str, tuple[float, float]] = OrderedDict()
        self._cache_lock = threading.Lock()
        self._inflight: dict[tuple[str, bool], threading.Event] = {}
        self._inflight_results: dict[tuple[str, bool], tuple[str | None, Exception | None]] = {}
        self._last_winning_client: str | None = None
        self._client_lock = threading.Lock()
        self._ydl_instances: dict[bool, yt_dlp.YoutubeDL] = {}
        self._ydl_lock = threading.Lock()

    def _parse_item(self, item: dict, default_type: str = "SONG") -> Track | None:
        video_id = item.get("videoId")
        title = item.get("title")
        if not video_id or not title:
            return None
        artists = item.get("artists") or []
        artist_name = (
            ", ".join(a.get("name", "") for a in artists if a.get("name"))
            or "Unknown"
        )
        artist_id = artists[0].get("id") if artists else None
        duration = item.get("duration_seconds")
        if duration is None:
            duration = _parse_duration_text(item.get("duration") or item.get("length"))
        return Track(
            video_id=video_id,
            title=title,
            artist=artist_name,
            duration_seconds=duration,
            source_type=default_type,
            artist_id=artist_id,
        )

    def search(self, query: str) -> list[Track]:
        q = query.strip()
        if not q:
            return []
        tracks: list[Track] = []
        seen: set[str] = set()

        for filt, typ, lim in (("songs", "SONG", 18), ("videos", "VIDEO", 10)):
            try:
                items = self._ytm.search(q, filter=filt, limit=lim)
            except Exception:
                items = []
            for item in items:
                t = self._parse_item(item, default_type=typ)
                if t and t.video_id not in seen:
                    seen.add(t.video_id)
                    tracks.append(t)
        return tracks

    def get_similar(self, video_id: str) -> list[Track]:
        try:
            watch = self._ytm.get_watch_playlist(videoId=video_id, limit=20)
        except Exception:
            return []
        tracks: list[Track] = []
        for item in watch.get("tracks", []):
            t = self._parse_item(item, default_type="SONG")
            if t and t.video_id != video_id:
                tracks.append(t)
        return tracks

    def _browse_music(self, browse_id: str) -> dict | None:
        try:
            resp = self._http.post(
                "https://music.youtube.com/youtubei/v1/browse?prettyPrint=false",
                json={
                    "context": {
                        "client": {
                            "clientName": "WEB_REMIX",
                            "clientVersion": "1.20260707.12.00",
                            "hl": "tr",
                            "gl": "TR",
                        }
                    },
                    "browseId": browse_id,
                },
                headers={
                    "Content-Type": "application/json",
                    "Origin": "https://music.youtube.com",
                    "Referer": "https://music.youtube.com/",
                    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36",
                },
                timeout=10,
            )
            if resp.status_code != 200:
                return None
            data = resp.json()
            return data if isinstance(data, dict) else None
        except Exception:
            return None

    @staticmethod
    def _runs_text(runs_obj: object) -> str:
        if not isinstance(runs_obj, dict):
            return ""
        runs = runs_obj.get("runs")
        if not isinstance(runs, list):
            return ""
        return "".join(str(r.get("text", "")) for r in runs if isinstance(r, dict)).strip()

    @staticmethod
    def _extract_carousel_sections(data: dict) -> list:
        try:
            return data["contents"]["singleColumnBrowseResultsRenderer"]["tabs"][0][
                "tabRenderer"
            ]["content"]["sectionListRenderer"]["contents"]
        except (KeyError, IndexError, TypeError):
            return []

    @classmethod
    def parse_explore_tracks(cls, data: dict) -> tuple[list[Track], list[Track]]:
        trending: list[Track] = []
        fresh: list[Track] = []
        seen_trend: set[str] = set()
        seen_fresh: set[str] = set()

        for section in cls._extract_carousel_sections(data):
            if not isinstance(section, dict):
                continue
            shelf = section.get("musicCarouselShelfRenderer")
            if not isinstance(shelf, dict):
                continue
            title = cls._runs_text(
                (shelf.get("header") or {}).get("musicCarouselShelfBasicHeaderRenderer", {}).get("title")
            ).lower()
            is_trend = "trend" in title
            is_fresh = "yeni" in title and "ruh" not in title
            if not is_trend and not is_fresh:
                continue

            for item in shelf.get("contents", []):
                if not isinstance(item, dict):
                    continue
                track: Track | None = None
                if isinstance(item.get("musicResponsiveListItemRenderer"), dict):
                    r = item["musicResponsiveListItemRenderer"]
                    vid = (r.get("playlistItemData") or {}).get("videoId")
                    cols = r.get("flexColumns") or []
                    t_title = (
                        cls._runs_text(cols[0].get("musicResponsiveListItemFlexColumnRenderer", {}).get("text"))
                        if len(cols) > 0 and isinstance(cols[0], dict)
                        else ""
                    )
                    sub = (
                        cls._runs_text(cols[1].get("musicResponsiveListItemFlexColumnRenderer", {}).get("text"))
                        if len(cols) > 1 and isinstance(cols[1], dict)
                        else ""
                    )
                    artist = sub.split("•")[0].strip() if sub else "Bilinmeyen Sanatçı"
                    if vid and t_title:
                        track = Track(
                            video_id=str(vid),
                            title=t_title,
                            artist=artist or "Bilinmeyen Sanatçı",
                            source_type="TREND" if is_trend else "NEW",
                        )
                elif isinstance(item.get("musicTwoRowItemRenderer"), dict):
                    r = item["musicTwoRowItemRenderer"]
                    vid = (r.get("navigationEndpoint") or {}).get("watchEndpoint", {}).get("videoId")
                    t_title = cls._runs_text(r.get("title"))
                    sub = cls._runs_text(r.get("subtitle"))
                    artist = sub.split("•")[0].strip() if sub else "Bilinmeyen Sanatçı"
                    if vid and t_title:
                        track = Track(
                            video_id=str(vid),
                            title=t_title,
                            artist=artist or "Bilinmeyen Sanatçı",
                            source_type="NEW" if is_fresh else "TREND",
                        )

                if track is None:
                    continue
                if is_trend and track.video_id not in seen_trend:
                    seen_trend.add(track.video_id)
                    trending.append(track)
                elif is_fresh and track.video_id not in seen_fresh:
                    seen_fresh.add(track.video_id)
                    fresh.append(track)
        return trending, fresh

    @classmethod
    def parse_chart_artists(cls, data: dict) -> list[tuple[str, str, str]]:
        artists: list[tuple[str, str, str]] = []
        seen: set[str] = set()
        for section in cls._extract_carousel_sections(data):
            if not isinstance(section, dict):
                continue
            shelf = section.get("musicCarouselShelfRenderer")
            if not isinstance(shelf, dict):
                continue
            for item in shelf.get("contents", []):
                if not isinstance(item, dict):
                    continue
                r = item.get("musicResponsiveListItemRenderer")
                if not isinstance(r, dict):
                    continue
                aid = (r.get("navigationEndpoint") or {}).get("browseEndpoint", {}).get("browseId")
                if not aid or not str(aid).startswith("UC") or aid in seen:
                    continue
                cols = r.get("flexColumns") or []
                name = (
                    cls._runs_text(cols[0].get("musicResponsiveListItemFlexColumnRenderer", {}).get("text"))
                    if len(cols) > 0 and isinstance(cols[0], dict)
                    else ""
                )
                sub = (
                    cls._runs_text(cols[1].get("musicResponsiveListItemFlexColumnRenderer", {}).get("text"))
                    if len(cols) > 1 and isinstance(cols[1], dict)
                    else ""
                )
                if name:
                    seen.add(str(aid))
                    artists.append((str(aid), name, sub))
        return artists

    def get_discover_feed(self, genre: str = "Tümü") -> dict:
        selected = genre.strip() or "Tümü"
        if selected in _GENRE_QUERIES:
            song_q, artist_q = _GENRE_QUERIES[selected]
            songs = self.search(song_q)
            raw_artists = self.search_artists(artist_q)[:10]
            split = 6 if len(songs) > 6 else len(songs) // 2
            return {
                "genre": selected,
                "new_tracks": songs[:split],
                "trending_tracks": songs[split:] if len(songs) > split else songs,
                "artists": [(a, n, selected) for a, n in raw_artists],
            }

        explore = self._browse_music("FEmusic_explore")
        charts = self._browse_music("FEmusic_charts")
        trending: list[Track] = []
        fresh: list[Track] = []
        artists: list[tuple[str, str, str]] = []

        if explore:
            trending, fresh = self.parse_explore_tracks(explore)
        if charts:
            artists = self.parse_chart_artists(charts)[:12]

        if not trending and not fresh:
            fallback = self.search("yeni türkçe şarkılar 2026")
            split = 8 if len(fallback) > 8 else len(fallback) // 2
            fresh = fallback[:split]
            trending = fallback[split:] if len(fallback) > split else fallback

        if not artists:
            raw_artists = self.search_artists("türkçe pop sanatçıları")[:10]
            artists = [(a, n, "Popüler Sanatçı") for a, n in raw_artists]

        return {
            "genre": "Tümü",
            "new_tracks": fresh[:15],
            "trending_tracks": trending[:20],
            "artists": artists,
        }

    def get_recommendations(self, seed_video_id: str | None = None) -> list[Track]:
        tracks: list[Track] = []
        seen: set[str] = set()

        if seed_video_id:
            for t in self.get_similar(seed_video_id):
                if t.video_id not in seen:
                    seen.add(t.video_id)
                    tracks.append(t)

        if len(tracks) < 15:
            explore = self._browse_music("FEmusic_explore")
            if explore:
                trending, fresh = self.parse_explore_tracks(explore)
                for t in trending + fresh:
                    if t.video_id not in seen:
                        seen.add(t.video_id)
                        tracks.append(t)
                    if len(tracks) >= 25:
                        return tracks

        if len(tracks) < 15:
            try:
                sections = self._ytm.get_home(limit=4)
            except Exception:
                sections = []
            for sec in sections:
                for item in sec.get("contents", []):
                    t = self._parse_item(item, default_type="SONG")
                    if t and t.video_id not in seen:
                        seen.add(t.video_id)
                        tracks.append(t)
                    if len(tracks) >= 30:
                        return tracks
        return tracks

    def search_artists(self, query: str) -> list[tuple[str, str]]:
        q = query.strip()
        if not q:
            return []
        try:
            items = self._ytm.search(q, filter="artists", limit=10)
        except Exception:
            return []
        results: list[tuple[str, str]] = []
        for item in items:
            aid = item.get("browseId")
            name = item.get("artist") or item.get("title")
            if aid and name:
                results.append((str(aid), str(name)))
        return results

    def resolve_artist_by_name(self, artist_name: str) -> tuple[str, str] | None:
        results = self.search_artists(artist_name)
        return results[0] if results else None

    def get_artist_latest_tracks(
        self,
        artist_id: str,
        artist_name: str | None = None,
        max_tracks: int = 8,
    ) -> list[Track]:
        try:
            artist = self._ytm.get_artist(artist_id)
        except Exception:
            return []

        fallback_name = artist_name or artist.get("name") or "Unknown"
        tracks: list[Track] = []
        seen: set[str] = set()

        singles = (artist.get("singles") or {}).get("results") or []
        for single in singles[:2]:
            album_id = single.get("browseId")
            year = single.get("year")
            if not album_id:
                continue
            try:
                album = self._ytm.get_album(album_id)
                for item in album.get("tracks", []):
                    t = self._parse_item(
                        item,
                        default_type=str(year) if year else "SINGLE",
                    )
                    if t and t.video_id not in seen:
                        seen.add(t.video_id)
                        tracks.append(
                            Track(
                                video_id=t.video_id,
                                title=t.title,
                                artist=t.artist if t.artist != "Unknown" else fallback_name,
                                duration_seconds=t.duration_seconds,
                                source_type=t.source_type,
                                artist_id=artist_id,
                            )
                        )
                    if len(tracks) >= max_tracks:
                        return tracks
            except Exception:
                continue

        songs = (artist.get("songs") or {}).get("results") or []
        for item in songs:
            t = self._parse_item(item, default_type="SONG")
            if t and t.video_id not in seen:
                seen.add(t.video_id)
                tracks.append(
                    Track(
                        video_id=t.video_id,
                        title=t.title,
                        artist=t.artist if t.artist != "Unknown" else fallback_name,
                        duration_seconds=t.duration_seconds,
                        source_type=t.source_type,
                        artist_id=artist_id,
                    )
                )
            if len(tracks) >= max_tracks:
                break
        return tracks

    def get_artist_profile(
        self,
        artist_id: str,
        artist_name: str | None = None,
    ) -> dict[str, list[Track]]:
        try:
            artist = self._ytm.get_artist(artist_id)
        except Exception:
            return {"latest": [], "popular": [], "all": []}

        fallback_name = artist_name or artist.get("name") or "Unknown"

        latest: list[Track] = []
        latest_seen: set[str] = set()
        singles = (artist.get("singles") or {}).get("results") or []
        for single in singles[:4]:
            album_id = single.get("browseId")
            year = single.get("year")
            if not album_id:
                continue
            try:
                album = self._ytm.get_album(album_id)
                for item in album.get("tracks", []):
                    t = self._parse_item(
                        item,
                        default_type=str(year) if year else "SINGLE",
                    )
                    if t and t.video_id not in latest_seen:
                        latest_seen.add(t.video_id)
                        latest.append(
                            Track(
                                video_id=t.video_id,
                                title=t.title,
                                artist=t.artist if t.artist != "Unknown" else fallback_name,
                                duration_seconds=t.duration_seconds,
                                source_type=t.source_type,
                                artist_id=artist_id,
                            )
                        )
            except Exception:
                continue

        popular: list[Track] = []
        songs_section = artist.get("songs") or {}
        for item in songs_section.get("results") or []:
            t = self._parse_item(item, default_type="POPULAR")
            if t:
                popular.append(
                    Track(
                        video_id=t.video_id,
                        title=t.title,
                        artist=t.artist if t.artist != "Unknown" else fallback_name,
                        duration_seconds=t.duration_seconds,
                        source_type=t.source_type,
                        artist_id=artist_id,
                    )
                )

        all_tracks: list[Track] = []
        browse_id = songs_section.get("browseId")
        if browse_id:
            try:
                pl = self._ytm.get_playlist(browse_id, limit=100)
                for item in pl.get("tracks") or []:
                    t = self._parse_item(item, default_type="SONG")
                    if t:
                        all_tracks.append(
                            Track(
                                video_id=t.video_id,
                                title=t.title,
                                artist=t.artist if t.artist != "Unknown" else fallback_name,
                                duration_seconds=t.duration_seconds,
                                source_type=t.source_type,
                                artist_id=artist_id,
                            )
                        )
            except Exception:
                all_tracks = []
        if not all_tracks:
            all_tracks = list(popular)

        return {"latest": latest, "popular": popular, "all": all_tracks}

    def _get_cached_url(self, key: tuple[str, bool]) -> str | None:
        now = time.time()
        with self._cache_lock:
            cached = self._url_cache.get(key)
            if not cached:
                return None
            stream_url, cached_at = cached
            if (now - cached_at) >= _STREAM_CACHE_TTL_SECONDS:
                self._url_cache.pop(key, None)
                self._quality_cache.pop(key, None)
                return None
            self._url_cache.move_to_end(key)
            if key in self._quality_cache:
                self._quality_cache.move_to_end(key)
            return stream_url

    def _put_cached_url(
        self,
        key: tuple[str, bool],
        stream_url: str,
        quality_label: str | None = None,
    ) -> None:
        now = time.time()
        with self._cache_lock:
            self._url_cache[key] = (stream_url, now)
            self._url_cache.move_to_end(key)
            if quality_label:
                self._quality_cache[key] = quality_label
                self._quality_cache.move_to_end(key)
            else:
                self._quality_cache.pop(key, None)
            while len(self._url_cache) > _STREAM_CACHE_MAX_ENTRIES:
                evicted_key, _ = self._url_cache.popitem(last=False)
                self._quality_cache.pop(evicted_key, None)
            while len(self._quality_cache) > _STREAM_CACHE_MAX_ENTRIES:
                self._quality_cache.popitem(last=False)

    def get_track_info(self, video_id: str) -> Track | None:
        """Fetch lightweight track metadata for a validated YouTube video ID."""
        if not is_valid_video_id(video_id):
            return None
        try:
            data = self._ytm.get_song(video_id)
        except Exception:
            return None
        if not isinstance(data, dict):
            return None
        vd = data.get("videoDetails")
        if not isinstance(vd, dict):
            return None
        title = str(vd.get("title") or "").strip()
        if not title:
            return None
        artist = str(vd.get("author") or "Unknown").strip() or "Unknown"
        raw_len = vd.get("lengthSeconds")
        duration: int | None = None
        if raw_len is not None and not isinstance(raw_len, bool):
            try:
                parsed_len = int(str(raw_len))
                if parsed_len > 0:
                    duration = parsed_len
            except ValueError:
                duration = None
        return Track(
            video_id=video_id,
            title=title,
            artist=artist,
            duration_seconds=duration,
            source_type="LINK",
        )

    def get_audio_quality_label(
        self, video_id: str, low_data: bool = False
    ) -> str | None:
        """Return cached human-readable audio quality badge (e.g. 'OPUS 160k')."""
        key = (video_id, low_data)
        with self._cache_lock:
            return self._quality_cache.get(key)

    def _put_cached_loudness_db(self, video_id: str, loudness_db: float) -> None:
        if not is_valid_video_id(video_id) or isinstance(loudness_db, bool):
            return
        try:
            val = float(loudness_db)
        except (TypeError, ValueError):
            return
        if not math.isfinite(val):
            return
        now = time.time()
        with self._cache_lock:
            self._loudness_cache[video_id] = (val, now)
            self._loudness_cache.move_to_end(video_id)
            while len(self._loudness_cache) > _STREAM_CACHE_MAX_ENTRIES:
                self._loudness_cache.popitem(last=False)

    def get_audio_loudness_db(self, video_id: str) -> float | None:
        """Return cached InnerTube loudnessDb / perceptualLoudnessDb value if fresh."""
        now = time.time()
        with self._cache_lock:
            cached = self._loudness_cache.get(video_id)
            if not cached:
                return None
            val, cached_at = cached
            if (now - cached_at) >= _STREAM_CACHE_TTL_SECONDS:
                self._loudness_cache.pop(video_id, None)
                return None
            self._loudness_cache.move_to_end(video_id)
            return val

    @staticmethod
    def _extract_loudness_db(data: dict) -> float | None:
        if not isinstance(data, dict):
            return None
        player_cfg = data.get("playerConfig")
        if not isinstance(player_cfg, dict):
            return None
        audio_cfg = player_cfg.get("audioConfig")
        if not isinstance(audio_cfg, dict):
            return None
        for key in ("loudnessDb", "perceptualLoudnessDb"):
            raw = audio_cfg.get(key)
            if raw is None or isinstance(raw, bool):
                continue
            try:
                val = float(raw)
            except (TypeError, ValueError):
                continue
            if math.isfinite(val):
                return val
        return None

    def _ordered_innertube_clients(self) -> list[dict]:
        with self._client_lock:
            winner = self._last_winning_client
        if not winner:
            return list(_INNERTUBE_CLIENTS)
        preferred = [c for c in _INNERTUBE_CLIENTS if c["key"] == winner]
        rest = [c for c in _INNERTUBE_CLIENTS if c["key"] != winner]
        return preferred + rest

    @staticmethod
    def _select_innertube_audio_format(
        data: dict, low_data: bool
    ) -> tuple[str, str | None] | None:
        playability = data.get("playabilityStatus")
        if isinstance(playability, dict):
            status = str(playability.get("status") or "").upper()
            if status and status != "OK":
                return None
        streaming = data.get("streamingData")
        if not isinstance(streaming, dict):
            return None
        candidates: list[tuple[int, int, int, int, int, str, str | None]] = []
        for pool_name in ("adaptiveFormats", "formats"):
            raw_list = streaming.get(pool_name)
            if not isinstance(raw_list, list):
                continue
            for fmt in raw_list:
                if not isinstance(fmt, dict):
                    continue
                mime = str(fmt.get("mimeType") or "").lower()
                if not mime.startswith("audio/"):
                    continue
                raw_url = fmt.get("url")
                if not is_allowed_stream_url(raw_url):
                    continue
                raw_itag = fmt.get("itag")
                try:
                    itag = int(raw_itag) if raw_itag is not None else None
                except (TypeError, ValueError):
                    itag = None
                bitrate = fmt.get("averageBitrate") or fmt.get("bitrate") or 0
                try:
                    br = int(bitrate)
                except (TypeError, ValueError):
                    br = 0
                if br <= 0 and itag in _ITAG_NOMINAL_BITRATE_BPS:
                    br = _ITAG_NOMINAL_BITRATE_BPS[itag]
                raw_sr = fmt.get("audioSampleRate") or 0
                try:
                    sr = int(raw_sr)
                except (TypeError, ValueError):
                    sr = 0

                is_opus = "opus" in mime or "audio/webm" in mime
                is_aac = "mp4a" in mime or "aac" in mime or "audio/mp4" in mime
                # Codec efficiency rank: Opus > AAC/mp4a > others
                codec_rank = 2 if is_opus else (1 if is_aac else 0)
                sample_rank = 2 if sr >= 48_000 else (1 if sr >= 44_100 else 0)
                non_tiny = 1 if br >= 64_000 else 0
                # Weight codec quality so Opus beats AAC at similar bitrate,
                # while substantially higher AAC (e.g. 256k itag 141) still wins.
                weight = 1.15 if codec_rank == 2 else (1.0 if codec_rank == 1 else 0.85)
                effective_br = int(br * weight)
                label = _format_audio_quality_label(mime, bitrate_bps=br, itag=itag)
                candidates.append(
                    (non_tiny, effective_br, codec_rank, sample_rank, br, raw_url.strip(), label)
                )
        if not candidates:
            return None
        if low_data:
            # Prefer economical streams in 48–96 kbps range; fall back to lowest positive bitrate.
            candidates.sort(
                key=lambda item: (
                    0 if 48_000 <= item[4] <= 96_000 else 1,
                    item[4] if item[4] > 0 else 10**9,
                    -item[2],
                    -item[3],
                )
            )
        else:
            candidates.sort(
                key=lambda item: (item[0], item[1], item[2], item[3], item[4]),
                reverse=True,
            )
        best = candidates[0]
        return best[5], best[6]

    @classmethod
    def _select_innertube_audio_url(cls, data: dict, low_data: bool) -> str | None:
        selected = cls._select_innertube_audio_format(data, low_data=low_data)
        return selected[0] if selected is not None else None

    def _resolve_via_innertube(
        self, video_id: str, low_data: bool = False
    ) -> tuple[str, str | None] | None:
        for client in self._ordered_innertube_clients():
            payload = {
                "context": {
                    "client": {
                        "clientName": client["clientName"],
                        "clientVersion": client["clientVersion"],
                        "hl": "en",
                        "gl": "US",
                        **client["extraContext"],
                    }
                },
                "videoId": video_id,
                "contentCheckOk": True,
                "racyCheckOk": True,
            }
            headers = {
                "Content-Type": "application/json",
                "Origin": client["origin"],
                "Referer": f"{client['origin']}/",
                "User-Agent": client["userAgent"],
                "X-YouTube-Client-Name": client["clientId"],
                "X-YouTube-Client-Version": client["clientVersion"],
            }
            try:
                resp = self._http.post(
                    client["endpoint"],
                    json=payload,
                    headers=headers,
                    timeout=_INNERTUBE_TIMEOUT_SECONDS,
                )
                if resp.status_code != 200:
                    continue
                data = resp.json()
                if not isinstance(data, dict):
                    continue
                selected = self._select_innertube_audio_format(data, low_data=low_data)
                if selected:
                    loudness_db = self._extract_loudness_db(data)
                    if loudness_db is not None:
                        self._put_cached_loudness_db(video_id, loudness_db)
                    with self._client_lock:
                        self._last_winning_client = client["key"]
                    return selected
            except Exception:
                continue
        return None

    def _get_yt_dlp(self, low_data: bool) -> yt_dlp.YoutubeDL:
        with self._ydl_lock:
            ydl = self._ydl_instances.get(low_data)
            if ydl is None:
                fmt = (
                    "worstaudio[abr>=48]/bestaudio[abr<=96]/bestaudio"
                    if low_data
                    else "bestaudio[acodec=opus]/bestaudio[ext=webm]/bestaudio[ext=m4a]/bestaudio/best"
                )
                ydl_opts = {
                    "format": fmt,
                    "quiet": True,
                    "no_warnings": True,
                    "noplaylist": True,
                    "skip_download": True,
                    "extract_flat": False,
                    "socket_timeout": 8,
                    "retries": 1,
                    "fragment_retries": 1,
                    "cachedir": False,
                }
                ydl = yt_dlp.YoutubeDL(ydl_opts)
                self._ydl_instances[low_data] = ydl
            return ydl

    def _resolve_via_yt_dlp(
        self, video_id: str, low_data: bool = False
    ) -> tuple[str, str | None]:
        url = f"https://www.youtube.com/watch?v={video_id}"
        ydl = self._get_yt_dlp(low_data)
        try:
            with self._ydl_lock:
                info = ydl.extract_info(url, download=False)
        except Exception:
            raise RuntimeError(f"Ses akışı çözülemedi ({video_id}).") from None
        stream_url = info.get("url") if isinstance(info, dict) else None
        if not stream_url or not is_allowed_stream_url(stream_url):
            raise RuntimeError(f"Geçerli ses akışı bulunamadı ({video_id}).")
        acodec = str(info.get("acodec") or info.get("ext") or "") if isinstance(info, dict) else ""
        abr_raw = (info.get("abr") or info.get("tbr")) if isinstance(info, dict) else None
        try:
            abr = float(abr_raw) if abr_raw is not None else None
        except (TypeError, ValueError):
            abr = None
        itag_raw = info.get("format_id") if isinstance(info, dict) else None
        try:
            itag = int(str(itag_raw)) if itag_raw is not None else None
        except (TypeError, ValueError):
            itag = None
        quality_label = _format_audio_quality_label(acodec, abr_kbps=abr, itag=itag)
        return stream_url.strip(), quality_label

    def resolve_audio_url(self, video_id: str, low_data: bool = False) -> str:
        if not is_valid_video_id(video_id):
            raise ValueError("Geçersiz video kimliği.")
        key = (video_id, low_data)
        cached = self._get_cached_url(key)
        if cached:
            return cached

        with self._cache_lock:
            cached_entry = self._url_cache.get(key)
            if cached_entry and (time.time() - cached_entry[1]) < _STREAM_CACHE_TTL_SECONDS:
                self._url_cache.move_to_end(key)
                return cached_entry[0]
            event = self._inflight.get(key)
            is_owner = event is None
            if is_owner:
                event = threading.Event()
                self._inflight[key] = event

        if not is_owner:
            event.wait(timeout=30.0)
            with self._cache_lock:
                res_url, res_exc = self._inflight_results.get(key, (None, None))
            if res_url:
                return res_url
            if res_exc is not None:
                raise res_exc
            cached_after = self._get_cached_url(key)
            if cached_after:
                return cached_after
            raise RuntimeError(f"Ses akışı zaman aşımına uğradı ({video_id}).")

        stream_url: str | None = None
        quality_label: str | None = None
        err: Exception | None = None
        try:
            resolved_it = self._resolve_via_innertube(video_id, low_data=low_data)
            if isinstance(resolved_it, tuple):
                stream_url, quality_label = resolved_it
            elif isinstance(resolved_it, str):
                stream_url = resolved_it
            if stream_url and not is_allowed_stream_url(stream_url):
                stream_url = None
                quality_label = None
            if not stream_url:
                resolved_ydl = self._resolve_via_yt_dlp(video_id, low_data=low_data)
                if isinstance(resolved_ydl, tuple):
                    stream_url, quality_label = resolved_ydl
                else:
                    stream_url = resolved_ydl
            if not stream_url or not is_allowed_stream_url(stream_url):
                raise RuntimeError(f"Geçerli ses akışı bulunamadı ({video_id}).")
            self._put_cached_url(key, stream_url, quality_label=quality_label)
            return stream_url
        except Exception as exc:
            err = RuntimeError(sanitize_error_message(exc)) if not isinstance(exc, ValueError) else exc
            raise err from None
        finally:
            with self._cache_lock:
                self._inflight_results[key] = (stream_url, err)
                self._inflight.pop(key, None)
                event.set()
                if len(self._inflight_results) > _STREAM_CACHE_MAX_ENTRIES:
                    oldest_key = next(iter(self._inflight_results))
                    if oldest_key != key:
                        self._inflight_results.pop(oldest_key, None)

    def resolve_audio_stream(
        self, video_id: str, low_data: bool = False
    ) -> tuple[str, str | None]:
        """Resolve an allowed HTTPS stream URL along with its quality badge label."""
        url = self.resolve_audio_url(video_id, low_data=low_data)
        return url, self.get_audio_quality_label(video_id, low_data=low_data)

    def prefetch_audio_url(self, video_id: str, low_data: bool = False) -> None:
        """Warm the in-memory stream URL cache in a background daemon thread (skipped in low_data mode)."""
        if low_data:
            return
        if not is_valid_video_id(video_id):
            return
        key = (video_id, low_data)
        if self._get_cached_url(key) is not None:
            return
        with self._cache_lock:
            if key in self._inflight:
                return

        def worker() -> None:
            try:
                self.resolve_audio_url(video_id, low_data=low_data)
            except Exception:
                return

        threading.Thread(target=worker, daemon=True).start()

    def get_google_sync_status(
        self, service: GoogleSyncService | None = None
    ) -> GoogleSyncStatus:
        return get_google_sync_status(service=service)

    def connect_google_sync(
        self,
        *,
        client_id: str,
        client_secret: str | None = None,
        passphrase: str | None = None,
        service: GoogleSyncService | None = None,
    ) -> GoogleSyncStatus:
        return connect_google_sync(
            client_id=client_id,
            client_secret=client_secret,
            passphrase=passphrase,
            service=service,
        )

    def sync_with_google(
        self,
        store: LocalStore,
        service: GoogleSyncService | None = None,
    ) -> GoogleSyncResult:
        return sync_with_google(store, service=service)

    def disconnect_google_sync(
        self, service: GoogleSyncService | None = None
    ) -> None:
        disconnect_google_sync(service=service)


def find_ffplay() -> str | None:
    local = _app_base_dir() / "ffplay.exe"
    if local.exists():
        return str(local)
    return shutil.which("ffplay")


class AudioPlayerProcess:
    """Lightweight ffplay subprocess wrapper with pause/resume/seek tracking."""

    def __init__(
        self,
        on_complete: Callable[[], None] | None = None,
        cache_dir: str | Path | None = None,
    ) -> None:
        self._proc: subprocess.Popen | None = None
        self._on_complete = on_complete
        self._cache_dir: Path | None = Path(cache_dir) if cache_dir is not None else None
        self._url: str | None = None
        self._local_path: str | None = None
        self._local_allowed_dir: Path | None = None
        self._user_agent: str | None = None
        self._volume_filter: str | None = None
        self._start_offset: float = 0.0
        self._started_at: float = 0.0
        self._paused: bool = False
        self._playing: bool = False
        self._lock = threading.Lock()
        self._generation: int = 0

    @property
    def is_playing(self) -> bool:
        with self._lock:
            return self._playing and not self._paused

    @property
    def is_paused(self) -> bool:
        with self._lock:
            return self._paused

    @property
    def position_seconds(self) -> int:
        with self._lock:
            if not self._playing:
                return 0
            if self._paused:
                return int(self._start_offset)
            return max(0, int(self._start_offset + (time.monotonic() - self._started_at)))

    @staticmethod
    def _validate_volume_filter(volume_filter: str | None) -> str | None:
        if volume_filter is None:
            return None
        if not isinstance(volume_filter, str) or _has_control_chars(volume_filter):
            raise ValueError("Geçersiz ses filtresi.")
        cleaned = volume_filter.strip()
        if not cleaned:
            return None
        if not _LOUDNESS_FILTER_RE.fullmatch(cleaned):
            raise ValueError("Geçersiz ses filtresi.")
        return cleaned

    def play_local_file(
        self,
        path: str | Path,
        *,
        allowed_dir: str | Path | None = None,
        start_seconds: float = 0.0,
        volume_filter: str | None = None,
    ) -> None:
        root_dir = allowed_dir if allowed_dir is not None else self._cache_dir
        if root_dir is None:
            raise ValueError("Önbellek dizini tanımlı değil.")
        resolved_path = _is_confined_regular_file(
            path,
            root_dir,
            allowed_exts=_AUDIO_CACHE_ALLOWED_EXTS,
            must_exist=True,
        )
        safe_af = self._validate_volume_filter(volume_filter)
        ffplay = find_ffplay()
        if not ffplay:
            raise RuntimeError("ffplay.exe not found in app folder or PATH")

        resolved_root = Path(os.path.realpath(os.fspath(root_dir)))
        with self._lock:
            self._stop_proc_locked()
            self._generation += 1
            gen = self._generation
            self._url = None
            self._local_path = str(resolved_path)
            self._local_allowed_dir = resolved_root
            self._user_agent = None
            self._volume_filter = safe_af
            self._start_offset = max(0.0, start_seconds)
            self._started_at = time.monotonic()
            self._paused = False
            self._playing = True

            cmd = [
                ffplay,
                "-nodisp",
                "-autoexit",
                "-vn",
                "-sn",
                "-dn",
                "-threads",
                "1",
                "-loglevel",
                "quiet",
                "-protocol_whitelist",
                "file",
            ]
            if safe_af:
                cmd.extend(["-af", safe_af])
            if self._start_offset > 0.0:
                cmd.extend(["-ss", f"{self._start_offset:.1f}"])
            cmd.extend(["-i", str(resolved_path)])
            creationflags = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0
            self._proc = subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                creationflags=creationflags,
            )
            proc = self._proc

        threading.Thread(
            target=self._watch_proc,
            args=(proc, gen),
            daemon=True,
        ).start()

    def play_url(
        self,
        url: str,
        start_seconds: float = 0.0,
        user_agent: str | None = None,
        volume_filter: str | None = None,
    ) -> None:
        if not isinstance(url, str) or _has_control_chars(url):
            raise ValueError("Geçersiz ses akışı adresi.")
        clean_url = url.strip()
        if not clean_url or clean_url.startswith("-") or not is_allowed_stream_url(clean_url):
            raise ValueError("Yalnızca güvenilir HTTPS ses akışları oynatılabilir.")

        safe_af = self._validate_volume_filter(volume_filter)

        safe_ua: str | None = None
        if user_agent is not None:
            if not isinstance(user_agent, str) or _has_control_chars(user_agent):
                raise ValueError("Geçersiz user-agent başlığı.")
            stripped_ua = user_agent.strip()
            if stripped_ua.startswith("-"):
                raise ValueError("Geçersiz user-agent başlığı.")
            safe_ua = stripped_ua or None
        else:
            derived_ua = user_agent_for_stream_url(clean_url)
            if (
                derived_ua
                and not _has_control_chars(derived_ua)
                and not derived_ua.strip().startswith("-")
            ):
                safe_ua = derived_ua.strip() or None

        ffplay = find_ffplay()
        if not ffplay:
            raise RuntimeError("ffplay.exe not found in app folder or PATH")

        with self._lock:
            self._stop_proc_locked()
            self._generation += 1
            gen = self._generation
            self._url = clean_url
            self._local_path = None
            self._local_allowed_dir = None
            self._user_agent = safe_ua
            self._volume_filter = safe_af
            self._start_offset = max(0.0, start_seconds)
            self._started_at = time.monotonic()
            self._paused = False
            self._playing = True

            cmd = [
                ffplay,
                "-nodisp",
                "-autoexit",
                "-vn",
                "-sn",
                "-dn",
                "-threads",
                "1",
                "-loglevel",
                "quiet",
                "-probesize",
                "131072",
                "-analyzeduration",
                "500000",
                "-reconnect",
                "1",
                "-reconnect_streamed",
                "1",
                "-reconnect_delay_max",
                "2",
                "-protocol_whitelist",
                "file,http,https,tcp,tls,crypto",
            ]
            if safe_ua:
                cmd.extend(["-user_agent", safe_ua])
            if safe_af:
                cmd.extend(["-af", safe_af])
            if self._start_offset > 0.0:
                cmd.extend(["-ss", f"{self._start_offset:.1f}"])
            cmd.extend(["-i", clean_url])
            creationflags = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0
            self._proc = subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                creationflags=creationflags,
            )
            proc = self._proc

        threading.Thread(
            target=self._watch_proc,
            args=(proc, gen),
            daemon=True,
        ).start()

    def _watch_proc(self, proc: subprocess.Popen, gen: int) -> None:
        proc.wait()
        should_notify = False
        with self._lock:
            if gen == self._generation and not self._paused and self._playing:
                self._playing = False
                should_notify = True
        if should_notify and self._on_complete:
            self._on_complete()

    def toggle_pause(self) -> bool:
        with self._lock:
            if (not self._url and not self._local_path) or (not self._playing and not self._paused):
                return False
            if not self._paused:
                self._start_offset += time.monotonic() - self._started_at
                self._paused = True
                self._stop_proc_locked()
                return False
            url = self._url
            local_path = self._local_path
            local_root = self._local_allowed_dir
            offset = self._start_offset
            ua = self._user_agent
            af = self._volume_filter
        if local_path:
            self.play_local_file(
                local_path,
                allowed_dir=local_root,
                start_seconds=offset,
                volume_filter=af,
            )
        elif url:
            self.play_url(url, start_seconds=offset, user_agent=ua, volume_filter=af)
        return True

    def set_volume_filter(self, volume_filter: str | None) -> None:
        safe_af = self._validate_volume_filter(volume_filter)
        with self._lock:
            if safe_af == self._volume_filter:
                return
            self._volume_filter = safe_af
            has_source = bool(self._url or self._local_path)
            should_restart = self._playing and not self._paused and has_source
            url = self._url
            local_path = self._local_path
            local_root = self._local_allowed_dir
            ua = self._user_agent
            offset = (
                max(0.0, self._start_offset + (time.monotonic() - self._started_at))
                if should_restart
                else 0.0
            )
        if should_restart:
            if local_path:
                self.play_local_file(
                    local_path,
                    allowed_dir=local_root,
                    start_seconds=offset,
                    volume_filter=safe_af,
                )
            elif url:
                self.play_url(url, start_seconds=offset, user_agent=ua, volume_filter=safe_af)

    def seek(self, seconds: float) -> None:
        with self._lock:
            url = self._url
            local_path = self._local_path
            local_root = self._local_allowed_dir
            ua = self._user_agent
            af = self._volume_filter
        if local_path:
            self.play_local_file(
                local_path,
                allowed_dir=local_root,
                start_seconds=max(0.0, seconds),
                volume_filter=af,
            )
        elif url:
            self.play_url(url, start_seconds=max(0.0, seconds), user_agent=ua, volume_filter=af)

    def stop(self) -> None:
        with self._lock:
            self._generation += 1
            self._playing = False
            self._paused = False
            self._start_offset = 0.0
            self._local_path = None
            self._local_allowed_dir = None
            self._stop_proc_locked()

    def _stop_proc_locked(self) -> None:
        proc = self._proc
        self._proc = None
        if proc is None:
            return
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    pass
        else:
            try:
                proc.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                pass


def get_local_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
    except OSError:
        try:
            return socket.gethostbyname(socket.gethostname())
        except OSError:
            return "127.0.0.1"


class LanSyncServer:
    """Lightweight local-network HTTP server for phone <-> PC library sync."""

    @staticmethod
    def _generate_pin() -> str:
        return f"{secrets.randbelow(900000) + 100000}"

    def __init__(
        self,
        store: LocalStore,
        on_synced: Callable[[], None] | None = None,
        port: int = 8765,
    ) -> None:
        self.store = store
        self.on_synced = on_synced
        self.pin = self._generate_pin()
        self.port = port
        self._server: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self._auth_lock = threading.Lock()
        self._failed_attempts: int = 0
        self._lockout_until: float = 0.0
        self._req_sem = threading.Semaphore(_LAN_MAX_CONCURRENT)

    @property
    def is_running(self) -> bool:
        return self._server is not None

    def start_lan_server(self) -> None:
        self.start()

    def stop_lan_server(self) -> None:
        self.stop()

    def _rotate_pin_locked(self) -> str:
        self.pin = self._generate_pin()
        return self.pin

    def start(self) -> None:
        if self._server is not None:
            return
        lan = self
        store = self.store
        on_synced = self.on_synced

        class SyncHandler(BaseHTTPRequestHandler):
            timeout = _LAN_SOCKET_TIMEOUT

            def log_message(self, format: str, *args) -> None:
                return

            def _send_bytes(
                self,
                status: int,
                body: bytes = b"",
                content_type: str = "application/json; charset=utf-8",
                extra_headers: dict[str, str] | None = None,
            ) -> None:
                self.send_response(status)
                self.send_header("X-Content-Type-Options", "nosniff")
                self.send_header("Cache-Control", "no-store")
                if extra_headers:
                    for hk, hv in extra_headers.items():
                        self.send_header(hk, hv)
                if body:
                    self.send_header("Content-Type", content_type)
                    self.send_header("Content-Length", str(len(body)))
                else:
                    self.send_header("Content-Length", "0")
                self.end_headers()
                if body:
                    self.wfile.write(body)

            def do_GET(self) -> None:
                if not lan._req_sem.acquire(blocking=False):
                    self._send_bytes(503, b'{"error":"busy"}')
                    return
                try:
                    if self.path == "/ping":
                        body = json.dumps({"ok": True}).encode("utf-8")
                        self._send_bytes(200, body, content_type="application/json")
                        return
                    self._send_bytes(404)
                finally:
                    lan._req_sem.release()

            def do_POST(self) -> None:
                if not lan._req_sem.acquire(blocking=False):
                    self._send_bytes(503, b'{"error":"busy"}')
                    return
                try:
                    if self.path != "/sync":
                        self._send_bytes(404)
                        return

                    now = time.monotonic()
                    with lan._auth_lock:
                        if now < lan._lockout_until:
                            retry_after = max(1, int(lan._lockout_until - now))
                            self._send_bytes(
                                429,
                                b'{"error":"too_many_attempts"}',
                                extra_headers={"Retry-After": str(retry_after)},
                            )
                            return
                        current_pin = lan.pin

                    provided = (self.headers.get("X-Sync-Pin") or "").strip()
                    if not provided or not hmac.compare_digest(provided, current_pin):
                        with lan._auth_lock:
                            lan._failed_attempts += 1
                            if lan._failed_attempts >= _LAN_MAX_PIN_ATTEMPTS:
                                lan._failed_attempts = 0
                                lan._lockout_until = time.monotonic() + _LAN_LOCKOUT_SECONDS
                                lan._rotate_pin_locked()
                                self._send_bytes(
                                    429,
                                    b'{"error":"too_many_attempts"}',
                                    extra_headers={"Retry-After": str(int(_LAN_LOCKOUT_SECONDS))},
                                )
                                return
                        self._send_bytes(403, b'{"error":"invalid_pin"}')
                        return

                    with lan._auth_lock:
                        lan._failed_attempts = 0

                    raw_cl = self.headers.get("Content-Length")
                    try:
                        length = int(raw_cl) if raw_cl is not None else 0
                    except ValueError:
                        self._send_bytes(400, b'{"error":"invalid_content_length"}')
                        return
                    if length < 0:
                        self._send_bytes(400, b'{"error":"invalid_content_length"}')
                        return
                    if length > _MAX_LAN_BODY_BYTES:
                        self._send_bytes(413, b'{"error":"payload_too_large"}')
                        return
                    raw = self.rfile.read(length) if length > 0 else b"{}"
                    payload = json.loads(raw.decode("utf-8"))
                    if not isinstance(payload, dict):
                        raise ValueError("Invalid JSON object")
                    store.merge_sync_snapshot(payload)
                    merged = json.dumps(store.export_sync_snapshot()).encode("utf-8")
                    if on_synced:
                        on_synced()
                    self._send_bytes(200, merged)
                except Exception:
                    self._send_bytes(400, b'{"error":"bad_request"}')
                finally:
                    lan._req_sem.release()

        try:
            self._server = ThreadingHTTPServer(("0.0.0.0", self.port), SyncHandler)
        except OSError:
            self._server = ThreadingHTTPServer(("0.0.0.0", 0), SyncHandler)
        self._server.daemon_threads = True
        self._server.timeout = _LAN_SOCKET_TIMEOUT
        self.port = int(self._server.server_address[1])
        self._thread = threading.Thread(
            target=self._server.serve_forever, daemon=True
        )
        self._thread.start()

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None
            self._thread = None


_DEFAULT_SECRETS_VAULT: SecureVault | None = None
_SECRETS_VAULT_LOCK = threading.Lock()


def _get_secrets_vault(vault: SecureVault | None = None) -> SecureVault:
    global _DEFAULT_SECRETS_VAULT
    if vault is not None:
        return vault
    with _SECRETS_VAULT_LOCK:
        if _DEFAULT_SECRETS_VAULT is None:
            if os.name == "nt":
                data_dir = _app_base_dir() / "data"
                data_dir.mkdir(parents=True, exist_ok=True)
                _DEFAULT_SECRETS_VAULT = DpapiSecureVault(
                    vault_path=data_dir / "app_secrets.dpapi"
                )
            else:
                _DEFAULT_SECRETS_VAULT = InMemorySecureVault()
        return _DEFAULT_SECRETS_VAULT


def save_github_token(
    token: str,
    store: LocalStore | None = None,
    vault: SecureVault | None = None,
) -> None:
    tok = token.strip()
    if not tok:
        raise ValueError("GitHub Token boş olamaz")
    v = _get_secrets_vault(vault)
    v.write(_K_GITHUB_TOKEN, tok)
    if store is not None:
        store.delete_pref(_K_GITHUB_TOKEN)


def get_github_token(
    store: LocalStore | None = None,
    vault: SecureVault | None = None,
) -> str | None:
    v = _get_secrets_vault(vault)
    tok = v.read(_K_GITHUB_TOKEN)
    if tok:
        if store is not None and store.get_pref(_K_GITHUB_TOKEN) is not None:
            store.delete_pref(_K_GITHUB_TOKEN)
        return tok
    if store is not None:
        legacy = store.get_pref(_K_GITHUB_TOKEN)
        if legacy and legacy.strip():
            clean = legacy.strip()
            v.write(_K_GITHUB_TOKEN, clean)
            store.delete_pref(_K_GITHUB_TOKEN)
            return clean
        if legacy is not None:
            store.delete_pref(_K_GITHUB_TOKEN)
    return None


def has_github_token(
    store: LocalStore | None = None,
    vault: SecureVault | None = None,
) -> bool:
    return bool(get_github_token(store=store, vault=vault))


def _validate_gist_id(gist_id: object) -> str | None:
    if not isinstance(gist_id, str):
        return None
    cleaned = gist_id.strip()
    if not cleaned or not _GIST_ID_RE.match(cleaned):
        return None
    return cleaned


def sync_with_github_gist(
    store: LocalStore,
    token: str,
    vault: SecureVault | None = None,
) -> str:
    """Bidirectional cross-network sync using a private GitHub Gist."""
    tok = token.strip()
    if not tok:
        raise ValueError("GitHub Token boş olamaz")

    save_github_token(tok, store=store, vault=vault)
    raw_gist_id = store.get_pref("github_gist_id")
    gist_id = _validate_gist_id(raw_gist_id)
    if raw_gist_id and not gist_id:
        store.delete_pref("github_gist_id")

    sync_file = "ytm_terminal_sync.json"
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {tok}",
        "User-Agent": "YTM-Terminal-App",
    }

    if not gist_id:
        r = requests.get(
            "https://api.github.com/gists?per_page=30",
            headers=headers,
            timeout=15,
        )
        if r.status_code in (401, 403):
            raise RuntimeError("GitHub Token geçersiz veya 'gist' yetkisi eksik")
        if r.ok:
            if len(r.text.encode("utf-8")) > _MAX_GIST_BYTES:
                raise RuntimeError("GitHub yanıtı boyut sınırını aşıyor.")
            gists_data = r.json()
            if isinstance(gists_data, list):
                for g in gists_data:
                    if isinstance(g, dict) and isinstance(g.get("files"), dict) and sync_file in g["files"]:
                        cand = _validate_gist_id(g.get("id"))
                        if cand:
                            gist_id = cand
                            break

    if gist_id:
        r = requests.get(
            f"https://api.github.com/gists/{gist_id}",
            headers=headers,
            timeout=15,
        )
        if r.status_code in (401, 403):
            raise RuntimeError("GitHub Token geçersiz veya 'gist' yetkisi eksik")
        if r.ok:
            if len(r.text.encode("utf-8")) > _MAX_GIST_BYTES:
                raise RuntimeError("GitHub Gist yanıtı boyut sınırını aşıyor.")
            gist_obj = r.json()
            if isinstance(gist_obj, dict):
                files = gist_obj.get("files")
                if isinstance(files, dict):
                    entry = files.get(sync_file)
                    if isinstance(entry, dict):
                        content = entry.get("content")
                        if isinstance(content, str) and content:
                            if len(content.encode("utf-8")) > _MAX_GIST_BYTES:
                                raise RuntimeError("GitHub Gist içeriği boyut sınırını aşıyor.")
                            remote = json.loads(content)
                            if isinstance(remote, dict):
                                store.merge_sync_snapshot(remote)
        else:
            gist_id = None

    merged = store.export_sync_snapshot()
    payload = {
        "description": "YTM Terminal Sync (Private)",
        "public": False,
        "files": {
            sync_file: {
                "content": json.dumps(merged, ensure_ascii=False, indent=2),
            }
        },
    }
    if gist_id:
        r = requests.patch(
            f"https://api.github.com/gists/{gist_id}",
            headers=headers,
            json=payload,
            timeout=15,
        )
    else:
        r = requests.post(
            "https://api.github.com/gists",
            headers=headers,
            json=payload,
            timeout=15,
        )
    if not r.ok:
        raise RuntimeError(f"GitHub hatası ({r.status_code})")
    resp_obj = r.json()
    if isinstance(resp_obj, dict):
        new_id = _validate_gist_id(resp_obj.get("id"))
        if new_id:
            store.set_pref("github_gist_id", new_id)
    return "Bulut senkronizasyonu tamamlandı"


def _merge_sync_payload(local: dict, remote: dict) -> dict:
    """Deterministically merge two sync snapshots without duplicating items."""
    favorites: list[dict] = []
    seen_favs: set[str] = set()
    for src in (local, remote):
        for item in (src or {}).get("favorites") or []:
            if not isinstance(item, dict):
                continue
            vid = item.get("videoId")
            title = item.get("title")
            artist = item.get("artist")
            if not vid or not title or not artist or vid in seen_favs:
                continue
            seen_favs.add(str(vid))
            favorites.append(
                {
                    "videoId": str(vid),
                    "title": str(title),
                    "artist": str(artist),
                    "durationSeconds": item.get("durationSeconds"),
                    "sourceType": item.get("sourceType") or "SONG",
                }
            )

    followed_artists: list[dict] = []
    seen_artist_ids: set[str] = set()
    seen_artist_names: set[str] = set()
    for src in (local, remote):
        for art in (src or {}).get("followedArtists") or []:
            if not isinstance(art, dict):
                continue
            aid = str(art.get("artistId") or "").strip()
            name = str(art.get("name") or "").strip()
            norm_name = name.lower()
            if not aid or not name:
                continue
            if aid in seen_artist_ids or norm_name in seen_artist_names:
                continue
            seen_artist_ids.add(aid)
            seen_artist_names.add(norm_name)
            followed_artists.append({"artistId": aid, "name": name})

    playlists_by_key: dict[str, dict] = {}
    playlist_track_ids: dict[str, set[str]] = {}
    for src in (local, remote):
        for pl in (src or {}).get("playlists") or []:
            if not isinstance(pl, dict):
                continue
            pl_name = str(pl.get("name") or "").strip()
            if not pl_name:
                continue
            key = pl_name.lower()
            if key not in playlists_by_key:
                playlists_by_key[key] = {"name": pl_name, "tracks": []}
                playlist_track_ids[key] = set()
            for t in pl.get("tracks") or []:
                if not isinstance(t, dict):
                    continue
                vid = t.get("videoId")
                title = t.get("title")
                artist = t.get("artist")
                if not vid or not title or not artist:
                    continue
                vid_s = str(vid)
                if vid_s in playlist_track_ids[key]:
                    continue
                playlist_track_ids[key].add(vid_s)
                playlists_by_key[key]["tracks"].append(
                    {
                        "videoId": vid_s,
                        "title": str(title),
                        "artist": str(artist),
                        "durationSeconds": t.get("durationSeconds"),
                        "sourceType": t.get("sourceType") or "SONG",
                    }
                )

    blocked_map: dict[str, dict] = {}
    for src in (local, remote):
        for b in (src or {}).get("blockedArtists") or []:
            if not isinstance(b, dict):
                continue
            bname = str(b.get("name") or "").strip()
            if not bname:
                continue
            baid = str(b.get("artistId") or "").strip() or None
            bkey = str(b.get("artistKey") or "").strip() or LocalStore._blocked_key(baid, bname)
            blocked_map[bkey] = {
                "artistKey": bkey,
                **({"artistId": baid} if baid else {}),
                "name": bname,
            }

    return {
        "favorites": favorites,
        "followedArtists": followed_artists,
        "blockedArtists": list(blocked_map.values()),
        "playlists": list(playlists_by_key.values()),
    }


_DEFAULT_GOOGLE_SYNC_SERVICE: GoogleSyncService | None = None
_GOOGLE_SYNC_LOCK = threading.Lock()


def _get_google_sync_service(
    service: GoogleSyncService | None = None,
) -> GoogleSyncService:
    global _DEFAULT_GOOGLE_SYNC_SERVICE
    if service is not None:
        return service
    with _GOOGLE_SYNC_LOCK:
        if _DEFAULT_GOOGLE_SYNC_SERVICE is None:
            _DEFAULT_GOOGLE_SYNC_SERVICE = GoogleSyncService()
        return _DEFAULT_GOOGLE_SYNC_SERVICE


def get_google_sync_status(
    service: GoogleSyncService | None = None,
) -> GoogleSyncStatus:
    """Return current Google Account sync connection status from encrypted DPAPI vault."""
    return _get_google_sync_service(service).get_status()


def connect_google_sync(
    *,
    client_id: str,
    client_secret: str | None = None,
    passphrase: str | None = None,
    service: GoogleSyncService | None = None,
) -> GoogleSyncStatus:
    """Authenticate with Google OAuth 2.0 + PKCE (drive.appdata scope ONLY)."""
    return _get_google_sync_service(service).connect_with_google(
        client_id=client_id,
        client_secret=client_secret,
        passphrase=passphrase,
    )


def sync_with_google(
    store: LocalStore,
    service: GoogleSyncService | None = None,
) -> GoogleSyncResult:
    """Bidirectionally merge local library with Google Drive hidden appDataFolder."""
    svc = _get_google_sync_service(service)
    local_snapshot = store.export_sync_snapshot()
    result = svc.sync_payload(local_snapshot, merge_fn=_merge_sync_payload)
    store.merge_sync_snapshot(result.merged_payload)
    return result


def disconnect_google_sync(
    service: GoogleSyncService | None = None,
) -> None:
    """Revoke Google OAuth token remotely and wipe encrypted local DPAPI vault."""
    _get_google_sync_service(service).disconnect_and_revoke()


def _normalize_github_repo(repo: str) -> str:
    cleaned = repo.strip().rstrip("/")
    for prefix in ("https://github.com/", "http://github.com/", "github.com/"):
        if cleaned.lower().startswith(prefix):
            cleaned = cleaned[len(prefix):]
            break
    if cleaned.endswith(".git"):
        cleaned = cleaned[:-4]
    if not _GITHUB_REPO_RE.match(cleaned):
        raise ValueError("Geçerli bir GitHub deposu girin (örn: kullanici/depo)")
    owner, name = cleaned.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise ValueError("Geçerli bir GitHub deposu girin (örn: kullanici/depo)")
    return f"{owner}/{name}"


def _validate_update_url(url: str) -> str:
    cleaned = url.strip()
    parsed = urllib.parse.urlparse(cleaned)
    if parsed.scheme.lower() != "https" or not parsed.hostname:
        raise ValueError("Güncelleme indirme bağlantısı HTTPS ve güvenilir GitHub alanı olmalıdır.")
    if parsed.username is not None or parsed.password is not None:
        raise ValueError("Güncelleme bağlantısında kullanıcı bilgisi (userinfo) kullanılamaz.")
    if parsed.hostname.lower() not in _GITHUB_UPDATE_HOSTS:
        raise ValueError(f"Güvenilmeyen güncelleme sunucusu: {parsed.hostname}")
    return cleaned


def _get_with_github_redirects(
    url: str,
    *,
    stream: bool = False,
    timeout: int = 30,
    headers: dict[str, str] | None = None,
) -> requests.Response:
    current = _validate_update_url(url)
    for _ in range(_MAX_UPDATE_REDIRECTS + 1):
        resp = requests.get(
            current,
            stream=stream,
            timeout=timeout,
            headers=headers or {"User-Agent": "YTM-Terminal-App"},
            allow_redirects=False,
        )
        if resp.status_code in (301, 302, 303, 307, 308):
            location = (resp.headers.get("Location") or "").strip()
            resp.close()
            if not location:
                raise RuntimeError("Güncelleme yönlendirme adresi eksik.")
            current = _validate_update_url(urllib.parse.urljoin(current, location))
            continue
        return resp
    raise RuntimeError("Güncelleme indirme yönlendirme sınırı aşıldı.")


def _parse_sha256_for_asset(text: str, asset_name: str, *, allow_bare: bool = False) -> str | None:
    target = asset_name.strip().lower()
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 1)
        digest = parts[0].strip()
        if not _SHA256_RE.match(digest):
            continue
        if len(parts) == 1:
            if allow_bare:
                return digest.lower()
            continue
        fname = parts[1].strip().lstrip("*").strip()
        if Path(fname).name.lower() == target:
            return digest.lower()
    return None


def get_effective_update_repo(store: LocalStore | None = None) -> str:
    if store is not None:
        raw = (store.get_pref(PREF_GITHUB_UPDATE_REPO) or "").strip()
        if raw:
            try:
                return _normalize_github_repo(raw)
            except ValueError:
                pass
    return DEFAULT_GITHUB_REPO


def should_auto_check_update(
    store: LocalStore,
    *,
    now_ts: float | None = None,
    min_interval_seconds: int = AUTO_UPDATE_CHECK_INTERVAL_SECONDS,
) -> bool:
    if not store.get_bool_pref(PREF_AUTO_UPDATE_ENABLED, default=True):
        return False
    now = time.time() if now_ts is None else now_ts
    raw_last = store.get_pref(PREF_LAST_UPDATE_CHECK_TS)
    if not raw_last:
        return True
    try:
        last_ts = float(raw_last)
    except ValueError:
        return True
    return (now - last_ts) >= min_interval_seconds


def record_update_check(store: LocalStore, *, now_ts: float | None = None) -> None:
    now = time.time() if now_ts is None else now_ts
    store.set_pref(PREF_LAST_UPDATE_CHECK_TS, str(int(now)))


def check_latest_github_release(repo: str | None = None) -> dict:
    """Query GitHub Releases API for the latest release and compare against APP_VERSION."""
    slug = _normalize_github_repo(repo if repo and repo.strip() else DEFAULT_GITHUB_REPO)
    url = f"https://api.github.com/repos/{slug}/releases/latest"
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "YTM-Terminal-App",
    }
    resp = requests.get(url, headers=headers, timeout=15)
    if resp.status_code == 404:
        raise RuntimeError("Depo veya yayınlanmış sürüm (release) bulunamadı.")
    if resp.status_code in (403, 429):
        raise RuntimeError("GitHub API hız sınırına ulaşıldı. Daha sonra tekrar deneyin.")
    if not resp.ok:
        raise RuntimeError(f"GitHub API hatası ({resp.status_code})")

    data = resp.json()
    if not isinstance(data, dict):
        raise RuntimeError("Geçersiz GitHub sürüm yanıtı.")
    tag_name = str(data.get("tag_name") or "").strip()
    if not tag_name:
        raise RuntimeError("Sürüm etiketi (tag_name) bulunamadı.")

    assets = data.get("assets") or []
    selected_asset: dict | None = None
    if isinstance(assets, list):
        for asset in assets:
            if not isinstance(asset, dict):
                continue
            name = str(asset.get("name") or "").strip().lower()
            if name == "ytm_terminal.exe":
                selected_asset = asset
                break

    download_url: str | None = None
    asset_name: str | None = None
    expected_sha256: str | None = None
    if selected_asset is not None:
        asset_name = str(selected_asset.get("name") or "YTM_Terminal.exe").strip()
        raw_dl = str(selected_asset.get("browser_download_url") or "").strip()
        if raw_dl:
            try:
                download_url = _validate_update_url(raw_dl)
            except ValueError:
                download_url = None

        raw_digest = str(selected_asset.get("digest") or "").strip()
        if raw_digest.lower().startswith("sha256:"):
            hex_part = raw_digest[7:].strip()
            if _SHA256_RE.match(hex_part):
                expected_sha256 = hex_part.lower()

        if not expected_sha256 and isinstance(assets, list):
            companion_candidates: list[tuple[dict, bool]] = []
            exact_sha_name = f"{asset_name.lower()}.sha256"
            for asset in assets:
                if not isinstance(asset, dict):
                    continue
                cname = str(asset.get("name") or "").strip().lower()
                if cname == exact_sha_name:
                    companion_candidates.insert(0, (asset, True))
                elif cname in ("sha256sums.txt", "sha256sums"):
                    companion_candidates.append((asset, False))
            for c_asset, allow_bare in companion_candidates:
                c_url = str(c_asset.get("browser_download_url") or "").strip()
                if not c_url:
                    continue
                try:
                    c_resp = _get_with_github_redirects(c_url, stream=False, timeout=15)
                    try:
                        if c_resp.ok and len(c_resp.text) <= 65536:
                            found = _parse_sha256_for_asset(
                                c_resp.text, asset_name, allow_bare=allow_bare
                            )
                            if found:
                                expected_sha256 = found
                                break
                    finally:
                        c_resp.close()
                except Exception:
                    continue

    return {
        "has_update": is_newer_version(tag_name, APP_VERSION),
        "current_version": APP_VERSION,
        "latest_version": tag_name.lstrip("vV"),
        "tag_name": tag_name,
        "download_url": download_url,
        "asset_name": asset_name,
        "sha256": expected_sha256,
        "release_notes": str(data.get("body") or "").strip(),
        "html_url": str(data.get("html_url") or ""),
    }


def _resolve_update_target_exe(target_exe: Path | None = None) -> Path:
    if target_exe is not None:
        return Path(target_exe).resolve()
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve()
    raise RuntimeError(
        "Otomatik güncelleme yalnızca derlenmiş YTM_Terminal.exe içinde çalışır."
    )


def _validate_sha256_requirement(
    expected_sha256: str | None,
    *,
    allow_unverified: bool = False,
) -> str | None:
    norm_sha: str | None = None
    if expected_sha256 is not None:
        if not isinstance(expected_sha256, str) or _has_control_chars(expected_sha256):
            raise ValueError("Geçersiz SHA-256 özeti biçimi.")
        if expected_sha256.strip():
            cand = expected_sha256.strip().lower()
            if not _SHA256_LOWER_RE.match(cand):
                raise ValueError("Geçersiz SHA-256 özeti biçimi.")
            norm_sha = cand
    if not allow_unverified and not norm_sha:
        raise ValueError("Güncelleme için doğrulanmış SHA-256 özeti gerekli.")
    return norm_sha


def download_and_verify_windows_update(
    url: str,
    progress_cb: Callable[[float], None] | None = None,
    expected_sha256: str | None = None,
    allow_unverified: bool = False,
) -> tuple[Path, Path, str | None]:
    """Download the updated Windows executable to a private temp dir and verify PE + SHA-256."""
    clean_url = _validate_update_url(url)
    norm_sha = _validate_sha256_requirement(
        expected_sha256, allow_unverified=allow_unverified
    )

    stage_dir = Path(tempfile.mkdtemp(prefix="ytm_upd_"))
    tmp_exe = stage_dir / f"ytm_terminal_update_{secrets.token_hex(16)}.exe"

    try:
        resp = _get_with_github_redirects(
            clean_url,
            stream=True,
            timeout=30,
            headers={"User-Agent": "YTM-Terminal-App"},
        )
        try:
            if not resp.ok:
                raise RuntimeError(f"İndirme hatası ({resp.status_code})")
            cl_header = resp.headers.get("Content-Length")
            total = 0
            if cl_header is not None:
                try:
                    total = int(cl_header)
                except ValueError:
                    total = 0
                if total < 0 or total > _MAX_UPDATE_BYTES:
                    raise RuntimeError("Güncelleme dosyası boyut sınırını (200 MiB) aşıyor.")

            hasher = hashlib.sha256()
            downloaded = 0
            magic = b""
            with open(tmp_exe, "wb") as f:
                for chunk in resp.iter_content(chunk_size=65536):
                    if not chunk:
                        continue
                    downloaded += len(chunk)
                    if downloaded > _MAX_UPDATE_BYTES:
                        raise RuntimeError("Güncelleme dosyası boyut sınırını (200 MiB) aşıyor.")
                    if len(magic) < 2:
                        magic += chunk[: 2 - len(magic)]
                    hasher.update(chunk)
                    f.write(chunk)
                    if progress_cb and total > 0:
                        progress_cb(min(1.0, downloaded / total))
        finally:
            resp.close()

        if downloaded == 0 or not tmp_exe.exists():
            raise RuntimeError("İndirilen güncelleme dosyası boş.")
        if magic != b"MZ":
            raise RuntimeError("İndirilen dosya geçerli bir Windows çalıştırılabilir (PE/MZ) dosyası değil.")
        if norm_sha is not None:
            actual_sha = hasher.hexdigest().lower()
            if not hmac.compare_digest(actual_sha, norm_sha):
                raise RuntimeError("Güncelleme SHA-256 doğrulaması başarısız oldu.")
    except Exception:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise

    return stage_dir, tmp_exe, norm_sha


def apply_staged_windows_update(
    stage_dir: Path,
    tmp_exe: Path,
    expected_sha256: str | None = None,
    target_exe: Path | None = None,
    allow_unverified: bool = False,
) -> Path:
    """Re-verify a staged PE file and spawn the detached PowerShell swap+relaunch helper."""
    norm_sha = _validate_sha256_requirement(
        expected_sha256, allow_unverified=allow_unverified
    )
    exe_path = _resolve_update_target_exe(target_exe)
    staged_path = Path(tmp_exe).resolve()
    resolved_stage = Path(stage_dir).resolve()
    exe_dir = exe_path.parent.resolve()
    if resolved_stage == exe_dir or resolved_stage in exe_dir.parents:
        raise RuntimeError(
            "Güncelleme geçici klasörü uygulama/veri klasörüyle çakışıyor."
        )
    if not staged_path.is_file():
        raise RuntimeError("Hazırlanan güncelleme dosyası bulunamadı.")

    hasher = hashlib.sha256()
    with open(staged_path, "rb") as f:
        magic = f.read(2)
        if magic != b"MZ":
            raise RuntimeError("İndirilen dosya geçerli bir Windows çalıştırılabilir (PE/MZ) dosyası değil.")
        hasher.update(magic)
        for chunk in iter(lambda: f.read(65536), b""):
            hasher.update(chunk)
    if norm_sha is not None and not hmac.compare_digest(hasher.hexdigest().lower(), norm_sha):
        raise RuntimeError("Güncelleme SHA-256 doğrulaması başarısız oldu.")

    ps_command = (
        "$ErrorActionPreference = 'Stop'; "
        "$pidToWait = [int]$env:YTM_PID; "
        "$src = $env:YTM_NEW_EXE; "
        "$dst = $env:YTM_OLD_EXE; "
        "$expected = if ($env:YTM_SHA256) { $env:YTM_SHA256.Trim().ToLowerInvariant() } else { '' }; "
        "$stage = $env:YTM_STAGE_DIR; "
        "if (-not $src -or -not $dst -or -not (Test-Path -LiteralPath $src)) { exit 1 } "
        "while (Get-Process -Id $pidToWait -ErrorAction SilentlyContinue) { Start-Sleep -Milliseconds 250 } "
        "if ($expected) { "
        "  $actual = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant(); "
        "  if ($actual -ne $expected) { "
        "    if ($stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue } "
        "    exit 2 "
        "  } "
        "} "
        "$replaced = $false; "
        "for ($i = 0; $i -lt 20; $i++) { "
        "  try { "
        "    Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop; "
        "    $replaced = $true; "
        "    break "
        "  } catch { Start-Sleep -Milliseconds 300 } "
        "} "
        "if ($replaced -and (Test-Path -LiteralPath $dst)) { "
        "  Start-Process -FilePath $dst -WorkingDirectory (Split-Path -Parent $dst) "
        "} "
        "if ($stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }"
    )

    if norm_sha is not None and not _SHA256_LOWER_RE.match(norm_sha):
        raise ValueError("Geçersiz SHA-256 özeti biçimi.")
    ps_env = os.environ.copy()
    ps_env["YTM_OLD_EXE"] = str(exe_path)
    ps_env["YTM_NEW_EXE"] = str(staged_path)
    ps_env["YTM_PID"] = str(os.getpid())
    ps_env["YTM_SHA256"] = norm_sha or ""
    ps_env["YTM_STAGE_DIR"] = str(Path(stage_dir).resolve())

    creationflags = 0
    if os.name == "nt":
        creationflags = (
            subprocess.DETACHED_PROCESS
            | subprocess.CREATE_NEW_PROCESS_GROUP
            | subprocess.CREATE_NO_WINDOW
        )
    subprocess.Popen(
        [
            "powershell.exe",
            "-NoProfile",
            "-WindowStyle",
            "Hidden",
            "-Command",
            ps_command,
        ],
        env=ps_env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        close_fds=True,
        creationflags=creationflags,
    )
    return staged_path


def download_and_apply_windows_update(
    url: str,
    progress_cb: Callable[[float], None] | None = None,
    target_exe: Path | None = None,
    expected_sha256: str | None = None,
    allow_unverified: bool = False,
) -> Path:
    """Download the updated Windows executable to a private temp dir, verify SHA-256 + PE header, and swap safely."""
    _validate_update_url(url)
    _validate_sha256_requirement(expected_sha256, allow_unverified=allow_unverified)
    exe_path = _resolve_update_target_exe(target_exe)
    stage_dir, tmp_exe, norm_sha = download_and_verify_windows_update(
        url,
        progress_cb=progress_cb,
        expected_sha256=expected_sha256,
        allow_unverified=allow_unverified,
    )
    try:
        return apply_staged_windows_update(
            stage_dir,
            tmp_exe,
            expected_sha256=norm_sha,
            target_exe=exe_path,
            allow_unverified=allow_unverified,
        )
    except Exception:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise
