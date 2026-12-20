"""Secure Google Account sync using least-privilege drive.appdata, OAuth 2.0 PKCE,
Windows DPAPI encrypted token storage, and optional E2E authenticated encryption."""

from __future__ import annotations

import base64
import ctypes
import hashlib
import hmac
import html as html_lib
import json
import os
import re
import secrets
import sys
import threading
import time
import urllib.parse
import webbrowser
from ctypes import wintypes
from dataclasses import dataclass
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

import requests

SCOPE_APP_DATA = "https://www.googleapis.com/auth/drive.appdata"
SYNC_FILE_NAME = "ytm_terminal_sync_v1.json"
SCHEMA_VERSION = "ytm_terminal_sync_v1"
CIPHER_ALGORITHM = "PBKDF2-HMAC-SHA256+HMAC-SHA256-CTR+HMAC-SHA256"
DEFAULT_PBKDF2_ITERATIONS = 100000

_AUTH_ENDPOINT = "https://accounts.google.com/o/oauth2/v2/auth"
_TOKEN_ENDPOINT = "https://oauth2.googleapis.com/token"
_REVOKE_ENDPOINT = "https://oauth2.googleapis.com/revoke"
_DRIVE_FILES_ENDPOINT = "https://www.googleapis.com/drive/v3/files"
_DRIVE_UPLOAD_ENDPOINT = "https://www.googleapis.com/upload/drive/v3/files"
_DRIVE_ABOUT_ENDPOINT = "https://www.googleapis.com/drive/v3/about"

_K_CLIENT_ID = "google_client_id"
_K_CLIENT_SECRET = "google_client_secret"
_K_PASSPHRASE = "google_sync_passphrase"
_K_ACCESS_TOKEN = "google_access_token"
_K_REFRESH_TOKEN = "google_refresh_token"
_K_TOKEN_EXPIRY_MS = "google_token_expiry_ms"
_K_ACCOUNT_EMAIL = "google_account_email"
_K_DRIVE_FILE_ID = "google_drive_file_id"
_K_LAST_SYNCED_MS = "google_last_synced_ms"

_DPAPI_ENTROPY = b"ytm_terminal_google_sync_dpapi_v1"
_CRYPTPROTECT_UI_FORBIDDEN = 0x01
_MAX_ENVELOPE_BYTES = 10 * 1024 * 1024
_DRIVE_FILE_ID_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def _validate_drive_file_id(file_id: str | None) -> str | None:
    if not file_id:
        return None
    cleaned = file_id.strip()
    if not cleaned:
        return None
    if not _DRIVE_FILE_ID_RE.match(cleaned):
        return None
    return cleaned


def _app_base_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


@dataclass(frozen=True)
class GoogleSyncStatus:
    is_connected: bool
    account_email: str | None = None
    client_id: str | None = None
    has_client_secret: bool = False
    has_passphrase: bool = False
    last_synced_at: datetime | None = None


@dataclass(frozen=True)
class GoogleSyncResult:
    merged_payload: dict[str, Any]
    summary: str
    account_email: str | None
    synced_at: datetime


class SecureVault:
    def write(self, key: str, value: str) -> None:
        raise NotImplementedError

    def read(self, key: str) -> str | None:
        raise NotImplementedError

    def delete(self, key: str) -> None:
        raise NotImplementedError

    def clear_all(self) -> None:
        raise NotImplementedError


class InMemorySecureVault(SecureVault):
    """In-memory vault for unit tests."""

    def __init__(self) -> None:
        self._data: dict[str, str] = {}
        self._lock = threading.Lock()

    def write(self, key: str, value: str) -> None:
        with self._lock:
            self._data[key] = value

    def read(self, key: str) -> str | None:
        with self._lock:
            return self._data.get(key)

    def delete(self, key: str) -> None:
        with self._lock:
            self._data.pop(key, None)

    def clear_all(self) -> None:
        with self._lock:
            self._data.clear()

    def debug_snapshot(self) -> dict[str, str]:
        with self._lock:
            return dict(self._data)


class _DATA_BLOB(ctypes.Structure):
    _fields_ = [
        ("cbData", wintypes.DWORD),
        ("pbData", ctypes.POINTER(ctypes.c_char)),
    ]


def dpapi_protect(plaintext: bytes, entropy: bytes = _DPAPI_ENTROPY) -> bytes:
    """Encrypt bytes using Windows DPAPI bound to the current Windows user account."""
    if os.name != "nt":
        raise RuntimeError("Windows DPAPI is only available on Windows.")

    crypt32 = ctypes.windll.crypt32
    kernel32 = ctypes.windll.kernel32
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    kernel32.LocalFree.restype = ctypes.c_void_p

    in_buf = ctypes.create_string_buffer(plaintext, len(plaintext))
    in_blob = _DATA_BLOB(len(plaintext), in_buf)

    ent_buf = ctypes.create_string_buffer(entropy, len(entropy))
    ent_blob = _DATA_BLOB(len(entropy), ent_buf)

    out_blob = _DATA_BLOB()

    ok = crypt32.CryptProtectData(
        ctypes.byref(in_blob),
        "YTM Terminal Google Sync Vault",
        ctypes.byref(ent_blob),
        None,
        None,
        _CRYPTPROTECT_UI_FORBIDDEN,
        ctypes.byref(out_blob),
    )
    if not ok:
        raise OSError(f"Windows DPAPI CryptProtectData failed (error {ctypes.GetLastError()})")

    try:
        return ctypes.string_at(out_blob.pbData, out_blob.cbData)
    finally:
        if out_blob.pbData:
            kernel32.LocalFree(out_blob.pbData)


def dpapi_unprotect(ciphertext: bytes, entropy: bytes = _DPAPI_ENTROPY) -> bytes:
    """Decrypt bytes previously protected by Windows DPAPI for this user account."""
    if os.name != "nt":
        raise RuntimeError("Windows DPAPI is only available on Windows.")

    crypt32 = ctypes.windll.crypt32
    kernel32 = ctypes.windll.kernel32
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    kernel32.LocalFree.restype = ctypes.c_void_p

    in_buf = ctypes.create_string_buffer(ciphertext, len(ciphertext))
    in_blob = _DATA_BLOB(len(ciphertext), in_buf)

    ent_buf = ctypes.create_string_buffer(entropy, len(entropy))
    ent_blob = _DATA_BLOB(len(entropy), ent_buf)

    out_blob = _DATA_BLOB()

    ok = crypt32.CryptUnprotectData(
        ctypes.byref(in_blob),
        None,
        ctypes.byref(ent_blob),
        None,
        None,
        _CRYPTPROTECT_UI_FORBIDDEN,
        ctypes.byref(out_blob),
    )
    if not ok:
        raise OSError(
            f"Windows DPAPI CryptUnprotectData failed (error {ctypes.GetLastError()})"
        )

    try:
        return ctypes.string_at(out_blob.pbData, out_blob.cbData)
    finally:
        if out_blob.pbData:
            kernel32.LocalFree(out_blob.pbData)


class DpapiSecureVault(SecureVault):
    """Portable Windows DPAPI encrypted key-value store kept in ./data/google_sync.dpapi."""

    def __init__(self, vault_path: Path | None = None) -> None:
        if vault_path is None:
            data_dir = _app_base_dir() / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            vault_path = data_dir / "google_sync.dpapi"
        self.vault_path = Path(vault_path)
        self._lock = threading.Lock()

    def _backup_corrupt_locked(self) -> Path | None:
        if not self.vault_path.exists():
            return None
        backup_path = self.vault_path.with_name(
            f"{self.vault_path.name}.corrupt.{int(time.time())}"
        )
        try:
            os.replace(self.vault_path, backup_path)
            return backup_path
        except OSError:
            return None

    def _load_locked(self) -> dict[str, str]:
        if not self.vault_path.exists():
            return {}
        try:
            encrypted = self.vault_path.read_bytes()
            if not encrypted:
                raise ValueError("Vault file is empty")
            plaintext = dpapi_unprotect(encrypted)
            parsed = json.loads(plaintext.decode("utf-8"))
            if not isinstance(parsed, dict):
                raise ValueError("Vault JSON root is not an object")
            return {str(k): str(v) for k, v in parsed.items() if v is not None}
        except Exception as exc:
            backup = self._backup_corrupt_locked()
            detail = f" (yedek: {backup.name})" if backup else ""
            raise RuntimeError(
                f"Şifreli DPAPI kasası okunamadı ve veri kaybını önlemek için korundu{detail}."
            ) from exc

    def _save_locked(self, data: dict[str, str]) -> None:
        self.vault_path.parent.mkdir(parents=True, exist_ok=True)
        raw = json.dumps(data, sort_keys=True, ensure_ascii=False).encode("utf-8")
        encrypted = dpapi_protect(raw)
        tmp_path = self.vault_path.with_suffix(".dpapi.tmp")
        tmp_path.write_bytes(encrypted)
        os.replace(tmp_path, self.vault_path)

    def write(self, key: str, value: str) -> None:
        with self._lock:
            data = self._load_locked()
            data[key] = value
            self._save_locked(data)

    def read(self, key: str) -> str | None:
        with self._lock:
            return self._load_locked().get(key)

    def delete(self, key: str) -> None:
        with self._lock:
            data = self._load_locked()
            if key in data:
                del data[key]
                if data:
                    self._save_locked(data)
                elif self.vault_path.exists():
                    self.vault_path.unlink(missing_ok=True)

    def clear_all(self) -> None:
        with self._lock:
            if self.vault_path.exists():
                self.vault_path.unlink(missing_ok=True)


# ---------------------------------------------------------------------------
# RFC 7636 PKCE & Cross-Platform E2E Sync Envelope Helpers (Matches Dart!)
# ---------------------------------------------------------------------------


def _base64url_no_pad(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def generate_code_verifier() -> str:
    """Generate a CSPRNG RFC 7636 PKCE code_verifier (64 URL-safe chars)."""
    return _base64url_no_pad(secrets.token_bytes(48))


def derive_code_challenge(verifier: str) -> str:
    """Compute RFC 7636 S256 code_challenge = BASE64URL_NO_PAD(SHA256(ASCII(verifier)))."""
    if len(verifier) < 43 or len(verifier) > 128:
        raise ValueError("PKCE code_verifier uzunluğu 43-128 karakter arasında olmalıdır.")
    digest = hashlib.sha256(verifier.encode("ascii")).digest()
    return _base64url_no_pad(digest)


def build_authorization_uri(
    *,
    client_id: str,
    redirect_uri: str,
    code_challenge: str,
    state: str,
) -> str:
    """Build Google OAuth 2.0 Authorization Code + PKCE URI with ONLY drive.appdata scope."""
    clean_id = client_id.strip()
    if not clean_id:
        raise ValueError("client_id boş olamaz.")
    params = {
        "client_id": clean_id,
        "redirect_uri": redirect_uri,
        "response_type": "code",
        "scope": SCOPE_APP_DATA,
        "code_challenge": code_challenge,
        "code_challenge_method": "S256",
        "state": state,
        "access_type": "offline",
        "prompt": "consent",
    }
    return f"{_AUTH_ENDPOINT}?{urllib.parse.urlencode(params)}"


def canonical_json(value: Any) -> str:
    """Deterministic canonical JSON matching Dart's GoogleSyncService.canonicalJson."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def _derive_keys(passphrase: str, salt: bytes, iterations: int) -> tuple[bytes, bytes]:
    master_key = hashlib.pbkdf2_hmac(
        "sha256",
        passphrase.encode("utf-8"),
        salt,
        iterations,
        dklen=32,
    )
    enc_key = hmac.new(master_key, b"ytm-enc-v1", hashlib.sha256).digest()
    mac_key = hmac.new(master_key, b"ytm-mac-v1", hashlib.sha256).digest()
    return enc_key, mac_key


def _xor_hmac_sha256_ctr(data: bytes, enc_key: bytes, nonce: bytes) -> bytes:
    output = bytearray(len(data))
    offset = 0
    counter = 0
    while offset < len(data):
        counter_block = nonce + counter.to_bytes(4, "big")
        keystream = hmac.new(enc_key, counter_block, hashlib.sha256).digest()
        chunk_len = min(len(keystream), len(data) - offset)
        for i in range(chunk_len):
            output[offset + i] = data[offset + i] ^ keystream[i]
        offset += chunk_len
        counter += 1
    return bytes(output)


def _compute_envelope_mac(
    *,
    mac_key: bytes,
    salt: bytes,
    nonce: bytes,
    iterations: int,
    ciphertext: bytes,
) -> bytes:
    mac_input = (
        f"{SCHEMA_VERSION}|".encode("ascii")
        + salt
        + nonce
        + iterations.to_bytes(4, "big")
        + ciphertext
    )
    return hmac.new(mac_key, mac_input, hashlib.sha256).digest()


def wrap_payload(
    payload: dict[str, Any],
    *,
    passphrase: str | None = None,
    salt_override: bytes | None = None,
    nonce_override: bytes | None = None,
    iterations: int = DEFAULT_PBKDF2_ITERATIONS,
) -> dict[str, Any]:
    """Wrap sync payload with SHA-256 integrity or E2E authenticated encryption."""
    canonical = canonical_json(payload)
    plaintext = canonical.encode("utf-8")

    if not passphrase:
        return {
            "schema": SCHEMA_VERSION,
            "encrypted": False,
            "payload": payload,
            "sha256": hashlib.sha256(plaintext).hexdigest(),
        }

    if iterations < 1000 or iterations > 1000000:
        raise ValueError(f"Geçersiz PBKDF2 iterasyon sayısı: {iterations}")

    salt = salt_override if salt_override is not None else secrets.token_bytes(16)
    nonce = nonce_override if nonce_override is not None else secrets.token_bytes(16)
    if len(salt) != 16 or len(nonce) != 16:
        raise ValueError("salt ve nonce 16 bayt olmalıdır.")

    enc_key, mac_key = _derive_keys(passphrase, salt, iterations)
    ciphertext = _xor_hmac_sha256_ctr(plaintext, enc_key, nonce)
    mac = _compute_envelope_mac(
        mac_key=mac_key,
        salt=salt,
        nonce=nonce,
        iterations=iterations,
        ciphertext=ciphertext,
    )

    return {
        "schema": SCHEMA_VERSION,
        "encrypted": True,
        "alg": CIPHER_ALGORITHM,
        "iterations": iterations,
        "salt": base64.b64encode(salt).decode("ascii"),
        "nonce": base64.b64encode(nonce).decode("ascii"),
        "ciphertext": base64.b64encode(ciphertext).decode("ascii"),
        "mac": base64.b64encode(mac).decode("ascii"),
    }


def unwrap_payload(
    envelope: dict[str, Any],
    *,
    passphrase: str | None = None,
) -> dict[str, Any]:
    """Verify integrity and decrypt (if encrypted) a sync envelope."""
    schema = envelope.get("schema")
    if schema != SCHEMA_VERSION:
        raise ValueError(f"Desteklenmeyen senkronizasyon şeması: {schema}")

    is_encrypted = envelope.get("encrypted") is True
    if not is_encrypted:
        if passphrase:
            raise RuntimeError(
                "Güvenlik uyarısı: Yerel uçtan uca şifreleme parolası ayarlı, "
                "ancak uzak senkronizasyon dosyası şifresiz (downgrade reddedildi)."
            )
        payload = envelope.get("payload")
        expected_sha = envelope.get("sha256")
        if not isinstance(payload, dict) or not isinstance(expected_sha, str) or not expected_sha:
            raise ValueError("Senkronizasyon paketi eksik veya bozuk.")
        actual_sha = hashlib.sha256(canonical_json(payload).encode("utf-8")).hexdigest()
        if not hmac.compare_digest(actual_sha.lower(), expected_sha.strip().lower()):
            raise RuntimeError(
                "Veri bütünlüğü doğrulaması (SHA-256) başarısız: dosya değiştirilmiş olabilir."
            )
        return payload

    if not passphrase:
        raise RuntimeError(
            "Bu Google senkronizasyon verisi şifreli. Devam etmek için eşitleme parolanızı girin."
        )

    alg = envelope.get("alg")
    if alg != CIPHER_ALGORITHM:
        raise ValueError(f"Desteklenmeyen şifreleme algoritması: {alg}")

    iterations = envelope.get("iterations")
    if not isinstance(iterations, int) or isinstance(iterations, bool) or not (1000 <= iterations <= 1000000):
        raise ValueError("Geçersiz şifreleme iterasyon değeri.")

    ct_b64 = envelope.get("ciphertext")
    if not isinstance(ct_b64, str) or len(ct_b64) > _MAX_ENVELOPE_BYTES:
        raise ValueError("Şifreli senkronizasyon paketi geçersiz veya boyut sınırını aşıyor.")

    try:
        salt = base64.b64decode(envelope["salt"], validate=True)
        nonce = base64.b64decode(envelope["nonce"], validate=True)
        ciphertext = base64.b64decode(ct_b64, validate=True)
        provided_mac = base64.b64decode(envelope["mac"], validate=True)
    except Exception as exc:
        raise ValueError("Şifreli senkronizasyon paketi eksik veya bozuk.") from exc

    if len(ciphertext) > _MAX_ENVELOPE_BYTES:
        raise ValueError("Şifreli senkronizasyon verisi boyut sınırını aşıyor.")

    if len(salt) != 16 or len(nonce) != 16 or len(provided_mac) != 32:
        raise ValueError("Şifreli paket parametre boyutları geçersiz.")

    enc_key, mac_key = _derive_keys(passphrase, salt, iterations)
    expected_mac = _compute_envelope_mac(
        mac_key=mac_key,
        salt=salt,
        nonce=nonce,
        iterations=iterations,
        ciphertext=ciphertext,
    )
    if not hmac.compare_digest(expected_mac, provided_mac):
        raise RuntimeError(
            "Şifre çözme başarısız: eşitleme parolası yanlış veya veri bozulmuş."
        )

    plaintext = _xor_hmac_sha256_ctr(ciphertext, enc_key, nonce)
    decoded = json.loads(plaintext.decode("utf-8"))
    if not isinstance(decoded, dict):
        raise ValueError("Çözülen senkronizasyon verisi geçerli JSON nesnesi değil.")
    return decoded


def _extract_google_error(resp: requests.Response) -> str:
    try:
        data = resp.json()
        if isinstance(data, dict):
            if isinstance(data.get("error_description"), str) and data["error_description"]:
                return data["error_description"]
            err = data.get("error")
            if isinstance(err, dict) and isinstance(err.get("message"), str):
                return err["message"]
            if isinstance(err, str) and err:
                return err
    except Exception:
        pass
    return "Google API isteği reddedildi"


def _render_callback_html(title: str, message: str) -> bytes:
    safe_title = html_lib.escape(title, quote=True)
    safe_message = html_lib.escape(message, quote=True)
    html = f"""<!DOCTYPE html>
<html lang="tr">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>YTM Terminal — {safe_title}</title>
  <style>
    body {{
      background: #000000;
      color: #F3F6FA;
      font-family: "Segoe UI", -apple-system, sans-serif;
      display: flex;
      align-items: center;
      justify-content: center;
      min-height: 100vh;
      margin: 0;
      padding: 24px;
      box-sizing: border-box;
    }}
    .card {{
      max-width: 420px;
      background: #0B0E11;
      border: 1px solid #1F262E;
      border-radius: 16px;
      padding: 24px;
      text-align: center;
    }}
    h1 {{ color: #00FF66; font-size: 20px; margin: 0 0 12px 0; }}
    p {{ color: #9BA7B4; font-size: 14px; line-height: 1.5; margin: 0; }}
  </style>
</head>
<body>
  <div class="card">
    <h1>{safe_title}</h1>
    <p>{safe_message}</p>
  </div>
</body>
</html>"""
    return html.encode("utf-8")


def _default_open_browser(url: str) -> None:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme.lower() != "https" or not parsed.netloc:
        raise ValueError("Yalnızca geçerli https:// adresleri açılabilir.")
    webbrowser.open(url)


class GoogleSyncService:
    """Secure Google Drive appDataFolder sync service for Windows PC companion."""

    scope_app_data = SCOPE_APP_DATA
    sync_file_name = SYNC_FILE_NAME

    def __init__(
        self,
        vault: SecureVault | None = None,
        http_session: Any | None = None,
        launch_browser: Callable[[str], None] | None = None,
        oauth_timeout: float = 180.0,
    ) -> None:
        self._vault: SecureVault = (
            vault
            if vault is not None
            else (DpapiSecureVault() if os.name == "nt" else InMemorySecureVault())
        )
        self._http = http_session if http_session is not None else requests.Session()
        self._launch_browser = launch_browser or _default_open_browser
        self._oauth_timeout = oauth_timeout

    def get_status(self) -> GoogleSyncStatus:
        access_token = self._vault.read(_K_ACCESS_TOKEN)
        refresh_token = self._vault.read(_K_REFRESH_TOKEN)
        client_id = self._vault.read(_K_CLIENT_ID)
        client_secret = self._vault.read(_K_CLIENT_SECRET)
        passphrase = self._vault.read(_K_PASSPHRASE)
        email = self._vault.read(_K_ACCOUNT_EMAIL)
        last_synced_raw = self._vault.read(_K_LAST_SYNCED_MS)

        last_synced_at: datetime | None = None
        if last_synced_raw:
            try:
                last_synced_at = datetime.fromtimestamp(int(last_synced_raw) / 1000.0)
            except ValueError:
                last_synced_at = None

        is_connected = bool(refresh_token or access_token)
        return GoogleSyncStatus(
            is_connected=is_connected,
            account_email=email or None,
            client_id=client_id or None,
            has_client_secret=bool(client_secret),
            has_passphrase=bool(passphrase),
            last_synced_at=last_synced_at,
        )

    def save_oauth_config(
        self,
        *,
        client_id: str,
        client_secret: str | None = None,
        passphrase: str | None = None,
    ) -> None:
        clean_id = client_id.strip()
        if not clean_id or any(ch.isspace() for ch in clean_id):
            raise ValueError("Geçerli bir Google OAuth Client ID girin.")
        self._vault.write(_K_CLIENT_ID, clean_id)

        if client_secret is not None:
            clean_secret = client_secret.strip()
            if clean_secret:
                self._vault.write(_K_CLIENT_SECRET, clean_secret)
            else:
                self._vault.delete(_K_CLIENT_SECRET)

        if passphrase is not None:
            if passphrase:
                self._vault.write(_K_PASSPHRASE, passphrase)
            else:
                self._vault.delete(_K_PASSPHRASE)

    def connect_with_google(
        self,
        *,
        client_id: str,
        client_secret: str | None = None,
        passphrase: str | None = None,
    ) -> GoogleSyncStatus:
        self.save_oauth_config(
            client_id=client_id,
            client_secret=client_secret,
            passphrase=passphrase,
        )
        clean_id = client_id.strip()
        effective_secret = self._vault.read(_K_CLIENT_SECRET)

        code_verifier = generate_code_verifier()
        code_challenge = derive_code_challenge(code_verifier)
        expected_state = _base64url_no_pad(secrets.token_bytes(32))

        done_event = threading.Event()
        result_box: dict[str, Any] = {"code": None, "error": None}

        class CallbackHandler(BaseHTTPRequestHandler):
            timeout = 10

            def log_message(self, format: str, *args: Any) -> None:
                return

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path != "/oauth2callback":
                    self.send_response(404)
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    return
                if done_event.is_set():
                    self.send_response(410)
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    return

                params = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
                returned_state = (params.get("state") or [""])[0]
                if not returned_state or not hmac.compare_digest(returned_state, expected_state):
                    body = _render_callback_html(
                        "Güvenlik Doğrulaması Başarısız",
                        "OAuth güvenlik anahtarı (state) eşleşmedi. Geçerli giriş oturumu devam ediyor.",
                    )
                    self._send_html(400, body)
                    return

                oauth_err = (params.get("error") or [""])[0]
                if oauth_err:
                    body = _render_callback_html(
                        "Bağlantı İptal Edildi",
                        f"Google yetkilendirmesi iptal edildi ({oauth_err}). Uygulamaya dönebilirsiniz.",
                    )
                    self._send_html(200, body)
                    result_box["error"] = RuntimeError(
                        f"Google yetkilendirmesi iptal edildi: {oauth_err}"
                    )
                    done_event.set()
                    return

                code = (params.get("code") or [""])[0]
                if not code:
                    body = _render_callback_html(
                        "Yetkilendirme Kodu Eksik",
                        "Google yanıtında yetkilendirme kodu bulunamadı.",
                    )
                    self._send_html(400, body)
                    result_box["error"] = RuntimeError("Google yetkilendirme kodu alınamadı.")
                    done_event.set()
                    return

                body = _render_callback_html(
                    "Bağlantı Başarılı",
                    "Google hesabınız güvenli biçimde (yalnızca gizli uygulama alanı) bağlandı. "
                    "Bu sekmeyi kapatıp YTM Terminal uygulamasına dönebilirsiniz.",
                )
                self._send_html(200, body)
                result_box["code"] = code
                done_event.set()

            def _send_html(self, status: int, body: bytes) -> None:
                self.send_response(status)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header(
                    "Content-Security-Policy",
                    "default-src 'none'; style-src 'unsafe-inline'",
                )
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = ThreadingHTTPServer(("127.0.0.1", 0), CallbackHandler)
        server.daemon_threads = True
        server.timeout = 10
        port = int(server.server_address[1])
        redirect_uri = f"http://127.0.0.1:{port}/oauth2callback"
        auth_url = build_authorization_uri(
            client_id=clean_id,
            redirect_uri=redirect_uri,
            code_challenge=code_challenge,
            state=expected_state,
        )

        serve_thread = threading.Thread(target=server.serve_forever, daemon=True)
        serve_thread.start()

        try:
            self._launch_browser(auth_url)
            if not done_event.wait(timeout=self._oauth_timeout):
                raise TimeoutError(
                    f"Google girişi zaman aşımına uğradı ({int(self._oauth_timeout)} sn)."
                )
        finally:
            server.shutdown()
            server.server_close()

        if result_box["error"] is not None:
            raise result_box["error"]

        auth_code = str(result_box["code"] or "")
        token_payload: dict[str, str] = {
            "client_id": clean_id,
            "code": auth_code,
            "code_verifier": code_verifier,
            "redirect_uri": redirect_uri,
            "grant_type": "authorization_code",
        }
        if effective_secret:
            token_payload["client_secret"] = effective_secret

        resp = self._http.post(
            _TOKEN_ENDPOINT,
            data=token_payload,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            timeout=20,
        )
        if not (200 <= resp.status_code < 300):
            raise RuntimeError(
                f"Google token alımı başarısız ({resp.status_code}): {_extract_google_error(resp)}"
            )

        token_data = resp.json()
        access_token = str(token_data.get("access_token") or "").strip()
        refresh_token = str(token_data.get("refresh_token") or "").strip()
        expires_in = int(token_data.get("expires_in") or 3600)
        granted_scope = str(token_data.get("scope") or "").strip()

        if not access_token:
            raise RuntimeError("Google erişim anahtarı (access_token) döndürmedi.")
        if not granted_scope or SCOPE_APP_DATA not in granted_scope.split():
            raise RuntimeError(
                f"Gerekli minimum izin ({SCOPE_APP_DATA}) verilmedi. Bağlantı reddedildi."
            )

        expiry_ms = int(time.time() * 1000) + (expires_in * 1000)
        self._vault.write(_K_ACCESS_TOKEN, access_token)
        self._vault.write(_K_TOKEN_EXPIRY_MS, str(expiry_ms))
        if refresh_token:
            self._vault.write(_K_REFRESH_TOKEN, refresh_token)

        email = self._fetch_account_email(access_token)
        if email:
            self._vault.write(_K_ACCOUNT_EMAIL, email)

        return self.get_status()

    def sync_payload(
        self,
        local_payload: dict[str, Any],
        *,
        merge_fn: Callable[[dict[str, Any], dict[str, Any]], dict[str, Any]],
    ) -> GoogleSyncResult:
        access_token = self._get_valid_access_token()
        passphrase = self._vault.read(_K_PASSPHRASE) or None

        def authorized_request(
            fn: Callable[[str], requests.Response],
        ) -> requests.Response:
            nonlocal access_token
            resp = fn(access_token)
            if resp.status_code == 401:
                access_token = self._get_valid_access_token(force_refresh=True)
                resp = fn(access_token)
            return resp

        stored_file_id = self._vault.read(_K_DRIVE_FILE_ID)
        file_id = _validate_drive_file_id(stored_file_id)
        if stored_file_id and not file_id:
            self._vault.delete(_K_DRIVE_FILE_ID)
        if not file_id:
            file_id = self._find_sync_file_id(authorized_request)

        remote_payload: dict[str, Any] | None = None
        if file_id:
            dl_resp = authorized_request(
                lambda tok: self._http.get(
                    f"{_DRIVE_FILES_ENDPOINT}/{file_id}",
                    params={"alt": "media"},
                    headers={"Authorization": f"Bearer {tok}"},
                    timeout=25,
                )
            )
            if dl_resp.status_code == 404:
                self._vault.delete(_K_DRIVE_FILE_ID)
                file_id = self._find_sync_file_id(authorized_request)
                if file_id:
                    dl_resp = authorized_request(
                        lambda tok: self._http.get(
                            f"{_DRIVE_FILES_ENDPOINT}/{file_id}",
                            params={"alt": "media"},
                            headers={"Authorization": f"Bearer {tok}"},
                            timeout=25,
                        )
                    )
            if file_id:
                if not (200 <= dl_resp.status_code < 300):
                    raise RuntimeError(
                        f"Google Drive senkronizasyon dosyası okunamadı ({dl_resp.status_code})."
                    )
                dl_headers = getattr(dl_resp, "headers", None) or {}
                cl_raw = dl_headers.get("Content-Length") if hasattr(dl_headers, "get") else None
                if cl_raw is not None:
                    try:
                        if int(cl_raw) > _MAX_ENVELOPE_BYTES:
                            raise ValueError("Google Drive senkronizasyon dosyası boyut sınırını aşıyor.")
                    except ValueError as exc:
                        if "boyut sınırını" in str(exc):
                            raise
                raw_text = dl_resp.text
                if len(raw_text.encode("utf-8")) > _MAX_ENVELOPE_BYTES:
                    raise ValueError("Google Drive senkronizasyon dosyası boyut sınırını aşıyor.")
                text = raw_text.strip()
                if text:
                    remote_envelope = json.loads(text)
                    if not isinstance(remote_envelope, dict):
                        raise ValueError("Beklenen JSON nesnesi alınamadı.")
                    remote_payload = unwrap_payload(remote_envelope, passphrase=passphrase)

        merged = (
            merge_fn(local_payload, remote_payload)
            if remote_payload is not None
            else merge_fn(local_payload, {})
        )

        envelope = wrap_payload(merged, passphrase=passphrase)
        envelope_json = json.dumps(envelope, ensure_ascii=False)

        if file_id:
            patch_resp = authorized_request(
                lambda tok: self._http.patch(
                    f"{_DRIVE_UPLOAD_ENDPOINT}/{file_id}",
                    params={"uploadType": "media"},
                    headers={
                        "Authorization": f"Bearer {tok}",
                        "Content-Type": "application/json; charset=utf-8",
                    },
                    data=envelope_json.encode("utf-8"),
                    timeout=25,
                )
            )
            if not (200 <= patch_resp.status_code < 300):
                raise RuntimeError(
                    f"Google Drive güncelleme hatası ({patch_resp.status_code}): "
                    f"{_extract_google_error(patch_resp)}"
                )
        else:
            boundary = f"ytm_sync_{secrets.token_hex(8)}"
            metadata_json = json.dumps(
                {
                    "name": SYNC_FILE_NAME,
                    "parents": ["appDataFolder"],
                    "mimeType": "application/json",
                },
                ensure_ascii=False,
            )
            multipart_body = (
                f"--{boundary}\r\n"
                "Content-Type: application/json; charset=UTF-8\r\n\r\n"
                f"{metadata_json}\r\n"
                f"--{boundary}\r\n"
                "Content-Type: application/json; charset=UTF-8\r\n\r\n"
                f"{envelope_json}\r\n"
                f"--{boundary}--"
            ).encode("utf-8")

            create_resp = authorized_request(
                lambda tok: self._http.post(
                    _DRIVE_UPLOAD_ENDPOINT,
                    params={"uploadType": "multipart", "fields": "id"},
                    headers={
                        "Authorization": f"Bearer {tok}",
                        "Content-Type": f"multipart/related; boundary={boundary}",
                    },
                    data=multipart_body,
                    timeout=25,
                )
            )
            if not (200 <= create_resp.status_code < 300):
                raise RuntimeError(
                    f"Google Drive kayıt hatası ({create_resp.status_code}): "
                    f"{_extract_google_error(create_resp)}"
                )
            created = create_resp.json()
            new_id_raw = str(created.get("id") or "").strip()
            if new_id_raw:
                new_id = _validate_drive_file_id(new_id_raw)
                if not new_id:
                    raise ValueError("Google Drive geçersiz dosya kimliği döndürdü.")
                file_id = new_id
                self._vault.write(_K_DRIVE_FILE_ID, new_id)

        now = datetime.now()
        self._vault.write(_K_LAST_SYNCED_MS, str(int(now.timestamp() * 1000)))
        email = self._vault.read(_K_ACCOUNT_EMAIL) or None

        fav_count = len(merged.get("favorites") or [])
        pl_count = len(merged.get("playlists") or [])
        art_count = len(merged.get("followedArtists") or [])
        enc_badge = " (uçtan uca şifreli)" if passphrase else ""

        return GoogleSyncResult(
            merged_payload=merged,
            summary=(
                f"Google eşitleme tamamlandı{enc_badge}: "
                f"{fav_count} favori, {pl_count} liste, {art_count} sanatçı"
            ),
            account_email=email,
            synced_at=now,
        )

    def disconnect_and_revoke(self) -> None:
        refresh_token = self._vault.read(_K_REFRESH_TOKEN)
        access_token = self._vault.read(_K_ACCESS_TOKEN)
        token_to_revoke = refresh_token or access_token
        try:
            if token_to_revoke:
                self._http.post(
                    _REVOKE_ENDPOINT,
                    data={"token": token_to_revoke},
                    headers={"Content-Type": "application/x-www-form-urlencoded"},
                    timeout=15,
                )
        except Exception:
            pass
        finally:
            self._vault.clear_all()

    def _get_valid_access_token(self, *, force_refresh: bool = False) -> str:
        access_token = self._vault.read(_K_ACCESS_TOKEN)
        refresh_token = self._vault.read(_K_REFRESH_TOKEN)
        expiry_raw = self._vault.read(_K_TOKEN_EXPIRY_MS)
        expiry_ms = int(expiry_raw) if (expiry_raw and expiry_raw.isdigit()) else 0
        now_ms = int(time.time() * 1000)

        if not force_refresh and access_token and expiry_ms > now_ms + 60000:
            return access_token

        if not refresh_token:
            if not force_refresh and access_token:
                return access_token
            raise RuntimeError(
                "Google oturumu bulunamadı veya süresi doldu. Lütfen yeniden bağlanın."
            )

        client_id = self._vault.read(_K_CLIENT_ID)
        if not client_id:
            raise RuntimeError("Google OAuth Client ID bulunamadı. Yeniden bağlanın.")
        client_secret = self._vault.read(_K_CLIENT_SECRET)

        body: dict[str, str] = {
            "client_id": client_id,
            "refresh_token": refresh_token,
            "grant_type": "refresh_token",
        }
        if client_secret:
            body["client_secret"] = client_secret

        resp = self._http.post(
            _TOKEN_ENDPOINT,
            data=body,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            timeout=20,
        )
        if not (200 <= resp.status_code < 300):
            raise RuntimeError(
                f"Google oturumu yenilenemedi ({resp.status_code}): {_extract_google_error(resp)}"
            )

        data = resp.json()
        new_access = str(data.get("access_token") or "").strip()
        expires_in = int(data.get("expires_in") or 3600)
        rotated_refresh = str(data.get("refresh_token") or "").strip()

        if not new_access:
            raise RuntimeError("Google yenileme yanıtında access_token yok.")

        new_expiry_ms = int(time.time() * 1000) + (expires_in * 1000)
        self._vault.write(_K_ACCESS_TOKEN, new_access)
        self._vault.write(_K_TOKEN_EXPIRY_MS, str(new_expiry_ms))
        if rotated_refresh:
            self._vault.write(_K_REFRESH_TOKEN, rotated_refresh)
        return new_access

    def _fetch_account_email(self, access_token: str) -> str | None:
        try:
            resp = self._http.get(
                _DRIVE_ABOUT_ENDPOINT,
                params={"fields": "user(emailAddress,displayName)"},
                headers={"Authorization": f"Bearer {access_token}"},
                timeout=15,
            )
            if 200 <= resp.status_code < 300:
                user = (resp.json() or {}).get("user") or {}
                email = str(user.get("emailAddress") or "").strip()
                if email:
                    return email
                display_name = str(user.get("displayName") or "").strip()
                if display_name:
                    return display_name
        except Exception:
            pass
        return None

    def _find_sync_file_id(
        self,
        authorized_request: Callable[[Callable[[str], requests.Response]], requests.Response],
    ) -> str | None:
        resp = authorized_request(
            lambda tok: self._http.get(
                _DRIVE_FILES_ENDPOINT,
                params={
                    "spaces": "appDataFolder",
                    "q": f"name='{SYNC_FILE_NAME}' and trashed=false",
                    "fields": "files(id,name,modifiedTime)",
                    "pageSize": "5",
                },
                headers={"Authorization": f"Bearer {tok}"},
                timeout=20,
            )
        )
        if not (200 <= resp.status_code < 300):
            raise RuntimeError(
                f"Google Drive uygulama alanı sorgulanamadı ({resp.status_code}): "
                f"{_extract_google_error(resp)}"
            )
        files = (resp.json() or {}).get("files") or []
        if files and isinstance(files[0], dict):
            fid_raw = str(files[0].get("id") or "").strip()
            if fid_raw:
                fid = _validate_drive_file_id(fid_raw)
                if not fid:
                    raise ValueError("Google Drive geçersiz dosya kimliği döndürdü.")
                self._vault.write(_K_DRIVE_FILE_ID, fid)
                return fid
        return None
