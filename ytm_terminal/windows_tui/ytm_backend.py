"""YouTube Music search, recommendations, stream resolution, and portable storage."""

from __future__ import annotations

import hmac
import json
import os
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import closing
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

import yt_dlp
import re
import requests
from ytmusicapi import YTMusic

from google_sync import (
    GoogleSyncResult,
    GoogleSyncService,
    GoogleSyncStatus,
)

APP_VERSION = "1.3.1"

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

    def __init__(self, db_path: Path | None = None) -> None:
        if db_path is None:
            data_dir = _app_base_dir() / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            db_path = data_dir / "ytm_terminal.db"
        self.db_path = db_path
        self._lock = threading.Lock()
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
            return int(cur.lastrowid)

    def delete_playlist(self, playlist_id: int) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM playlist_tracks WHERE playlist_id = ?",
                (playlist_id,),
            )
            conn.execute("DELETE FROM playlists WHERE id = ?", (playlist_id,))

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

    def remove_track_from_playlist(self, playlist_id: int, video_id: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM playlist_tracks WHERE playlist_id = ? AND video_id = ?",
                (playlist_id, video_id),
            )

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

    def unfollow_artist(self, artist_id: str) -> None:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "DELETE FROM followed_artists WHERE artist_id = ?",
                (artist_id,),
            )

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
                return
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

    def merge_sync_snapshot(self, data: dict) -> None:
        now = int(time.time())
        with self._lock, closing(self._connect()) as conn, conn:
            for item in data.get("favorites") or []:
                vid = item.get("videoId")
                title = item.get("title")
                artist = item.get("artist")
                if not vid or not title or not artist:
                    continue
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
                        item.get("durationSeconds"),
                        item.get("sourceType") or "SONG",
                        now,
                    ),
                )

            for art in data.get("followedArtists") or []:
                aid = art.get("artistId")
                name = (art.get("name") or "").strip()
                if not aid or not name:
                    continue
                conn.execute(
                    """
                    INSERT OR IGNORE INTO followed_artists (artist_id, name, followed_at)
                    VALUES (?, ?, ?)
                    """,
                    (aid, name, now),
                )

            for b in data.get("blockedArtists") or []:
                if not isinstance(b, dict):
                    continue
                bname = (b.get("name") or "").strip()
                if not bname:
                    continue
                baid = (b.get("artistId") or "").strip() or None
                bkey = (b.get("artistKey") or "").strip() or self._blocked_key(baid, bname)
                conn.execute(
                    """
                    INSERT OR IGNORE INTO blocked_artists (artist_key, artist_id, name, blocked_at)
                    VALUES (?, ?, ?, ?)
                    """,
                    (bkey, baid, bname, now),
                )

            for pl in data.get("playlists") or []:
                pl_name = (pl.get("name") or "").strip()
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

                for t in pl.get("tracks") or []:
                    vid = t.get("videoId")
                    title = t.get("title")
                    artist = t.get("artist")
                    if not vid or not title or not artist:
                        continue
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
                            t.get("durationSeconds"),
                            t.get("sourceType") or "SONG",
                            now,
                        ),
                    )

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
                return False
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
            return True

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
    """Anonymous YouTube Music API + yt-dlp audio stream resolver."""

    def __init__(self) -> None:
        self._ytm = YTMusic()
        self._url_cache: dict[tuple[str, bool], tuple[str, float]] = {}
        self._cache_lock = threading.Lock()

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
            resp = requests.post(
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

    def resolve_audio_url(self, video_id: str, low_data: bool = False) -> str:
        key = (video_id, low_data)
        with self._cache_lock:
            cached = self._url_cache.get(key)
        if cached and (time.time() - cached[1]) < 1800:
            return cached[0]

        fmt = "worstaudio/worst" if low_data else "bestaudio/best"
        ydl_opts = {
            "format": fmt,
            "quiet": True,
            "no_warnings": True,
            "noplaylist": True,
            "extract_flat": False,
        }
        url = f"https://www.youtube.com/watch?v={video_id}"
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            info = ydl.extract_info(url, download=False)
            stream_url = info.get("url")
            if not stream_url:
                raise RuntimeError(f"No audio stream URL for {video_id}")
            with self._cache_lock:
                self._url_cache[key] = (stream_url, time.time())
            return stream_url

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

    def __init__(self, on_complete: Callable[[], None] | None = None) -> None:
        self._proc: subprocess.Popen | None = None
        self._on_complete = on_complete
        self._url: str | None = None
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

    def play_url(self, url: str, start_seconds: float = 0.0) -> None:
        ffplay = find_ffplay()
        if not ffplay:
            raise RuntimeError("ffplay.exe not found in app folder or PATH")

        with self._lock:
            self._stop_proc_locked()
            self._generation += 1
            gen = self._generation
            self._url = url
            self._start_offset = max(0.0, start_seconds)
            self._started_at = time.monotonic()
            self._paused = False
            self._playing = True

            cmd = [
                ffplay,
                "-nodisp",
                "-autoexit",
                "-loglevel",
                "quiet",
                "-ss",
                f"{self._start_offset:.1f}",
                url,
            ]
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
            if not self._url or (not self._playing and not self._paused):
                return False
            if not self._paused:
                self._start_offset += time.monotonic() - self._started_at
                self._paused = True
                self._stop_proc_locked()
                return False
            url = self._url
            offset = self._start_offset
        self.play_url(url, start_seconds=offset)
        return True

    def seek(self, seconds: float) -> None:
        with self._lock:
            url = self._url
        if url:
            self.play_url(url, start_seconds=max(0.0, seconds))

    def stop(self) -> None:
        with self._lock:
            self._generation += 1
            self._playing = False
            self._paused = False
            self._start_offset = 0.0
            self._stop_proc_locked()

    def _stop_proc_locked(self) -> None:
        if self._proc and self._proc.poll() is None:
            self._proc.terminate()
            try:
                self._proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                self._proc.kill()
        self._proc = None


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

    def __init__(
        self,
        store: LocalStore,
        on_synced: Callable[[], None] | None = None,
        port: int = 8765,
    ) -> None:
        self.store = store
        self.on_synced = on_synced
        self.pin = f"{secrets.randbelow(9000) + 1000}"
        self.port = port
        self._server: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    def start(self) -> None:
        if self._server is not None:
            return
        store = self.store
        pin = self.pin
        on_synced = self.on_synced

        class SyncHandler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:
                return

            def do_GET(self) -> None:
                if self.path == "/ping":
                    body = json.dumps({"ok": True}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:
                if self.path != "/sync":
                    self.send_response(404)
                    self.end_headers()
                    return
                provided = (self.headers.get("X-Sync-Pin") or "").strip()
                if not hmac.compare_digest(provided, pin):
                    self.send_response(403)
                    self.end_headers()
                    self.wfile.write(b'{"error":"invalid_pin"}')
                    return
                try:
                    length = int(self.headers.get("Content-Length") or "0")
                    if length > 10 * 1024 * 1024:
                        self.send_response(413)
                        self.end_headers()
                        return
                    raw = self.rfile.read(length) if length > 0 else b"{}"
                    payload = json.loads(raw.decode("utf-8"))
                    if not isinstance(payload, dict):
                        raise ValueError("Invalid JSON object")
                    store.merge_sync_snapshot(payload)
                    merged = json.dumps(store.export_sync_snapshot()).encode("utf-8")
                    if on_synced:
                        on_synced()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json; charset=utf-8")
                    self.send_header("Content-Length", str(len(merged)))
                    self.end_headers()
                    self.wfile.write(merged)
                except Exception:
                    self.send_response(400)
                    self.end_headers()

        try:
            self._server = ThreadingHTTPServer(("0.0.0.0", self.port), SyncHandler)
        except OSError:
            self._server = ThreadingHTTPServer(("0.0.0.0", 0), SyncHandler)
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


def sync_with_github_gist(store: LocalStore, token: str) -> str:
    """Bidirectional cross-network sync using a private GitHub Gist."""
    tok = token.strip()
    if not tok:
        raise ValueError("GitHub Token boş olamaz")

    store.set_pref("github_token", tok)
    gist_id = store.get_pref("github_gist_id")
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
            for g in r.json():
                if isinstance(g, dict) and sync_file in (g.get("files") or {}):
                    gist_id = g.get("id")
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
            files = r.json().get("files") or {}
            content = (files.get(sync_file) or {}).get("content")
            if content:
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
    new_id = r.json().get("id")
    if new_id:
        store.set_pref("github_gist_id", str(new_id))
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
    parts = [p for p in cleaned.split("/") if p]
    if len(parts) != 2 or any(c.isspace() for c in cleaned):
        raise ValueError("Geçerli bir GitHub deposu girin (örn: kullanici/depo)")
    return f"{parts[0]}/{parts[1]}"


def check_latest_github_release(repo: str) -> dict:
    """Query GitHub Releases API for the latest release and compare against APP_VERSION."""
    slug = _normalize_github_repo(repo)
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
    tag_name = str(data.get("tag_name") or "").strip()
    if not tag_name:
        raise RuntimeError("Sürüm etiketi (tag_name) bulunamadı.")

    assets = data.get("assets") or []
    download_url: str | None = None
    for asset in assets:
        name = str(asset.get("name") or "").lower()
        if name == "ytm_terminal.exe":
            download_url = asset.get("browser_download_url")
            break
    if not download_url:
        for asset in assets:
            name = str(asset.get("name") or "").lower()
            if name.endswith(".exe"):
                download_url = asset.get("browser_download_url")
                break

    return {
        "has_update": is_newer_version(tag_name, APP_VERSION),
        "current_version": APP_VERSION,
        "latest_version": tag_name.lstrip("vV"),
        "tag_name": tag_name,
        "download_url": download_url,
        "release_notes": str(data.get("body") or "").strip(),
        "html_url": str(data.get("html_url") or ""),
    }


def download_and_apply_windows_update(
    url: str,
    progress_cb: Callable[[float], None] | None = None,
    target_exe: Path | None = None,
) -> Path:
    """Download the updated Windows executable to temp and spawn a detached updater script."""
    clean_url = url.strip()
    if not clean_url.startswith(("https://", "http://")):
        raise ValueError("Geçersiz indirme bağlantısı")

    if target_exe is not None:
        exe_path = Path(target_exe).resolve()
    elif getattr(sys, "frozen", False):
        exe_path = Path(sys.executable).resolve()
    else:
        raise RuntimeError(
            "Otomatik güncelleme yalnızca derlenmiş YTM_Terminal.exe içinde çalışır."
        )

    tmp_dir = Path(tempfile.gettempdir())
    tmp_exe = tmp_dir / f"ytm_terminal_update_{secrets.token_hex(4)}.exe"
    ps_script = tmp_dir / f"ytm_terminal_apply_{secrets.token_hex(4)}.ps1"

    try:
        with requests.get(
            clean_url,
            stream=True,
            timeout=30,
            headers={"User-Agent": "YTM-Terminal-App"},
        ) as resp:
            if not resp.ok:
                raise RuntimeError(f"İndirme hatası ({resp.status_code})")
            total = int(resp.headers.get("Content-Length") or "0")
            downloaded = 0
            with open(tmp_exe, "wb") as f:
                for chunk in resp.iter_content(chunk_size=65536):
                    if not chunk:
                        continue
                    f.write(chunk)
                    downloaded += len(chunk)
                    if progress_cb and total > 0:
                        progress_cb(min(1.0, downloaded / total))
        if not tmp_exe.exists() or tmp_exe.stat().st_size == 0:
            raise RuntimeError("İndirilen güncelleme dosyası boş.")
    except Exception:
        if tmp_exe.exists():
            tmp_exe.unlink(missing_ok=True)
        raise

    src_escaped = str(tmp_exe).replace("'", "''")
    dst_escaped = str(exe_path).replace("'", "''")
    script_body = (
        f"$pidToWait = {os.getpid()}\n"
        f"$src = '{src_escaped}'\n"
        f"$dst = '{dst_escaped}'\n"
        f"$self = $MyInvocation.MyCommand.Path\n"
        "while (Get-Process -Id $pidToWait -ErrorAction SilentlyContinue) {\n"
        "    Start-Sleep -Milliseconds 250\n"
        "}\n"
        "for ($i = 0; $i -lt 20; $i++) {\n"
        "    try {\n"
        "        Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop\n"
        "        break\n"
        "    } catch {\n"
        "        Start-Sleep -Milliseconds 300\n"
        "    }\n"
        "}\n"
        "if (Test-Path -LiteralPath $dst) {\n"
        "    Start-Process -FilePath $dst -WorkingDirectory (Split-Path -Parent $dst)\n"
        "}\n"
        "Remove-Item -LiteralPath $self -Force -ErrorAction SilentlyContinue\n"
    )
    ps_script.write_text(script_body, encoding="utf-8")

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
            "-ExecutionPolicy",
            "Bypass",
            "-WindowStyle",
            "Hidden",
            "-File",
            str(ps_script),
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        close_fds=True,
        creationflags=creationflags,
    )
    return tmp_exe
