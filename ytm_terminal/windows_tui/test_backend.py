import json
import os
import sys
import tempfile
import unittest
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from google_sync import (
    SCOPE_APP_DATA,
    SCHEMA_VERSION,
    SYNC_FILE_NAME,
    DpapiSecureVault,
    GoogleSyncService,
    InMemorySecureVault,
    build_authorization_uri,
    canonical_json,
    derive_code_challenge,
    generate_code_verifier,
    unwrap_payload,
    wrap_payload,
)
from ytm_backend import (
    APP_VERSION,
    LocalStore,
    Track,
    _merge_sync_payload,
    _normalize_github_repo,
    _parse_duration_text,
    compare_versions,
    is_newer_version,
    sync_with_google,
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
                            "videoId": "sync1",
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
                                    "videoId": "sync1",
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
        self.assertEqual(APP_VERSION, "1.3.1")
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
                    "videoId": "rem1",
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
                    video_id="loc1",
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


if __name__ == "__main__":
    unittest.main()
