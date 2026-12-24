import hashlib
import json
import os
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

from build_portable import _sha256_file, _verify_pe_header
from google_sync import (
    SCOPE_APP_DATA,
    SCHEMA_VERSION,
    SYNC_FILE_NAME,
    DpapiSecureVault,
    GoogleSyncService,
    InMemorySecureVault,
    _MAX_ENVELOPE_BYTES,
    _render_callback_html,
    _validate_drive_file_id,
    build_authorization_uri,
    canonical_json,
    derive_code_challenge,
    generate_code_verifier,
    unwrap_payload,
    wrap_payload,
)
from ytm_backend import (
    APP_VERSION,
    AUTO_UPDATE_CHECK_INTERVAL_SECONDS,
    DEFAULT_GITHUB_REPO,
    PREF_AUTO_UPDATE_DOWNLOAD,
    PREF_AUTO_UPDATE_ENABLED,
    PREF_GITHUB_UPDATE_REPO,
    PREF_LOUDNESS_NORMALIZATION_ENABLED,
    PREF_REPEAT_MODE,
    AudioPlayerProcess,
    LanSyncServer,
    LocalStore,
    Track,
    YtmBackend,
    _LOUDNESS_FILTER_RE,
    _STREAM_CACHE_MAX_ENTRIES,
    _STREAM_CACHE_TTL_SECONDS,
    _get_with_github_redirects,
    _merge_sync_payload,
    _normalize_github_repo,
    _parse_duration_text,
    _parse_sha256_for_asset,
    _validate_gist_id,
    _validate_update_url,
    apply_staged_windows_update,
    collect_artist_shuffle_tracks,
    compare_versions,
    download_and_apply_windows_update,
    download_and_verify_windows_update,
    extract_youtube_video_id,
    get_effective_update_repo,
    get_github_token,
    has_github_token,
    is_allowed_stream_url,
    is_newer_version,
    is_valid_video_id,
    loudness_db_to_volume_filter,
    next_repeat_mode,
    normalize_repeat_mode,
    record_update_check,
    sanitize_error_message,
    should_auto_check_update,
    shuffle_tracks,
    shuffle_upcoming_queue,
    sync_with_github_gist,
    sync_with_google,
    user_agent_for_stream_url,
)


class _FakeHttpResponse:
    def __init__(self, status_code: int, body: str = "") -> None:
        self.status_code = status_code
        self.text = body

    def json(self):
        return json.loads(self.text) if self.text else {}


class _MockHttpSession:
    def __init__(self, handler) -> None:
        self._handler = handler

    def get(self, url, params=None, headers=None, timeout=None):
        return self._handler("GET", url, params=params, headers=headers, data=None)

    def post(self, url, params=None, headers=None, data=None, timeout=None):
        return self._handler("POST", url, params=params, headers=headers, data=data)

    def patch(self, url, params=None, headers=None, data=None, timeout=None):
        return self._handler("PATCH", url, params=params, headers=headers, data=data)


class BackendTests(unittest.TestCase):
    def test_duration_formatting(self) -> None:
        self.assertEqual(Track.format_duration(None), "--:--")
        self.assertEqual(Track.format_duration(0), "--:--")
        self.assertEqual(Track.format_duration(65), "01:05")
        self.assertEqual(Track.format_duration(3661), "01:01:01")

    def test_duration_parsing(self) -> None:
        self.assertEqual(_parse_duration_text("03:45"), 225)
        self.assertEqual(_parse_duration_text("1:02:03"), 3723)
        self.assertIsNone(_parse_duration_text("invalid"))

    def test_local_store_favorites_and_history(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "test.db")
            track = Track(
                video_id="vid1",
                title="Terminal Beats",
                artist="AMOLED",
                duration_seconds=180,
            )
            self.assertTrue(store.toggle_favorite(track))
            self.assertTrue(store.is_favorite("vid1"))
            self.assertEqual(len(store.get_favorites()), 1)
            self.assertFalse(store.toggle_favorite(track))
            self.assertFalse(store.is_favorite("vid1"))

            store.record_history(track)
            hist = store.get_recent_history()
            self.assertEqual(len(hist), 1)
            self.assertEqual(hist[0].video_id, "vid1")

            store.follow_artist("art1", "Mor ve Ötesi")
            self.assertTrue(store.is_artist_followed("art1", "Mor ve Ötesi"))
            self.assertEqual(len(store.get_followed_artists()), 1)
            store.unfollow_artist("art1")
            self.assertFalse(store.is_artist_followed("art1", "Mor ve Ötesi"))

            store.merge_sync_snapshot(
                {
                    "favorites": [
                        {
                            "videoId": "sync100",
                            "title": "Sync Song",
                            "artist": "Sync Artist",
                            "durationSeconds": 200,
                            "sourceType": "SONG",
                        }
                    ],
                    "followedArtists": [{"artistId": "a2", "name": "Duman"}],
                    "playlists": [
                        {
                            "name": "Gece",
                            "tracks": [
                                {
                                    "videoId": "sync100",
                                    "title": "Sync Song",
                                    "artist": "Sync Artist",
                                    "durationSeconds": 200,
                                    "sourceType": "SONG",
                                }
                            ],
                        }
                    ],
                }
            )
            snap = store.export_sync_snapshot()
            self.assertEqual(len(snap["favorites"]), 1)
            self.assertEqual(len(snap["followedArtists"]), 1)
            self.assertEqual(snap["playlists"][0]["name"], "Gece")

    def test_version_comparison_and_repo_normalization(self) -> None:
        self.assertEqual(APP_VERSION, "1.4.0")
        self.assertEqual(DEFAULT_GITHUB_REPO, "CagatayKoroglu/Amoled-Player-yt-dlp")
        self.assertEqual(compare_versions("1.0.0", "1.0.0"), 0)
        self.assertEqual(compare_versions("v1.0.1", "1.0.0"), 1)
        self.assertEqual(compare_versions("1.2", "1.2.0"), 0)
        self.assertEqual(compare_versions("1.10.0", "1.2.9"), 1)
        self.assertEqual(compare_versions("0.9.9", "1.0.0"), -1)
        self.assertTrue(is_newer_version("v1.0.1", "1.0.0"))
        self.assertFalse(is_newer_version("v1.0.0", "1.0.0"))
        self.assertFalse(is_newer_version("1.0.0-beta", "1.0.0"))

        self.assertEqual(_normalize_github_repo("owner/repo"), "owner/repo")
        self.assertEqual(
            _normalize_github_repo("https://github.com/owner/repo.git/"),
            "owner/repo",
        )
        with self.assertRaises(ValueError):
            _normalize_github_repo("invalid_repo")


class GoogleSyncTests(unittest.TestCase):
    def test_pkce_and_least_privilege_scope(self) -> None:
        v1 = generate_code_verifier()
        v2 = generate_code_verifier()
        self.assertTrue(43 <= len(v1) <= 128)
        self.assertNotEqual(v1, v2)

        # RFC 7636 Appendix B test vector
        rfc_verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        expected_challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        self.assertEqual(derive_code_challenge(rfc_verifier), expected_challenge)

        auth_url = build_authorization_uri(
            client_id="desktop-client.apps.googleusercontent.com",
            redirect_uri="http://127.0.0.1:54321/oauth2callback",
            code_challenge=expected_challenge,
            state="csrf_token_abc",
        )
        parsed = urllib.parse.urlparse(auth_url)
        qs = urllib.parse.parse_qs(parsed.query)
        self.assertEqual(parsed.scheme, "https")
        self.assertEqual(parsed.netloc, "accounts.google.com")
        self.assertEqual(qs["scope"], [SCOPE_APP_DATA])
        self.assertEqual(qs["scope"][0].split(), ["https://www.googleapis.com/auth/drive.appdata"])
        self.assertEqual(qs["code_challenge_method"], ["S256"])
        self.assertEqual(qs["response_type"], ["code"])
        self.assertEqual(qs["state"], ["csrf_token_abc"])

    def test_cross_platform_envelope_matches_dart_vector(self) -> None:
        payload = {
            "playlists": [
                {
                    "tracks": [
                        {
                            "videoId": "v1",
                            "title": "Uyan",
                            "artist": "Mor ve Ötesi",
                            "durationSeconds": 215,
                            "sourceType": "SONG",
                        }
                    ],
                    "name": "Gece",
                }
            ],
            "favorites": [
                {
                    "artist": "Duman",
                    "title": "Senden Daha Güzel",
                    "videoId": "v2",
                    "durationSeconds": 240,
                    "sourceType": "SONG",
                }
            ],
            "followedArtists": [{"name": "Mor ve Ötesi", "artistId": "UC123"}],
        }

        plain_env = wrap_payload(payload)
        self.assertEqual(plain_env["schema"], SCHEMA_VERSION)
        self.assertFalse(plain_env["encrypted"])
        self.assertEqual(
            plain_env["sha256"],
            "3af45429d90bc9e7319ba00afa4f25f1e3d55915bc75e1ffc8e8c2a9dba1a876",
        )
        self.assertEqual(unwrap_payload(plain_env), payload)

        tampered_plain = dict(plain_env)
        tampered_plain["payload"] = {"favorites": []}
        with self.assertRaises(RuntimeError):
            unwrap_payload(tampered_plain)

        enc_env = wrap_payload(
            payload,
            passphrase="ÇokGüçlüParola!2026",
            salt_override=bytes(range(16)),
            nonce_override=bytes(range(16, 32)),
            iterations=2000,
        )
        self.assertTrue(enc_env["encrypted"])
        self.assertEqual(
            enc_env["ciphertext"],
            "B6dOubwx9/xsxlC8wmbbnJH+7w8kmexNuEzMeOWzmrnS9TsdAXUBL9tnT+AVDCSHHEb9k83JKMDiBmhb4k5D0pDPWBbp/jGauK6UZxjMab7kdpMqXYg+jUIVNLlkuJZC3k31DyKdUFc0TKrYJc04d9cVogRduZVxJW4fMTDatc5IMVkG+BdF8nokWceMPyKX45nZ14VjqvG57IgH35KUBWzscDq26B+7NOnqk3/tufWwUf846vDfitTuzIB5J/exXKfIQbfwcr/C6AARcTjWOjdvQvdRt6cyJn55/wAr7g9xduFw4Vbl4hA+DYLekBDUtWmxQqhsT00+zI918Rlg5fPNVsrUNeCnXDBXNBnBTJ6f1ONH2T1ehGm5wZrssH08yAp/Q58vJ2DNSAeJRy6q2lBhg7wDQK4uhRCYrzlfzt1uhHzs",
        )
        self.assertEqual(
            enc_env["mac"],
            "y4otVth2lgboTB7hm/PArlvmT7cYj57ViRkM2veOx6w=",
        )
        self.assertEqual(
            unwrap_payload(enc_env, passphrase="ÇokGüçlüParola!2026"),
            payload,
        )

        with self.assertRaises(RuntimeError):
            unwrap_payload(enc_env, passphrase="wrong-password")
        with self.assertRaises(RuntimeError):
            unwrap_payload(enc_env, passphrase=None)

    @unittest.skipUnless(os.name == "nt", "Windows DPAPI test requires Windows")
    def test_windows_dpapi_vault_roundtrip_and_no_plaintext_on_disk(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vault_file = Path(tmp) / "google_sync.dpapi"
            vault = DpapiSecureVault(vault_path=vault_file)

            secret_token = "ya29.super-secret-refresh-token-value-12345"
            vault.write("google_refresh_token", secret_token)
            vault.write("google_account_email", "safe@gmail.com")

            self.assertTrue(vault_file.exists())
            raw_bytes = vault_file.read_bytes()
            self.assertNotIn(b"super-secret-refresh-token", raw_bytes)
            self.assertNotIn(b"safe@gmail.com", raw_bytes)

            self.assertEqual(vault.read("google_refresh_token"), secret_token)
            self.assertEqual(vault.read("google_account_email"), "safe@gmail.com")

            vault.delete("google_refresh_token")
            self.assertIsNone(vault.read("google_refresh_token"))
            self.assertEqual(vault.read("google_account_email"), "safe@gmail.com")

            vault.clear_all()
            self.assertFalse(vault_file.exists())
            self.assertIsNone(vault.read("google_account_email"))

    def test_oauth_loopback_sync_and_revoke_flow(self) -> None:
        vault = InMemorySecureVault()
        state_holder: dict[str, object] = {
            "revoked_token": None,
            "uploaded_envelope": None,
            "refreshed": False,
        }

        remote_payload = {
            "favorites": [
                {
                    "videoId": "rem100",
                    "title": "Remote Song",
                    "artist": "Remote Artist",
                    "durationSeconds": 190,
                    "sourceType": "SONG",
                }
            ],
            "followedArtists": [{"artistId": "a_rem", "name": "Teoman"}],
            "playlists": [],
        }
        remote_env = wrap_payload(
            remote_payload,
            passphrase="e2e-win-pass",
            iterations=2000,
        )

        def mock_handler(method, url, params=None, headers=None, data=None):
            if method == "POST" and url == "https://oauth2.googleapis.com/token":
                if data.get("grant_type") == "authorization_code":
                    self.assertTrue(43 <= len(data.get("code_verifier", "")) <= 128)
                    return _FakeHttpResponse(
                        200,
                        json.dumps(
                            {
                                "access_token": "acc_1",
                                "refresh_token": "ref_1",
                                "expires_in": 3600,
                                "scope": SCOPE_APP_DATA,
                            }
                        ),
                    )
                if data.get("grant_type") == "refresh_token":
                    state_holder["refreshed"] = True
                    return _FakeHttpResponse(
                        200,
                        json.dumps({"access_token": "acc_2", "expires_in": 3600}),
                    )
            if method == "GET" and url.startswith("https://www.googleapis.com/drive/v3/about"):
                return _FakeHttpResponse(
                    200,
                    json.dumps({"user": {"emailAddress": "pc.user@gmail.com"}}),
                )
            if method == "GET" and url == "https://www.googleapis.com/drive/v3/files":
                self.assertEqual((params or {}).get("spaces"), "appDataFolder")
                return _FakeHttpResponse(
                    200,
                    json.dumps({"files": [{"id": "drive_f1", "name": SYNC_FILE_NAME}]}),
                )
            if method == "GET" and url == "https://www.googleapis.com/drive/v3/files/drive_f1":
                return _FakeHttpResponse(200, json.dumps(remote_env))
            if method == "PATCH" and url == "https://www.googleapis.com/upload/drive/v3/files/drive_f1":
                state_holder["uploaded_envelope"] = json.loads(data.decode("utf-8"))
                return _FakeHttpResponse(200, json.dumps({"id": "drive_f1"}))
            if method == "POST" and url == "https://oauth2.googleapis.com/revoke":
                state_holder["revoked_token"] = data.get("token")
                return _FakeHttpResponse(200, "")
            return _FakeHttpResponse(404, "{}")

        def fake_browser(auth_url: str) -> None:
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(auth_url).query)
            self.assertEqual(qs["scope"], [SCOPE_APP_DATA])
            cb = f"{qs['redirect_uri'][0]}?code=py_code_77&state={qs['state'][0]}"
            with urllib.request.urlopen(cb, timeout=5) as resp:
                self.assertEqual(resp.status, 200)

        service = GoogleSyncService(
            vault=vault,
            http_session=_MockHttpSession(mock_handler),
            launch_browser=fake_browser,
            oauth_timeout=10.0,
        )

        status = service.connect_with_google(
            client_id="win-client.apps.googleusercontent.com",
            passphrase="e2e-win-pass",
        )
        self.assertTrue(status.is_connected)
        self.assertEqual(status.account_email, "pc.user@gmail.com")
        self.assertTrue(status.has_passphrase)

        # Force expiry to verify automatic refresh_token flow.
        vault.write("google_token_expiry_ms", "1000")

        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "sync_test.db")
            store.toggle_favorite(
                Track(
                    video_id="loc100",
                    title="Local Song",
                    artist="Local Artist",
                    duration_seconds=150,
                )
            )
            result = sync_with_google(store, service=service)
            self.assertTrue(state_holder["refreshed"])
            self.assertEqual(len(store.get_favorites()), 2)
            self.assertEqual(len(store.get_followed_artists()), 1)
            self.assertEqual(result.account_email, "pc.user@gmail.com")

            uploaded = state_holder["uploaded_envelope"]
            self.assertIsNotNone(uploaded)
            self.assertTrue(uploaded["encrypted"])
            decrypted = unwrap_payload(uploaded, passphrase="e2e-win-pass")
            self.assertEqual(len(decrypted["favorites"]), 2)

        # Disconnect & revoke
        service.disconnect_and_revoke()
        self.assertEqual(state_holder["revoked_token"], "ref_1")
        self.assertEqual(vault.debug_snapshot(), {})
        self.assertFalse(service.get_status().is_connected)

    def test_discover_parsers(self) -> None:
        from ytm_backend import YtmBackend

        explore = {
            "contents": {
                "singleColumnBrowseResultsRenderer": {
                    "tabs": [
                        {
                            "tabRenderer": {
                                "content": {
                                    "sectionListRenderer": {
                                        "contents": [
                                            {
                                                "musicCarouselShelfRenderer": {
                                                    "header": {
                                                        "musicCarouselShelfBasicHeaderRenderer": {
                                                            "title": {"runs": [{"text": "Trend"}]}
                                                        }
                                                    },
                                                    "contents": [
                                                        {
                                                            "musicResponsiveListItemRenderer": {
                                                                "playlistItemData": {"videoId": "tr1"},
                                                                "flexColumns": [
                                                                    {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "Hit Şarkı"}]}}},
                                                                    {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "EDIS • 5 Mn"}]}}},
                                                                ],
                                                            }
                                                        }
                                                    ],
                                                }
                                            },
                                            {
                                                "musicCarouselShelfRenderer": {
                                                    "header": {
                                                        "musicCarouselShelfBasicHeaderRenderer": {
                                                            "title": {"runs": [{"text": "Yeni müzik videoları"}]}
                                                        }
                                                    },
                                                    "contents": [
                                                        {
                                                            "musicTwoRowItemRenderer": {
                                                                "title": {"runs": [{"text": "Yeni Parça"}]},
                                                                "subtitle": {"runs": [{"text": "Sanatçı • 20 B"}]},
                                                                "navigationEndpoint": {"watchEndpoint": {"videoId": "nw1"}},
                                                            }
                                                        }
                                                    ],
                                                }
                                            },
                                        ]
                                    }
                                }
                            }
                        }
                    ]
                }
            }
        }
        trending, fresh = YtmBackend.parse_explore_tracks(explore)
        self.assertEqual(len(trending), 1)
        self.assertEqual(trending[0].video_id, "tr1")
        self.assertEqual(trending[0].artist, "EDIS")
        self.assertEqual(len(fresh), 1)
        self.assertEqual(fresh[0].video_id, "nw1")

        charts = {
            "contents": {
                "singleColumnBrowseResultsRenderer": {
                    "tabs": [
                        {
                            "tabRenderer": {
                                "content": {
                                    "sectionListRenderer": {
                                        "contents": [
                                            {
                                                "musicCarouselShelfRenderer": {
                                                    "contents": [
                                                        {
                                                            "musicResponsiveListItemRenderer": {
                                                                "navigationEndpoint": {"browseEndpoint": {"browseId": "UCabc123"}},
                                                                "flexColumns": [
                                                                    {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "Blok3"}]}}},
                                                                    {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "2,35 Mn abone"}]}}},
                                                                ],
                                                            }
                                                        }
                                                    ]
                                                }
                                            }
                                        ]
                                    }
                                }
                            }
                        }
                    ]
                }
            }
        }
        artists = YtmBackend.parse_chart_artists(charts)
        self.assertEqual(artists, [("UCabc123", "Blok3", "2,35 Mn abone")])

    def test_blocked_artists_and_sync_merge(self) -> None:
        from ytm_backend import _merge_sync_payload

        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "block_test.db")
            store.follow_artist("UCbad", "Bad Artist")
            self.assertTrue(store.is_artist_followed("UCbad", "Bad Artist"))

            store.block_artist("UCbad", "Bad Artist")
            self.assertFalse(store.is_artist_followed("UCbad", "Bad Artist"))
            self.assertTrue(store.is_artist_blocked("UCbad", "Other Alias"))
            self.assertTrue(store.is_artist_blocked(None, "Good One & Bad Artist"))
            self.assertFalse(store.is_artist_blocked(None, "Completely Different"))

            snap = store.export_sync_snapshot()
            self.assertEqual(len(snap["blockedArtists"]), 1)

            merged = _merge_sync_payload(
                snap,
                {
                    "favorites": [],
                    "followedArtists": [],
                    "blockedArtists": [{"name": "Noise Maker"}],
                    "playlists": [],
                },
            )
            self.assertEqual(len(merged["blockedArtists"]), 2)

            store.unblock_artist(artist_id="UCbad", name="Bad Artist")
            self.assertEqual(store.get_blocked_artists(), [])


class SecurityRemediationTests(unittest.TestCase):
    def test_e2e_downgrade_rejected_when_passphrase_set(self) -> None:
        payload = {"favorites": [], "followedArtists": [], "playlists": []}
        plain_env = wrap_payload(payload)
        self.assertFalse(plain_env["encrypted"])
        with self.assertRaises(RuntimeError):
            unwrap_payload(plain_env, passphrase="my-strong-passphrase")

        # Oversized base64 ciphertext rejected
        huge_env = wrap_payload(payload, passphrase="p", iterations=2000)
        huge_env["ciphertext"] = "A" * (_MAX_ENVELOPE_BYTES + 16)
        with self.assertRaises(ValueError):
            unwrap_payload(huge_env, passphrase="p")

    def test_oauth_html_escaping_and_csp_and_invalid_state_non_abort(self) -> None:
        rendered = _render_callback_html(
            '<script>alert(1)</script>',
            'err="x" & <b>y</b>',
        ).decode("utf-8")
        self.assertNotIn("<script>", rendered)
        self.assertIn("&lt;script&gt;", rendered)
        self.assertIn("err=&quot;x&quot; &amp; &lt;b&gt;y&lt;/b&gt;", rendered)

        vault = InMemorySecureVault()

        def mock_handler(method, url, params=None, headers=None, data=None):
            if method == "POST" and url == "https://oauth2.googleapis.com/token":
                return _FakeHttpResponse(
                    200,
                    json.dumps(
                        {
                            "access_token": "acc_ok",
                            "refresh_token": "ref_ok",
                            "expires_in": 3600,
                            "scope": SCOPE_APP_DATA,
                        }
                    ),
                )
            if method == "GET" and url.startswith("https://www.googleapis.com/drive/v3/about"):
                return _FakeHttpResponse(
                    200,
                    json.dumps({"user": {"emailAddress": "ok@gmail.com"}}),
                )
            return _FakeHttpResponse(404, "{}")

        bad_status: dict[str, object] = {}

        def fake_browser(auth_url: str) -> None:
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(auth_url).query)
            bad_cb = f"{qs['redirect_uri'][0]}?code=evil&state=wrong_state"
            try:
                urllib.request.urlopen(bad_cb, timeout=5)
            except urllib.error.HTTPError as err:
                bad_status["code"] = err.code
                bad_status["csp"] = err.headers.get("Content-Security-Policy")
                err.close()

            good_cb = f"{qs['redirect_uri'][0]}?code=good_code&state={qs['state'][0]}"
            with urllib.request.urlopen(good_cb, timeout=5) as resp:
                self.assertEqual(resp.status, 200)
                self.assertEqual(
                    resp.headers.get("Content-Security-Policy"),
                    "default-src 'none'; style-src 'unsafe-inline'",
                )

        svc = GoogleSyncService(
            vault=vault,
            http_session=_MockHttpSession(mock_handler),
            launch_browser=fake_browser,
            oauth_timeout=10.0,
        )
        status = svc.connect_with_google(client_id="client.apps.googleusercontent.com")
        self.assertTrue(status.is_connected)
        self.assertEqual(bad_status.get("code"), 400)
        self.assertEqual(
            bad_status.get("csp"),
            "default-src 'none'; style-src 'unsafe-inline'",
        )

    def test_oauth_empty_scope_rejected_and_drive_file_id_validation(self) -> None:
        vault = InMemorySecureVault()

        def mock_empty_scope(method, url, params=None, headers=None, data=None):
            if method == "POST" and url == "https://oauth2.googleapis.com/token":
                return _FakeHttpResponse(
                    200,
                    json.dumps(
                        {
                            "access_token": "acc_1",
                            "refresh_token": "ref_1",
                            "expires_in": 3600,
                            "scope": "",
                        }
                    ),
                )
            return _FakeHttpResponse(404, "{}")

        def fake_browser(auth_url: str) -> None:
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(auth_url).query)
            cb = f"{qs['redirect_uri'][0]}?code=c1&state={qs['state'][0]}"
            with urllib.request.urlopen(cb, timeout=5):
                pass

        svc = GoogleSyncService(
            vault=vault,
            http_session=_MockHttpSession(mock_empty_scope),
            launch_browser=fake_browser,
            oauth_timeout=10.0,
        )
        with self.assertRaises(RuntimeError):
            svc.connect_with_google(client_id="client.apps.googleusercontent.com")

        self.assertEqual(_validate_drive_file_id("abc_123-XYZ"), "abc_123-XYZ")
        self.assertIsNone(_validate_drive_file_id("../etc/passwd"))
        self.assertIsNone(_validate_drive_file_id("id?alt=media"))
        self.assertIsNone(_validate_drive_file_id("   "))

    @unittest.skipUnless(os.name == "nt", "Windows DPAPI test requires Windows")
    def test_dpapi_corrupt_vault_backed_up_not_silently_wiped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vault_file = Path(tmp) / "google_sync.dpapi"
            vault_file.write_bytes(b"NOT_VALID_DPAPI_DATA")
            vault = DpapiSecureVault(vault_path=vault_file)
            with self.assertRaises(RuntimeError):
                vault.read("google_refresh_token")
            backups = list(Path(tmp).glob("google_sync.dpapi.corrupt.*"))
            self.assertEqual(len(backups), 1)
            self.assertEqual(backups[0].read_bytes(), b"NOT_VALID_DPAPI_DATA")

    def test_lan_sync_pin_lockout_headers_and_body_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "lan.db")
            srv = LanSyncServer(store=store, port=0)
            self.assertEqual(len(srv.pin), 6)
            self.assertTrue(srv.pin.isdigit())
            self.assertFalse(srv.is_running)

            srv.start_lan_server()
            try:
                self.assertTrue(srv.is_running)
                base = f"http://127.0.0.1:{srv.port}"

                with urllib.request.urlopen(f"{base}/ping", timeout=5) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(json.loads(resp.read().decode("utf-8")), {"ok": True})
                    self.assertEqual(resp.headers.get("X-Content-Type-Options"), "nosniff")
                    self.assertEqual(resp.headers.get("Cache-Control"), "no-store")

                # Negative Content-Length rejected with 400 using raw socket
                import socket as _sock
                with _sock.create_connection(("127.0.0.1", srv.port), timeout=5) as s:
                    req = (
                        f"POST /sync HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.port}\r\n"
                        f"X-Sync-Pin: {srv.pin}\r\n"
                        f"Content-Length: -5\r\n"
                        f"Connection: close\r\n\r\n"
                    ).encode("ascii")
                    s.sendall(req)
                    raw_resp = s.recv(4096).decode("ascii", errors="replace")
                self.assertIn("400", raw_resp.splitlines()[0])

                # 4 wrong PINs -> 403, 5th wrong PIN -> 429 & PIN rotates
                old_pin = srv.pin
                for i in range(5):
                    req = urllib.request.Request(
                        f"{base}/sync",
                        data=b"{}",
                        method="POST",
                        headers={
                            "X-Sync-Pin": "000000",
                            "Content-Type": "application/json",
                        },
                    )
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        urllib.request.urlopen(req, timeout=5)
                    expected = 429 if i == 4 else 403
                    self.assertEqual(ctx.exception.code, expected)
                    ctx.exception.close()

                # Even with old_pin, locked out returns 429
                req_locked = urllib.request.Request(
                    f"{base}/sync",
                    data=b"{}",
                    method="POST",
                    headers={"X-Sync-Pin": old_pin, "Content-Type": "application/json"},
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(req_locked, timeout=5)
                self.assertEqual(ctx.exception.code, 429)
                ctx.exception.close()
                self.assertNotEqual(srv.pin, old_pin)
            finally:
                srv.stop_lan_server()
            self.assertFalse(srv.is_running)

    def test_github_token_dpapi_migration_and_gist_id_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "tok.db")
            vault = InMemorySecureVault()

            # Legacy plaintext token in SQLite app_prefs
            store.set_pref("github_token", "ghp_legacy_secret_123")
            self.assertTrue(has_github_token(store=store, vault=vault))
            self.assertEqual(get_github_token(store=store, vault=vault), "ghp_legacy_secret_123")
            self.assertIsNone(store.get_pref("github_token"))
            self.assertEqual(vault.read("github_token"), "ghp_legacy_secret_123")

            self.assertEqual(_validate_gist_id("a1b2c3d4e5f6"), "a1b2c3d4e5f6")
            self.assertIsNone(_validate_gist_id("../users/evil"))
            self.assertIsNone(_validate_gist_id("abc?foo=bar"))

            #sync_with_github_gist must never store token in SQLite and must drop invalid gist_id
            store.set_pref("github_gist_id", "INVALID/PATH")
            fake_list = mock.Mock(status_code=200, ok=True, text="[]")
            fake_list.json.return_value = []
            fake_post = mock.Mock(status_code=201, ok=True, text='{"id":"deadbeef1234"}')
            fake_post.json.return_value = {"id": "deadbeef1234"}

            with mock.patch("ytm_backend.requests.get", return_value=fake_list) as m_get, \
                 mock.patch("ytm_backend.requests.post", return_value=fake_post) as m_post:
                msg = sync_with_github_gist(store, "ghp_new_secret_456", vault=vault)
                self.assertIn("tamamlandı", msg)
                self.assertEqual(m_get.call_count, 1)
                self.assertEqual(m_post.call_count, 1)

            self.assertIsNone(store.get_pref("github_token"))
            self.assertEqual(vault.read("github_token"), "ghp_new_secret_456")
            self.assertEqual(store.get_pref("github_gist_id"), "deadbeef1234")

    def test_updater_repo_https_redirect_and_sha256_fail_closed(self) -> None:
        self.assertEqual(_normalize_github_repo("owner/repo"), "owner/repo")
        for bad in ("owner/repo?x=1", "owner/repo#frag", "../repo", "owner/..", "a/b/c"):
            with self.assertRaises(ValueError):
                _normalize_github_repo(bad)

        # Host & scheme validation
        self.assertEqual(
            _validate_update_url("https://github.com/u/r/releases/download/v1/YTM_Terminal.exe"),
            "https://github.com/u/r/releases/download/v1/YTM_Terminal.exe",
        )
        for bad_url in (
            "http://github.com/u/r/releases/download/v1/YTM_Terminal.exe",
            "https://evil.example.com/YTM_Terminal.exe",
            "https://user:pass@github.com/u/r/releases/download/v1/YTM_Terminal.exe",
        ):
            with self.assertRaises(ValueError):
                _validate_update_url(bad_url)

        # Redirect to evil host rejected
        redir_resp = mock.Mock(
            status_code=302,
            headers={"Location": "https://evil.example.com/payload.exe"},
        )
        with mock.patch("ytm_backend.requests.get", return_value=redir_resp):
            with self.assertRaises(ValueError):
                _get_with_github_redirects("https://github.com/u/r/releases/download/v1/a.exe")

        # Companion .sha256 exact basename match
        digest = "a" * 64
        other_digest = "b" * 64
        sums = f"{other_digest}  other.exe\n{digest}  YTM_Terminal.exe\n"
        self.assertEqual(_parse_sha256_for_asset(sums, "YTM_Terminal.exe"), digest)
        self.assertIsNone(_parse_sha256_for_asset(sums, "missing.exe"))
        self.assertEqual(_parse_sha256_for_asset(digest, "YTM_Terminal.exe", allow_bare=True), digest)
        self.assertIsNone(_parse_sha256_for_asset(digest, "YTM_Terminal.exe", allow_bare=False))

        # Missing SHA-256 fails closed
        with tempfile.TemporaryDirectory() as tmp:
            fake_exe = Path(tmp) / "YTM_Terminal.exe"
            with self.assertRaises(ValueError):
                download_and_apply_windows_update(
                    "https://github.com/u/r/releases/download/v1/YTM_Terminal.exe",
                    target_exe=fake_exe,
                )

            # Wrong SHA-256 rejected
            pe_bytes = b"MZ" + b"\x00" * 100
            good_resp = mock.Mock(status_code=200, ok=True, headers={"Content-Length": str(len(pe_bytes))})
            good_resp.iter_content.return_value = [pe_bytes]
            with mock.patch("ytm_backend.requests.get", return_value=good_resp):
                with self.assertRaises(RuntimeError):
                    download_and_apply_windows_update(
                        "https://github.com/u/r/releases/download/v1/YTM_Terminal.exe",
                        target_exe=fake_exe,
                        expected_sha256="0" * 64,
                    )

            # Non-PE (missing MZ) rejected even with matching SHA-256
            bad_bytes = b"NOT_AN_EXE"
            bad_sha = hashlib.sha256(bad_bytes).hexdigest()
            bad_resp = mock.Mock(status_code=200, ok=True, headers={"Content-Length": str(len(bad_bytes))})
            bad_resp.iter_content.return_value = [bad_bytes]
            with mock.patch("ytm_backend.requests.get", return_value=bad_resp):
                with self.assertRaises(RuntimeError):
                    download_and_apply_windows_update(
                        "https://github.com/u/r/releases/download/v1/YTM_Terminal.exe",
                        target_exe=fake_exe,
                        expected_sha256=bad_sha,
                    )

    def test_video_id_snapshot_and_ffplay_validation(self) -> None:
        self.assertTrue(is_valid_video_id("dQw4w9WgXcQ"))
        self.assertFalse(is_valid_video_id("abc"))
        self.assertFalse(is_valid_video_id("abc&list=evil"))
        self.assertFalse(is_valid_video_id("../../etc"))

        backend = YtmBackend()
        with self.assertRaises(ValueError):
            backend.resolve_audio_url("bad&param=1")

        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "val.db")
            store.merge_sync_snapshot(
                {
                    "favorites": [
                        "not_a_dict",
                        {"videoId": "bad&id", "title": "Bad", "artist": "Bad"},
                        {"videoId": "valid_id1", "title": "Good", "artist": "Artist", "durationSeconds": True},
                        {"videoId": "valid_id2", "title": 123, "artist": "Artist"},
                    ],
                    "followedArtists": ["oops", {"artistId": "UC1", "name": "Valid"}],
                    "playlists": ["oops", {"name": "Mix", "tracks": ["bad", {"videoId": "valid_id1", "title": "Good", "artist": "Artist"}]}],
                }
            )
            favs = store.get_favorites()
            self.assertEqual(len(favs), 1)
            self.assertEqual(favs[0].video_id, "valid_id1")
            self.assertIsNone(favs[0].duration_seconds)
            self.assertEqual(len(store.get_followed_artists()), 1)
            self.assertEqual(len(store.get_playlists()), 1)

        player = AudioPlayerProcess()
        with self.assertRaises(ValueError):
            player.play_url("file:///C:/Windows/System32/calc.exe")
        with self.assertRaises(ValueError):
            player.play_url("rtmp://example.com/stream")

    def test_build_portable_pe_and_sha256_helpers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pe = Path(tmp) / "ok.exe"
            pe.write_bytes(b"MZ123456")
            _verify_pe_header(pe)
            self.assertEqual(_sha256_file(pe), hashlib.sha256(b"MZ123456").hexdigest())

            not_pe = Path(tmp) / "bad.exe"
            not_pe.write_bytes(b"PK123456")
            with self.assertRaises(RuntimeError):
                _verify_pe_header(not_pe)


class PerformanceAndAutoUpdateTests(unittest.TestCase):
    def test_default_github_repo_and_auto_update_throttle_prefs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "upd_prefs.db")
            self.assertEqual(get_effective_update_repo(store), DEFAULT_GITHUB_REPO)
            self.assertTrue(store.get_bool_pref(PREF_AUTO_UPDATE_ENABLED, default=True))
            self.assertTrue(store.get_bool_pref(PREF_AUTO_UPDATE_DOWNLOAD, default=True))
            self.assertTrue(should_auto_check_update(store, now_ts=1_000_000.0))

            # Throttled within 6 hours after recording a check
            record_update_check(store, now_ts=1_000_000.0)
            self.assertFalse(
                should_auto_check_update(
                    store, now_ts=1_000_000.0 + AUTO_UPDATE_CHECK_INTERVAL_SECONDS - 10
                )
            )
            # Allowed again once 6 hours have passed
            self.assertTrue(
                should_auto_check_update(
                    store, now_ts=1_000_000.0 + AUTO_UPDATE_CHECK_INTERVAL_SECONDS + 1
                )
            )
            # Disabled when user turns off auto_update_enabled
            store.set_bool_pref(PREF_AUTO_UPDATE_ENABLED, False)
            self.assertFalse(
                should_auto_check_update(
                    store, now_ts=1_000_000.0 + AUTO_UPDATE_CHECK_INTERVAL_SECONDS + 100
                )
            )

            # Invalid custom repo falls back to DEFAULT_GITHUB_REPO
            store.set_pref(PREF_GITHUB_UPDATE_REPO, "bad/repo?x=1")
            self.assertEqual(get_effective_update_repo(store), DEFAULT_GITHUB_REPO)
            store.set_pref(PREF_GITHUB_UPDATE_REPO, "customOwner/customRepo")
            self.assertEqual(get_effective_update_repo(store), "customOwner/customRepo")

    def test_innertube_fast_extractor_remembers_winner_and_rejects_bad_urls(self) -> None:
        self.assertTrue(is_allowed_stream_url("https://rr1---sn.googlevideo.com/videoplayback?c=VISIONOS"))
        self.assertTrue(is_allowed_stream_url("https://www.youtube.com/audio.m4a"))
        self.assertFalse(is_allowed_stream_url("http://rr1.googlevideo.com/videoplayback"))
        self.assertFalse(is_allowed_stream_url("https://evil.example.com/audio.m4a"))
        self.assertFalse(is_allowed_stream_url("https://user:pass@rr1.googlevideo.com/videoplayback"))
        self.assertIn("Safari", user_agent_for_stream_url("https://rr1.googlevideo.com/v?c=VISIONOS") or "")
        self.assertIn("oculus", user_agent_for_stream_url("https://rr1.googlevideo.com/v?c=ANDROID_VR") or "")

        backend = YtmBackend()
        calls: list[str] = []

        def fake_post(url, json=None, headers=None, timeout=None):
            cname = headers.get("X-YouTube-Client-Name")
            cver = headers.get("X-YouTube-Client-Version")
            calls.append(f"{cname}:{cver}")
            resp = mock.Mock(status_code=200)
            if cname == "101":
                # Simulate VISIONOS returning an untrusted URL (must be rejected)
                resp.json.return_value = {
                    "playabilityStatus": {"status": "OK"},
                    "streamingData": {
                        "adaptiveFormats": [
                            {
                                "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                                "bitrate": 128000,
                                "url": "https://evil.example.com/steal",
                            }
                        ]
                    },
                }
                return resp
            # ANDROID_VR succeeds with two valid bitrates
            resp.json.return_value = {
                "playabilityStatus": {"status": "OK"},
                "streamingData": {
                    "adaptiveFormats": [
                        {
                            "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                            "bitrate": 48000,
                            "url": "https://rr2---sn.googlevideo.com/videoplayback?c=ANDROID_VR&itag=139",
                        },
                        {
                            "mimeType": "audio/webm; codecs=\"opus\"",
                            "bitrate": 160000,
                            "url": "https://rr2---sn.googlevideo.com/videoplayback?c=ANDROID_VR&itag=251",
                        },
                    ]
                },
            }
            return resp

        with mock.patch.object(backend._http, "post", side_effect=fake_post), \
             mock.patch("ytm_backend.yt_dlp.YoutubeDL") as m_ydl:
            high_url = backend.resolve_audio_url("dQw4w9WgXcQ", low_data=False)
            self.assertIn("itag=251", high_url)
            self.assertEqual(m_ydl.call_count, 0)
            self.assertEqual(backend._last_winning_client, "ANDROID_VR:1.65.10")

            # Next uncached track should try ANDROID_VR:1.65.10 FIRST (1 HTTP call!)
            calls.clear()
            low_url = backend.resolve_audio_url("aqz-KE-bpKQ", low_data=True)
            self.assertIn("itag=139", low_url)
            self.assertEqual(calls, ["28:1.65.10"])
            self.assertEqual(m_ydl.call_count, 0)

    def test_stream_url_cache_ttl_lru_and_inflight_coalescing(self) -> None:
        import threading as _th

        backend = YtmBackend()
        extract_calls = 0
        extract_lock = _th.Lock()

        def slow_innertube(video_id: str, low_data: bool = False) -> str:
            nonlocal extract_calls
            with extract_lock:
                extract_calls += 1
            import time as _t
            _t.sleep(0.15)
            return f"https://rr1---sn.googlevideo.com/videoplayback?id={video_id}&c=VISIONOS"

        with mock.patch.object(backend, "_resolve_via_innertube", side_effect=slow_innertube):
            results: list[str] = []
            threads = [
                _th.Thread(
                    target=lambda: results.append(backend.resolve_audio_url("vid_coal1", low_data=False))
                )
                for _ in range(5)
            ]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=5)
            self.assertEqual(len(results), 5)
            self.assertEqual(len(set(results)), 1)
            self.assertEqual(extract_calls, 1)

            # Warm cache hit adds no new extraction
            cached = backend.resolve_audio_url("vid_coal1", low_data=False)
            self.assertEqual(cached, results[0])
            self.assertEqual(extract_calls, 1)

            # Expire cache entry -> forces fresh extraction
            with backend._cache_lock:
                old_url, _ = backend._url_cache[("vid_coal1", False)]
                backend._url_cache[("vid_coal1", False)] = (
                    old_url,
                    0.0,
                )
            backend.resolve_audio_url("vid_coal1", low_data=False)
            self.assertEqual(extract_calls, 2)

        # LRU bounded size
        for i in range(_STREAM_CACHE_MAX_ENTRIES + 15):
            backend._put_cached_url((f"vid_{i:04d}", False), f"https://rr1.googlevideo.com/{i}")
        self.assertEqual(len(backend._url_cache), _STREAM_CACHE_MAX_ENTRIES)
        self.assertNotIn(("vid_0000", False), backend._url_cache)
        self.assertIn((f"vid_{_STREAM_CACHE_MAX_ENTRIES + 14:04d}", False), backend._url_cache)
        self.assertEqual(_STREAM_CACHE_TTL_SECONDS, 1200)

    def test_innertube_failure_falls_back_to_yt_dlp(self) -> None:
        backend = YtmBackend()
        fake_ydl = mock.Mock()
        fake_ydl.extract_info.return_value = {
            "url": "https://rr3---sn.googlevideo.com/videoplayback?fallback=1"
        }
        with mock.patch.object(backend, "_resolve_via_innertube", return_value=None), \
             mock.patch("ytm_backend.yt_dlp.YoutubeDL", return_value=fake_ydl) as m_cls:
            url = backend.resolve_audio_url("fb_vid123", low_data=False)
            self.assertIn("fallback=1", url)
            self.assertEqual(m_cls.call_count, 1)
            self.assertEqual(fake_ydl.extract_info.call_count, 1)
            opts = m_cls.call_args.args[0]
            self.assertTrue(opts["noplaylist"])
            self.assertTrue(opts["skip_download"])

    def test_ffplay_tuned_flags_and_user_agent(self) -> None:
        player = AudioPlayerProcess()
        fake_proc = mock.Mock()
        fake_proc.poll.return_value = None
        fake_proc.wait.return_value = 0

        stream_url = "https://rr1---sn.googlevideo.com/videoplayback?c=VISIONOS"
        with mock.patch("ytm_backend.find_ffplay", return_value="ffplay.exe"), \
             mock.patch("ytm_backend.subprocess.Popen", return_value=fake_proc) as m_popen:
            player.play_url(stream_url)
            cmd = m_popen.call_args.args[0]
            for flag in (
                "-nodisp",
                "-autoexit",
                "-vn",
                "-sn",
                "-dn",
                "-threads",
                "1",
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
                "-user_agent",
                "-i",
                stream_url,
            ):
                self.assertIn(flag, cmd)
            self.assertNotIn("-ss", cmd)
            player.stop()
            fake_proc.terminate.assert_called_once()
            self.assertGreaterEqual(fake_proc.wait.call_count, 1)

    def test_audio_quality_ranking_labels_and_low_data_prefetch_skip(self) -> None:
        backend = YtmBackend()
        sample_data = {
            "playabilityStatus": {"status": "OK"},
            "streamingData": {
                "adaptiveFormats": [
                    {
                        "itag": 139,
                        "mimeType": 'audio/mp4; codecs="mp4a.40.2"',
                        "bitrate": 48000,
                        "audioSampleRate": "22050",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=139",
                    },
                    {
                        "itag": 140,
                        "mimeType": 'audio/mp4; codecs="mp4a.40.2"',
                        "bitrate": 128000,
                        "audioSampleRate": "44100",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=140",
                    },
                    {
                        "itag": 251,
                        "mimeType": 'audio/webm; codecs="opus"',
                        "bitrate": 160000,
                        "audioSampleRate": "48000",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=251",
                    },
                ]
            },
        }
        hi_url, hi_label = backend._select_innertube_audio_format(sample_data, low_data=False)
        self.assertIn("itag=251", hi_url)
        self.assertEqual(hi_label, "OPUS 160k")

        lo_url, lo_label = backend._select_innertube_audio_format(sample_data, low_data=True)
        self.assertIn("itag=139", lo_url)
        self.assertEqual(lo_label, "AAC 48k")

        # Opus beats AAC at equal bitrate (48kHz vs 44.1kHz tie-break)
        tie_data = {
            "playabilityStatus": {"status": "OK"},
            "streamingData": {
                "adaptiveFormats": [
                    {
                        "itag": 140,
                        "mimeType": 'audio/mp4; codecs="mp4a.40.2"',
                        "bitrate": 128000,
                        "audioSampleRate": "44100",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=140",
                    },
                    {
                        "mimeType": 'audio/webm; codecs="opus"',
                        "bitrate": 128000,
                        "audioSampleRate": "48000",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=251t",
                    },
                ]
            },
        }
        tie_url, tie_label = backend._select_innertube_audio_format(tie_data, low_data=False)
        self.assertIn("itag=251t", tie_url)
        self.assertEqual(tie_label, "OPUS 128k")

        # High-quality AAC 128k beats tiny 48k Opus when low_data=False
        no_tiny_data = {
            "playabilityStatus": {"status": "OK"},
            "streamingData": {
                "adaptiveFormats": [
                    {
                        "itag": 249,
                        "mimeType": 'audio/webm; codecs="opus"',
                        "bitrate": 48000,
                        "audioSampleRate": "48000",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=249",
                    },
                    {
                        "itag": 140,
                        "mimeType": 'audio/mp4; codecs="mp4a.40.2"',
                        "bitrate": 128000,
                        "audioSampleRate": "44100",
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?itag=140",
                    },
                ]
            },
        }
        nt_url, nt_label = backend._select_innertube_audio_format(no_tiny_data, low_data=False)
        self.assertIn("itag=140", nt_url)
        self.assertEqual(nt_label, "AAC 128k")

        # yt-dlp format strings match v1.3.3 audio quality policy
        fake_ydl_hi = mock.Mock()
        fake_ydl_hi.extract_info.return_value = {
            "url": "https://rr3---sn.googlevideo.com/videoplayback?itag=251",
            "acodec": "opus",
            "abr": 160.2,
            "format_id": "251",
        }
        fake_ydl_lo = mock.Mock()
        fake_ydl_lo.extract_info.return_value = {
            "url": "https://rr3---sn.googlevideo.com/videoplayback?itag=249",
            "acodec": "opus",
            "abr": 50.0,
            "format_id": "249",
        }
        with mock.patch("ytm_backend.yt_dlp.YoutubeDL", side_effect=[fake_ydl_hi, fake_ydl_lo]) as m_cls, \
             mock.patch.object(backend, "_resolve_via_innertube", return_value=None):
            _, lbl_hi = backend.resolve_audio_stream("hq_vid123", low_data=False)
            self.assertEqual(lbl_hi, "OPUS 160k")
            self.assertEqual(
                m_cls.call_args_list[0].args[0]["format"],
                "bestaudio[acodec=opus]/bestaudio[ext=webm]/bestaudio[ext=m4a]/bestaudio/best",
            )
            _, lbl_lo = backend.resolve_audio_stream("lq_vid123", low_data=True)
            self.assertEqual(lbl_lo, "OPUS 50k")
            self.assertEqual(
                m_cls.call_args_list[1].args[0]["format"],
                "worstaudio[abr>=48]/bestaudio[abr<=96]/bestaudio",
            )

        # prefetch_audio_url must be skipped when low_data=True
        with mock.patch("ytm_backend.threading.Thread") as m_thr:
            backend.prefetch_audio_url("pref_vid1", low_data=True)
            self.assertEqual(m_thr.call_count, 0)

    def test_ffplay_injection_guards_sha256_regex_and_url_redaction(self) -> None:
        player = AudioPlayerProcess()
        good_url = "https://rr1---sn.googlevideo.com/videoplayback?c=VISIONOS"

        for bad_url in (
            "-ss",
            f"{good_url}\r\nInjected: 1",
            f"{good_url}\n-i",
            f"{good_url}\x00",
            "http://rr1---sn.googlevideo.com/videoplayback",
            "https://127.0.0.1/videoplayback",
            "https://192.168.1.1/videoplayback",
            "https://localhost/videoplayback",
        ):
            with self.assertRaises(ValueError):
                player.play_url(bad_url)

        for bad_ua in ("-evil", "UA\r\nX: 1", "UA\nX: 1", "UA\x00evil"):
            with self.assertRaises(ValueError):
                player.play_url(good_url, user_agent=bad_ua)

        # Reap zombie even when terminate times out and falls back to kill()
        import subprocess as _sp

        stuck_proc = mock.Mock()
        stuck_proc.poll.return_value = None
        wait_state = {"timed_out": False}

        def fake_wait(timeout=None):
            if timeout == 1.5 and not wait_state["timed_out"]:
                wait_state["timed_out"] = True
                raise _sp.TimeoutExpired("ffplay", 1.5)
            return 0

        stuck_proc.wait.side_effect = fake_wait
        with mock.patch("ytm_backend.find_ffplay", return_value="ffplay.exe"), \
             mock.patch("ytm_backend.subprocess.Popen", return_value=stuck_proc):
            player.play_url(good_url)
            player.stop()
            stuck_proc.terminate.assert_called_once()
            stuck_proc.kill.assert_called_once()
            self.assertTrue(wait_state["timed_out"])

        # Error message redaction hides signed URLs
        leaked = "HTTP 403 for https://rr1---sn.googlevideo.com/videoplayback?sig=SECRET123&expire=999"
        clean = sanitize_error_message(leaked)
        self.assertNotIn("SECRET123", clean)
        self.assertNotIn("googlevideo.com", clean)
        self.assertIn("[redacted-url]", clean)

        # Strict expected_sha256 regex guard rejects non-hex / wrong-length / uppercase-unsafe injection
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            exe = stage / "new.exe"
            exe.write_bytes(b"MZ" + b"\x00" * 16)
            target = stage / "YTM_Terminal.exe"
            with mock.patch("ytm_backend.subprocess.Popen") as m_popen:
                for bad_sha in ("xyz" + "0" * 61, "a" * 63, "a" * 64 + ";calc", "a" * 64 + "\n"):
                    with self.assertRaises(ValueError):
                        apply_staged_windows_update(
                            stage, exe, expected_sha256=bad_sha, target_exe=target
                        )
                self.assertEqual(m_popen.call_count, 0)

    def test_artist_shuffle_dedup_and_blocked_filter(self) -> None:
        import random as _random

        t1 = Track("vid_001", "Song 1", "Good Artist", 180, artist_id="UCgood")
        t2 = Track("vid_002", "Song 2", "Good Artist", 200, artist_id="UCgood")
        t3 = Track("vid_003", "Song 3", "Good Artist", 210, artist_id="UCgood")
        t_dup = Track("vid_001", "Song 1 Dup", "Good Artist", 180, artist_id="UCgood")
        t_blk = Track("vid_004", "Collab", "Good Artist & Bad Artist", 190, artist_id="UCbad")

        profile = {
            "all": [t1, t2],
            "popular": [t_dup, t3, t_blk],
            "latest": [t2, t_blk],
        }
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "shuf.db")
            store.block_artist("UCbad", "Bad Artist")
            shuffled = collect_artist_shuffle_tracks(
                profile,
                is_blocked=store.is_track_blocked,
                rng=_random.Random(42),
            )
            self.assertEqual(len(shuffled), 3)
            self.assertEqual({t.video_id for t in shuffled}, {"vid_001", "vid_002", "vid_003"})
            self.assertNotIn("vid_004", {t.video_id for t in shuffled})
            # Verify profile buckets were not mutated
            self.assertEqual([t.video_id for t in profile["all"]], ["vid_001", "vid_002"])
            self.assertEqual(collect_artist_shuffle_tracks({}), [])

    def test_shuffle_tracks_dedup_blocked_non_mutation_and_csprng(self) -> None:
        import random as _random

        t1 = Track("vid_a1", "Song A", "Good Artist", 180, artist_id="UCgood")
        t2 = Track("vid_b2", "Song B", "Another Artist", 190, artist_id="UCother")
        t3 = Track("vid_c3", "Song C", "Third Artist", 200, artist_id="UCthird")
        t_dup = Track("vid_a1", "Song A Dup", "Good Artist", 180, artist_id="UCgood")
        t_empty = Track("", "Empty ID", "Good Artist", 150, artist_id="UCgood")
        t_blk_id = Track("vid_d4", "Blocked ID", "Alias Name", 170, artist_id="UCbad")
        t_blk_collab = Track("vid_e5", "Collab", "Good Artist & Noise Maker", 160, artist_id="UCgood")
        source = [t1, t_dup, t2, t_empty, t_blk_id, t_blk_collab, t3]
        original_ids = [t.video_id for t in source]

        # Empty & single item
        self.assertEqual(shuffle_tracks([]), [])
        self.assertEqual(shuffle_tracks([t1]), [t1])

        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "st.db")
            store.block_artist("UCbad", "Bad Artist")
            store.block_artist(None, "Noise Maker")

            # Generator (single-pass iterator) must not exhaust after first track
            blocked_gen = (b for b in store.get_blocked_artists())
            shuffled = shuffle_tracks(
                source,
                blocked_artists=blocked_gen,
                rng=_random.Random(123),
            )
            self.assertEqual(len(shuffled), 3)
            self.assertEqual({t.video_id for t in shuffled}, {"vid_a1", "vid_b2", "vid_c3"})
            self.assertEqual([t.video_id for t in source], original_ids)

            # 2-tuple and plain string blocked entries also supported
            shuffled_mixed = shuffle_tracks(
                source,
                blocked_artists=[("UCbad", "Bad Artist"), "noise maker"],
                rng=_random.Random(123),
            )
            self.assertEqual({t.video_id for t in shuffled_mixed}, {"vid_a1", "vid_b2", "vid_c3"})

        # Default RNG must use random.SystemRandom().shuffle
        with mock.patch("ytm_backend.random.SystemRandom") as m_sys_rng:
            shuffle_tracks([t1, t2, t3])
            m_sys_rng.assert_called_once()
            m_sys_rng.return_value.shuffle.assert_called_once()
            self.assertEqual(len(m_sys_rng.return_value.shuffle.call_args.args[0]), 3)

    def test_shuffle_upcoming_queue_edge_cases_and_active_preservation(self) -> None:
        import random as _random

        tracks = [
            Track(f"vid_{i:03d}", f"Track {i}", f"Artist {i}", 180 + i)
            for i in range(6)
        ]

        # 0 items
        self.assertEqual(shuffle_upcoming_queue([], -1), ([], 0))
        self.assertEqual(shuffle_upcoming_queue([], 0), ([], 0))

        # 1 item
        one = [tracks[0]]
        res_one_idle, cnt_one_idle = shuffle_upcoming_queue(one, -1)
        self.assertEqual((res_one_idle, cnt_one_idle), (one, 0))
        res_one_act, cnt_one_act = shuffle_upcoming_queue(one, 0)
        self.assertEqual((res_one_act, cnt_one_act), (one, 0))
        self.assertIsNot(res_one_act, one)

        # 2 items
        two = tracks[:2]
        res_two_act, cnt_two_act = shuffle_upcoming_queue(two, 0, rng=_random.Random(1))
        self.assertEqual((res_two_act, cnt_two_act), (two, 0))
        res_two_end, cnt_two_end = shuffle_upcoming_queue(two, 1, rng=_random.Random(1))
        self.assertEqual((res_two_end, cnt_two_end), (two, 0))
        res_two_idle, cnt_two_idle = shuffle_upcoming_queue(two, -1, rng=_random.Random(1))
        self.assertEqual(cnt_two_idle, 2)
        self.assertEqual({t.video_id for t in res_two_idle}, {"vid_000", "vid_001"})
        res_two_oob, cnt_two_oob = shuffle_upcoming_queue(two, 5, rng=_random.Random(1))
        self.assertEqual(cnt_two_oob, 2)
        self.assertEqual({t.video_id for t in res_two_oob}, {"vid_000", "vid_001"})

        # Active queue: prefix including current_index stays intact, upcoming shuffled, non-mutating
        original_ids = [t.video_id for t in tracks]
        new_q, cnt = shuffle_upcoming_queue(tracks, 2, rng=_random.Random(7))
        self.assertEqual(cnt, 3)
        self.assertEqual([t.video_id for t in new_q[:3]], ["vid_000", "vid_001", "vid_002"])
        self.assertEqual({t.video_id for t in new_q[3:]}, {"vid_003", "vid_004", "vid_005"})
        self.assertEqual([t.video_id for t in tracks], original_ids)

        # Idle whole-queue shuffle with default CSPRNG
        with mock.patch("ytm_backend.random.SystemRandom") as m_sys_rng:
            new_idle, cnt_idle = shuffle_upcoming_queue(tracks, -1)
            self.assertEqual(cnt_idle, 6)
            self.assertEqual(len(new_idle), 6)
            m_sys_rng.assert_called_once()
            m_sys_rng.return_value.shuffle.assert_called_once()

    def test_staged_update_verify_and_apply_security(self) -> None:
        import shutil as _sh

        pe_bytes = b"MZ" + b"\x00" * 128
        good_sha = hashlib.sha256(pe_bytes).hexdigest()
        good_resp = mock.Mock(
            status_code=200,
            ok=True,
            headers={"Content-Length": str(len(pe_bytes))},
        )
        good_resp.iter_content.return_value = [pe_bytes]

        with tempfile.TemporaryDirectory() as tmp:
            fake_exe = Path(tmp) / "YTM_Terminal.exe"
            with mock.patch("ytm_backend.requests.get", return_value=good_resp):
                stage_dir, tmp_exe, norm_sha = download_and_verify_windows_update(
                    "https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/download/v1.3.3/YTM_Terminal.exe",
                    expected_sha256=good_sha,
                )
            try:
                self.assertEqual(norm_sha, good_sha)
                self.assertTrue(tmp_exe.is_file())

                # Tamper staged file -> apply_staged_windows_update must reject BEFORE spawning PowerShell
                tmp_exe.write_bytes(b"MZ" + b"\xff" * 128)
                with mock.patch("ytm_backend.subprocess.Popen") as m_popen:
                    with self.assertRaises(RuntimeError):
                        apply_staged_windows_update(
                            stage_dir,
                            tmp_exe,
                            expected_sha256=good_sha,
                            target_exe=fake_exe,
                        )
                    self.assertEqual(m_popen.call_count, 0)

                # Restore valid staged bytes -> launches PowerShell with env vars
                tmp_exe.write_bytes(pe_bytes)
                with mock.patch("ytm_backend.subprocess.Popen") as m_popen:
                    apply_staged_windows_update(
                        stage_dir,
                        tmp_exe,
                        expected_sha256=good_sha,
                        target_exe=fake_exe,
                    )
                    self.assertEqual(m_popen.call_count, 1)
                    ps_env = m_popen.call_args.kwargs["env"]
                    self.assertEqual(ps_env["YTM_SHA256"], good_sha)
                    self.assertEqual(ps_env["YTM_NEW_EXE"], str(tmp_exe.resolve()))
                    self.assertEqual(ps_env["YTM_OLD_EXE"], str(fake_exe.resolve()))
            finally:
                _sh.rmtree(stage_dir, ignore_errors=True)

    def test_local_library_auto_backup_restore_and_zero_secrets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp) / "data"
            data_dir.mkdir(parents=True, exist_ok=True)
            db_path = data_dir / "ytm_terminal.db"
            store = LocalStore(db_path=db_path)

            self.assertTrue(store.is_library_empty())
            self.assertFalse(store.has_local_backup())

            # Mutate library across followed, blocked, favorites, and playlists
            store.follow_artist("UCart1", "Mor ve Ötesi")
            expected_backup = data_dir / "backups" / "ytm_library_backup.json"
            self.assertEqual(store.backup_path, expected_backup)
            self.assertTrue(expected_backup.is_file())
            self.assertTrue(store.has_local_backup())

            # Store a fake preference/legacy secret name in app_prefs to verify it never leaks
            store.set_pref("github_token", "ghp_TOP_SECRET_SHOULD_NEVER_BACKUP")
            store.set_pref("google_refresh_token", "1//REFRESH_SECRET_NEVER_BACKUP")
            store.block_artist("UCbad1", "Noise Artist")
            fav_track = Track("fav_vid_1", "Favorite Song", "Good Artist", 210)
            store.toggle_favorite(fav_track)
            pid = store.create_playlist("Yol Listesi")
            pl_track = Track("pl_vid_1", "Road Track", "Band", 195)
            store.add_track_to_playlist(pid, pl_track)

            self.assertFalse(store.is_library_empty())
            raw_text = expected_backup.read_text(encoding="utf-8")
            self.assertNotIn("TOP_SECRET", raw_text)
            self.assertNotIn("REFRESH_SECRET", raw_text)
            self.assertNotIn("github_token", raw_text)
            self.assertNotIn("refresh_token", raw_text)
            parsed = json.loads(raw_text)
            self.assertEqual(
                set(parsed.keys()),
                {"favorites", "followedArtists", "blockedArtists", "playlists"},
            )

            # Simulate wiping/recreating DB (e.g., fresh install or lost DB) while backup survives
            db_path.unlink()
            fresh_store = LocalStore(db_path=db_path)
            self.assertTrue(fresh_store.is_library_empty())
            self.assertTrue(fresh_store.has_local_backup())

            restored_count = fresh_store.restore_local_backup()
            self.assertEqual(restored_count, 4)
            self.assertFalse(fresh_store.is_library_empty())
            self.assertEqual(fresh_store.get_followed_artists(), [("UCart1", "Mor ve Ötesi")])
            self.assertEqual(len(fresh_store.get_blocked_artists()), 1)
            self.assertEqual(fresh_store.get_blocked_artists()[0][2], "Noise Artist")
            self.assertEqual([t.video_id for t in fresh_store.get_favorites()], ["fav_vid_1"])
            playlists = fresh_store.get_playlists()
            self.assertEqual(len(playlists), 1)
            self.assertEqual(playlists[0][1], "Yol Listesi")
            self.assertEqual(
                [t.video_id for t in fresh_store.get_playlist_tracks(playlists[0][0])],
                ["pl_vid_1"],
            )

            # Enforce 5 MiB cap on restore_local_backup() and has_local_backup()
            expected_backup.write_bytes(b"{" + b" " * (5 * 1024 * 1024 + 10) + b"}")
            self.assertFalse(fresh_store.has_local_backup())
            with self.assertRaises(ValueError):
                fresh_store.restore_local_backup()

    def test_frozen_data_path_and_update_preserves_data_dir(self) -> None:
        import shutil as _sh

        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / "YTM_Portable"
            app_dir.mkdir(parents=True, exist_ok=True)
            fake_exe = app_dir / "YTM_Terminal.exe"
            pe_bytes = b"MZ" + b"\x00" * 128
            good_sha = hashlib.sha256(pe_bytes).hexdigest()
            fake_exe.write_bytes(pe_bytes)

            # Frozen LocalStore must strictly resolve ./data/ beside sys.executable
            with mock.patch("ytm_backend.sys.frozen", True, create=True), \
                 mock.patch("ytm_backend.sys.executable", str(fake_exe)):
                frozen_store = LocalStore()
                self.assertEqual(
                    frozen_store.db_path.resolve(),
                    (app_dir / "data" / "ytm_terminal.db").resolve(),
                )
                self.assertEqual(
                    frozen_store.backup_path.resolve(),
                    (app_dir / "data" / "backups" / "ytm_library_backup.json").resolve(),
                )
                frozen_store.follow_artist("UCfroz1", "Frozen Artist")

            # Reject staging dir equal to or ancestor of exe/data dir
            with mock.patch("ytm_backend.subprocess.Popen") as m_popen:
                with self.assertRaises(RuntimeError):
                    apply_staged_windows_update(
                        app_dir,
                        fake_exe,
                        expected_sha256=good_sha,
                        target_exe=fake_exe,
                    )
                self.assertEqual(m_popen.call_count, 0)

            # Real temp staging dir leaves ./data/ and backup untouched
            stage_dir = Path(tempfile.mkdtemp(prefix="ytm_upd_test_"))
            staged_exe = stage_dir / "new.exe"
            staged_exe.write_bytes(pe_bytes)
            try:
                with mock.patch("ytm_backend.subprocess.Popen") as m_popen:
                    apply_staged_windows_update(
                        stage_dir,
                        staged_exe,
                        expected_sha256=good_sha,
                        target_exe=fake_exe,
                    )
                    self.assertEqual(m_popen.call_count, 1)
                    ps_env = m_popen.call_args.kwargs["env"]
                    self.assertEqual(Path(ps_env["YTM_STAGE_DIR"]).resolve(), stage_dir.resolve())
                    self.assertNotEqual(Path(ps_env["YTM_STAGE_DIR"]).resolve(), app_dir.resolve())
                    ps_cmd = m_popen.call_args.args[0][-1]
                    self.assertNotIn("ytm_terminal.db", ps_cmd.lower())
                    self.assertNotIn("backups", ps_cmd.lower())
                    self.assertTrue((app_dir / "data" / "ytm_terminal.db").is_file())
                    self.assertTrue(
                        (app_dir / "data" / "backups" / "ytm_library_backup.json").is_file()
                    )
            finally:
                _sh.rmtree(stage_dir, ignore_errors=True)


class PackageATests(unittest.TestCase):
    def test_loudness_db_filter_clamping_cache_and_ffplay_guard(self) -> None:
        # Filter conversion & clamping
        f_loud = loudness_db_to_volume_filter(4.25)
        self.assertEqual(f_loud, "volume=-4.25dB")
        self.assertIsNotNone(_LOUDNESS_FILTER_RE.fullmatch(f_loud))

        f_extreme = loudness_db_to_volume_filter(25.7)
        self.assertEqual(f_extreme, "volume=-12.00dB")
        self.assertIsNotNone(_LOUDNESS_FILTER_RE.fullmatch(f_extreme))

        for no_op in (
            None,
            0.0,
            -0.0,
            -4.5,
            0.001,
            float("nan"),
            float("inf"),
            float("-inf"),
            True,
            "not-a-number",
        ):
            self.assertIsNone(loudness_db_to_volume_filter(no_op))
        self.assertIsNone(loudness_db_to_volume_filter(6.0, enabled=False))

        # InnerTube parsing + bounded LRU cache + TTL
        backend = YtmBackend()
        self.assertEqual(
            YtmBackend._extract_loudness_db({"playerConfig": {"audioConfig": {"loudnessDb": 3.5}}}),
            3.5,
        )
        self.assertEqual(
            YtmBackend._extract_loudness_db(
                {"playerConfig": {"audioConfig": {"perceptualLoudnessDb": -2.25}}}
            ),
            -2.25,
        )
        self.assertIsNone(
            YtmBackend._extract_loudness_db(
                {"playerConfig": {"audioConfig": {"loudnessDb": float("nan")}}}
            )
        )
        self.assertIsNone(
            YtmBackend._extract_loudness_db(
                {"playerConfig": {"audioConfig": {"loudnessDb": True}}}
            )
        )

        # Populated during _resolve_via_innertube
        fake_resp = mock.Mock(status_code=200)
        fake_resp.json.return_value = {
            "playabilityStatus": {"status": "OK"},
            "playerConfig": {"audioConfig": {"loudnessDb": 5.125}},
            "streamingData": {
                "adaptiveFormats": [
                    {
                        "mimeType": 'audio/webm; codecs="opus"',
                        "bitrate": 160000,
                        "url": "https://rr1---sn.googlevideo.com/videoplayback?c=VISIONOS&itag=251",
                    }
                ]
            },
        }
        with mock.patch.object(backend._http, "post", return_value=fake_resp):
            url = backend.resolve_audio_url("loudVid_01", low_data=False)
            self.assertIn("itag=251", url)
        self.assertAlmostEqual(backend.get_audio_loudness_db("loudVid_01"), 5.125)

        # TTL expiry
        with backend._cache_lock:
            backend._loudness_cache["loudVid_01"] = (5.125, 0.0)
        self.assertIsNone(backend.get_audio_loudness_db("loudVid_01"))

        # LRU 50 cap
        for i in range(_STREAM_CACHE_MAX_ENTRIES + 12):
            backend._put_cached_loudness_db(f"lvid_{i:04d}", float(i))
        self.assertEqual(len(backend._loudness_cache), _STREAM_CACHE_MAX_ENTRIES)
        self.assertIsNone(backend.get_audio_loudness_db("lvid_0000"))
        self.assertEqual(
            backend.get_audio_loudness_db(f"lvid_{_STREAM_CACHE_MAX_ENTRIES + 11:04d}"),
            float(_STREAM_CACHE_MAX_ENTRIES + 11),
        )

        # ffplay safe -af + injection rejection
        player = AudioPlayerProcess()
        fake_proc = mock.Mock()
        fake_proc.poll.return_value = None
        fake_proc.wait.return_value = 0
        good_url = "https://rr1---sn.googlevideo.com/videoplayback?c=VISIONOS"
        with mock.patch("ytm_backend.find_ffplay", return_value="ffplay.exe"), \
             mock.patch("ytm_backend.subprocess.Popen", return_value=fake_proc) as m_popen:
            player.play_url(good_url, volume_filter="volume=-4.25dB")
            cmd = m_popen.call_args.args[0]
            af_idx = cmd.index("-af")
            self.assertEqual(cmd[af_idx + 1], "volume=-4.25dB")
            player.stop()

            player.play_url(good_url, volume_filter=None)
            self.assertNotIn("-af", m_popen.call_args.args[0])
            player.stop()

        for bad_af in (
            "volume=-4.25dB,anull",
            "volume=-4dB",
            "volume=4.25dB;calc",
            "-i evil",
            "volume=-4.25dB\r\n",
            "volume=-123.45dB",
        ):
            with self.assertRaises(ValueError):
                player.play_url(good_url, volume_filter=bad_af)

        # Preference persistence
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "loud.db")
            self.assertTrue(store.get_bool_pref(PREF_LOUDNESS_NORMALIZATION_ENABLED, default=True))
            store.set_bool_pref(PREF_LOUDNESS_NORMALIZATION_ENABLED, False)
            self.assertFalse(store.get_bool_pref(PREF_LOUDNESS_NORMALIZATION_ENABLED, default=True))

    def test_extract_youtube_video_id_strict_allowlist(self) -> None:
        valid_cases = [
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("https://youtube.com/watch?v=dQw4w9WgXcQ&list=PL12345", "dQw4w9WgXcQ"),
            ("https://music.youtube.com/watch?v=aqz-KE-bpKQ&si=xyz", "aqz-KE-bpKQ"),
            ("https://m.youtube.com/watch?v=abc_DEF-12", "abc_DEF-12"),
            ("https://youtu.be/dQw4w9WgXcQ?t=42", "dQw4w9WgXcQ"),
            ("https://www.youtube.com/shorts/dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("https://www.youtube.com/live/dQw4w9WgXcQ?feature=share", "dQw4w9WgXcQ"),
            ("  https://music.youtube.com/watch?v=dQw4w9WgXcQ  ", "dQw4w9WgXcQ"),
        ]
        for raw, expected in valid_cases:
            self.assertEqual(extract_youtube_video_id(raw), expected, msg=raw)

        invalid_cases = [
            None,
            "",
            "Mor ve Ötesi - Bir Derdim Var",
            "http://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "ftp://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "javascript:alert(1)",
            "https://user:pass@www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://evil.example.com/watch?v=dQw4w9WgXcQ",
            "https://youtube.com.evil.com/watch?v=dQw4w9WgXcQ",
            "https://www.youtube.com:8443/watch?v=dQw4w9WgXcQ",
            "https://www.youtube.com/watch?v=short",
            "https://www.youtube.com/watch?v=bad&extra=1",
            "https://www.youtube.com/watch?v=bad!chars",
            "https://youtu.be/ab",
            "https://youtu.be/dQw4w9WgXcQ\r\nInjected",
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ extra",
            "https://www.youtube.com/playlist?list=PL12345",
        ]
        for bad in invalid_cases:
            self.assertIsNone(extract_youtube_video_id(bad), msg=repr(bad))

    def test_repeat_mode_helpers_and_pref(self) -> None:
        self.assertEqual(normalize_repeat_mode(None), "off")
        self.assertEqual(normalize_repeat_mode("invalid"), "off")
        self.assertEqual(normalize_repeat_mode(" ALL "), "all")
        self.assertEqual(next_repeat_mode("off"), "all")
        self.assertEqual(next_repeat_mode("all"), "one")
        self.assertEqual(next_repeat_mode("one"), "off")
        with tempfile.TemporaryDirectory() as tmp:
            store = LocalStore(db_path=Path(tmp) / "rep.db")
            store.set_pref(PREF_REPEAT_MODE, "one")
            self.assertEqual(normalize_repeat_mode(store.get_pref(PREF_REPEAT_MODE)), "one")

    def test_shuffle_upcoming_queue_dedup_and_blocked_filter(self) -> None:
        import random as _random

        t0 = Track("vid_000", "Current", "Good", 180, artist_id="UCgood")
        t1 = Track("vid_001", "Next 1", "Good", 180, artist_id="UCgood")
        t2 = Track("vid_002", "Next 2", "Other", 180, artist_id="UCother")
        t_dup_prefix = Track("vid_000", "Dup Current", "Good", 180, artist_id="UCgood")
        t_dup_up = Track("vid_001", "Dup Next 1", "Good", 180, artist_id="UCgood")
        t_empty = Track("   ", "Blank ID", "Good", 180, artist_id="UCgood")
        t_blk = Track("vid_999", "Blocked Collab", "Good & Bad Artist", 180, artist_id="UCgood")

        queue = [t0, t_dup_prefix, t1, t_dup_up, t_empty, t_blk, t2]
        orig_ids = [t.video_id for t in queue]
        blocked_gen = (x for x in [("key1", "UCbad", "Bad Artist")])

        new_q, count = shuffle_upcoming_queue(
            queue,
            0,
            rng=_random.Random(9),
            blocked_artists=blocked_gen,
            deduplicate=True,
        )
        self.assertEqual(count, 2)
        self.assertEqual(new_q[0].video_id, "vid_000")
        self.assertEqual({t.video_id for t in new_q[1:]}, {"vid_001", "vid_002"})
        self.assertEqual([t.video_id for t in queue], orig_ids)

        # Even when <= 1 upcoming track remains after scrubbing, dup/blocked are removed
        short_q = [t0, t_dup_prefix, t_blk, t1]
        cleaned_short, cnt_short = shuffle_upcoming_queue(
            short_q,
            0,
            blocked_artists=[("UCbad", "Bad Artist")],
            deduplicate=True,
        )
        self.assertEqual(cnt_short, 0)
        self.assertEqual([t.video_id for t in cleaned_short], ["vid_000", "vid_001"])

        # Idle queue scrubs duplicates & blocked tracks before shuffling
        idle_q, cnt_idle = shuffle_upcoming_queue(
            queue,
            -1,
            rng=_random.Random(5),
            blocked_artists=["Bad Artist"],
            deduplicate=True,
        )
        self.assertEqual(cnt_idle, 3)
        self.assertEqual({t.video_id for t in idle_q}, {"vid_000", "vid_001", "vid_002"})


if __name__ == "__main__":
    unittest.main()
