# Güvenlik Politikası / Security Policy

## Desteklenen Sürümler / Supported Versions

| Sürüm | Durum |
| --- | --- |
| `v1.5.0+12` | Destekleniyor (güncel) / Supported |
| `< v1.5.0` | Desteklenmiyor — lütfen güncelleyin / Unsupported |

---

## Güvenlik Açığı Bildirimi (Türkçe)

Bir güvenlik açığı tespit ettiğinizde **lütfen herkese açık GitHub Issue açmayın**.

1. Depoda **Security → Advisories → Report a vulnerability** (GitHub Private Vulnerability Reporting) üzerinden özel olarak bildirin.
2. Özel bildirim kanalı aktif değilse, depo sahibiyle GitHub profili üzerinden doğrudan iletişime geçerek şifreli/özel bir kanal talep edin.
3. Raporunuzda şunları eklemeye çalışın:
   - Etkilenen platform (Android Flutter / Windows `YTM_Terminal.exe` / CI iş akışı) ve sürüm (`v1.5.0+12`)
   - Yeniden üretim adımları veya minimal PoC
   - Beklenen risk / etki

---

## Uygulanan Güvenlik Kontrolleri

- **OAuth 2.0 & En Az Yetki (Least Privilege):**
  - Google Eşitleme yalnızca `https://www.googleapis.com/auth/drive.appdata` kapsamını (gizli uygulama klasörü) ister; genel Drive, Gmail veya YouTube erişimi istenmez.
  - RFC 7636 PKCE (`S256`) ve sabit zamanlı (constant-time) `state` CSRF doğrulaması kullanılır.
  - Yerel geri çağırım (`127.0.0.1`) yalnızca sistem tarayıcısı akışında geçici olarak açılır, HTML çıktısı kaçışlanır (escape) ve `Content-Security-Policy` başlığı gönderilir.
  - Bağlantı kesildiğinde `https://oauth2.googleapis.com/revoke` uç noktası çağrılır ve yerel kasa temizlenir.
- **Güvenli Anahtar ve Belirteç (Token) Saklama:**
  - **Android:** `ytm_secure_vault` içinde **Android Keystore AES-256-GCM** (rastgele IV, 128-bit doğrulama etiketi) ile şifrelenir; `android:allowBackup="false"` ve yedekleme hariç tutma kuralları uygulanır.
  - **Windows:** Taşınabilir `./data/google_sync.dpapi` dosyasında geçerli kullanıcı kapsamlı **Windows DPAPI** (`CryptProtectData` / `CryptUnprotectData`) ile atomik olarak saklanır.
  - OAuth belirteçleri düz metin olarak SQLite veritabanına yazılmaz.
- **İsteğe Bağlı Uçtan Uca (E2E) Şifreleme:**
  - Kullanıcı parola tanımladığında bulut verisi istemci tarafında `PBKDF2-HMAC-SHA256` (100.000 iterasyon), ayrılmış şifreleme/MAC alt anahtarları, `HMAC-SHA256-CTR` ve çözme öncesi sabit zamanlı **Encrypt-then-MAC** (`HMAC-SHA256`) ile korunur.
  - Her şifrelemede rastgele 16 baytlık salt ve nonce kullanılır; parola ayarlıyken düz metin/şifresiz paket (downgrade) reddedilir.
- **Güncelleme ve Bütünlük Doğrulama (SHA-256):**
  - Android güncelleyici ABI'ye uygun APK seçer, HTTPS zorunlu kılar (yönlendirmelerde `https -> http` düşüşünü engeller), ZIP/APK (`PK`) başlığını ve **SHA-256** özetini doğrular.
  - GitHub Releases güncellemelerinde SHA-256 doğrulaması fail-closed (özet yoksa/uyuşmuyorsa kurulum durdurulur) olarak çalışır; bozuk dosyalar silinir.
  - Android `FileProvider` yalnızca uygulama önbelleğindeki `updates/` alt klasörüyle sınırlandırılır ve kurulumdan önce paket adı doğrulanır.
  - Windows taşınabilir derlemelerinde `SHA256SUMS.txt` üretilir.
- **Ağ, Depolama ve Girdi Sertleştirme:**
  - Tüm SQLite sorguları parametrelidir (SQL enjeksiyonuna karşı korumalı).
  - Tüm harici API çağrılarında TLS sertifika doğrulaması etkindir.
  - `LocalStreamProxy` yalnızca `127.0.0.1` loopback arayüzüne bağlanır (oturum token'ı, `Host` kontrolü, `nosniff`, HTTPS-only upstream allowlist).
  - SponsorBlock sorgularında **k-anonymity** uygulanır (yalnızca SHA-256'nın ilk 4 hex karakteri gönderilir, `64 KB` sınır); çevrimdışı ses önbelleği `^[A-Za-z0-9_-]{6,32}$` ve symlink/dizin kısıtlamasıyla korunur (`60 MiB`/dosya); LRCLIB şarkı sözleri istek üzerine ve `512 KB` sınırıyla alınır.
  - Android `ACTION_VIEW`/`ACTION_SEND` linkleri ve arama çubuğu URL yapıştırma sıkı `https://` YouTube host allowlist + `videoId` doğrulamasından geçer; SAF yedek seçici `5 MiB` ile sınırlıdır; `ffplay` `-af volume=...dB` parametresi sıkı regex doğrulamasından geçer.
  - GitHub Actions iş akışı en az yetki (`contents: read` varsayılan, ayrı yayınlama işi için `contents: write`), `persist-credentials: false`, `timeout-minutes`, sabitlenmiş `windows_tui/requirements.txt`, release tag fail-closed imza kapısı ve `apksigner` doğrulaması içerir; tüm üçüncü parti action'lar commit SHA ile sabitlenmiştir.

---

## Bilinen Sınırlamalar / Known Limitations

1. **Yalnızca Güvenilir LAN'da HTTP Eşitleme (Trusted-LAN-Only):**
   - Yerel Wi-Fi eşitlemesi ve `python -m http.server` ile APK paylaşımı **şifresiz HTTP** kullanır. Yalnızca güvendiğiniz ev/özel ağlarda kullanın, işlem bitince sunucuyu hemen kapatın ve mümkünse HTTPS veya SHA-256 doğrulaması kullanın.
2. **Android Release Keystore İmzalama (CI):**
   - Yerel geliştirici derlemeleri özel keystore yoksa Android debug anahtarına düşebilir. Üretim sürümleri için GitHub Secrets üzerinde `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` ve `ANDROID_KEY_PASSWORD` tanımlanmalıdır (bkz. [GUNCELLEME_REHBERI.md](ytm_terminal/GUNCELLEME_REHBERI.md)).
3. **Windows İkili İmzalama (Authenticode):**
   - Taşınabilir `YTM_Terminal.exe` dosyaları henüz Authenticode kod imzalama sertifikasıyla imzalanmamaktadır; indirdiğiniz dosyanın bütünlüğünü `SHA256SUMS.txt` ile doğrulayın.
4. **İsteğe Bağlı E2E Parolası:**
   - Google Eşitleme'de E2E parolası boş bırakılırsa veri `drive.appdata` içinde TLS + Google hesap erişim kontrolü ve SHA-256 bütünlük özetiyle korunur, ancak istemci taraflı şifrelenmez. Tam gizlilik için güçlü bir E2E parolası belirleyin.
5. **Android Şifresiz Trafik Kısıtı:**
   - `network_security_config.xml` genel şifresiz HTTP trafiğini kapatır (yalnızca loopback varsayılan olarak açıktır). Doğrudan LAN üzerinden `http://` APK denemeleri güvenlik nedeniyle engellenebilir; HTTPS kullanılması önerilir.

---

## English Summary

- **Supported Version:** `v1.5.0+12` (older releases are unsupported).
- **Reporting:** Do not open public issues for security vulnerabilities. Please report privately via GitHub **Security Advisories (Report a vulnerability)**.
- **Implemented Controls:** Least-privilege Google OAuth (`drive.appdata` only) with RFC 7636 PKCE (`S256`), constant-time CSRF `state`, revocation on disconnect; Android Keystore `AES-256-GCM` (`allowBackup="false"`) and Windows DPAPI storage; optional cross-platform E2E encryption (`PBKDF2-HMAC-SHA256` + `HMAC-SHA256-CTR` + Encrypt-then-MAC with downgrade protection); fail-closed SHA-256 update verification and confined `FileProvider`; parameterized SQLite queries, strict TLS verification, and least-privilege SHA-pinned CI workflow.
- **Known Limitations:** LAN sync and `python -m http.server` use plaintext HTTP (trusted LAN only, stop immediately after use); production Android signing requires configuring `ANDROID_KEYSTORE_*` CI secrets; portable Windows `.exe` builds are not yet Authenticode-signed (verify via `SHA256SUMS.txt`); omitting the optional E2E passphrase stores JSON in `drive.appdata` without client-side encryption.
