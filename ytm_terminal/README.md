# YTM Terminal (`v1.5.0+12`)

Saf **`#000000` AMOLED** tasarımlı, reklamsız, düşük pil tüketimli **YouTube & YouTube Music** oynatıcısı (Android Flutter + taşınabilir Windows PyQt5/PyInstaller).

## İndir (GitHub Releases)

En güncel hazır derlemeleri **[GitHub Releases](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest)** sayfasından indirebilirsiniz:

- **Android:**
  - `app-arm64-v8a-release.apk` — modern telefonlar *(önerilen)*
  - `app-armeabi-v7a-release.apk` — eski 32-bit cihazlar
  - `app-x86_64-release.apk` — emülatörler
- **Windows:**
  - `YTM_Terminal.exe` — taşınabilir tek dosya *(ses çıkışı için `ffplay.exe` aynı klasörde veya `PATH` içinde olmalıdır)*
- **Doğrulama:** `SHA256SUMS.txt` (tüm dosyalar), `SHA256SUMS-android.txt`, `SHA256SUMS-windows.txt` ve tekil `.sha256` dosyaları.

> **⚠ İmzalama Notu (Önemli):** GitHub depo ayarlarında `ANDROID_KEYSTORE_*` gizli anahtarları (`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`) tanımlanana kadar CI üzerinden üretilen APK'lar her derlemede yeni bir geçici debug anahtarıyla imzalanır. Bu durum Android'de doğrudan üzerine kurulumu engeller (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`) ve kaldırma/yeniden kurma gerektirir. **Uygulamayı kaldırmadan sorunsuz Android güncellemeleri için GitHub Secrets altında kalıcı `ANDROID_KEYSTORE_*` anahtarlarını mutlaka tanımlayın.**

## Ekran Görüntüleri

| Keşfet (`v1.3.2`) | Sanatçı Profili | Arama & Oynatma | Şimdi Çalıyor |
| :---: | :---: | :---: | :---: |
| ![Keşfet](docs/screenshots/discover.png) | ![Sanatçı Profili](docs/screenshots/artist_profile.png) | ![Arama ve Oynatma](docs/screenshots/search_playing.png) | ![Şimdi Çalıyor](docs/screenshots/now_playing.png) |

## Öne Çıkan Özellikler
- **Canlı Keşfet:** Yeni Çıkanlar, Trendler, Popüler & Yeni Sanatçılar ve tür/mod filtreleri.
- **Sanatçı Takip & Engelleme:** Düet/iş birliği destekli engelleme (`feat.`, `ft.`, `&`, `,`, `ve`, `x`), `Engelli` sekmesi ve tek dokunuşla geri alma.
- **Sade Hover / Basılı Tut Arayüzü:** Şarkı ve sanatçı işlemleri üzerine gelince, basılı tutunca veya sağ tıkla açılır.
- **Güvenli Google Eşitleme:** Yalnızca `drive.appdata`, OAuth 2.0 PKCE (`S256`), Android Keystore AES-256-GCM / Windows DPAPI ve isteğe bağlı E2E parola şifrelemesi.
- **Hızlı Şarkı Başlangıcı (`v1.3.2+7`):** Kalıcı `keep-alive` bağlantılar, yapışkan `InnerTube` istemci seçimi (`VISIONOS` → `ANDROID_VR`), paralel aralık yoklaması, `chunk-0` RAM önbelleği / sonraki şarkı ön yüklemesi (prefetch) ve optimize edilmiş `ffplay` bayrakları.
- **Ses Kalitesi & Codec Rozeti (`v1.3.3+8`):** Opus 160k / AAC kalite öncelikli akış sıralaması ve aktif codec rozeti.
- **Düşük RAM / CPU / Pil (`v1.3.3+8`):** `maxBufferDuration: 35s`, yalıtılmış `positionListenable` + `RepaintBoundary`, `ffplay -vn -sn -dn -threads 1` ve boşta kalma (idle) zamanlayıcısı.
- **Ek Güvenlik Korumaları (`v1.3.3+8`):** `expectedSha256` regex doğrulaması, symlink kontrolü ve `ffplay` URL / User-Agent enjeksiyon koruması.
- **Tüm Listelerde `Karıştır`:** Keşfet, Arama, Sanatçı Profili, Takip Edilenler, Beğenilenler, Çalma Listesi, Sıra ve Şimdi Çalıyor / Mini Oynatıcı (tekilleştirilmiş, engelli-filtreli, CSPRNG Fisher-Yates).
- **Paket A (`v1.4.0+11`):** Tekrar Modu (`Kapalı / Liste / Tek`), Uyku Zamanlayıcısı (`15/30/45/60 dk / Şarkı Sonu`), `loudnessDb` otomatik ses dengeleme, YouTube link yakalama/yapıştırıp çalma (sıkı host + `videoId` doğrulamalı), Android SAF yedek seçici ve sabitlenmiş `windows_tui/requirements.txt`.
- **Paket B (`v1.5.0+12`):** Gizlilik dostu **SponsorBlock** (4-hex k-anonymity, `Kapalı / Sor / Otomatik`), sınırlı LRU **Çevrimdışı Ses Önbelleği** (ham Opus/M4A, `0/200/500/1024 MB`, traversal/symlink korumalı) ve istek üzerine **`LRCLIB`** monospace senkronize şarkı sözleri.
- **Veri Koruma & Otomatik Yedekleme (`v1.3.4+9`):** Kurulum öncesi **APK imza uyuşmazlığı uyarısı** (`checkApkSignatureMatch`), token/şifre **içermeyen** otomatik yerel kütüphane yedeği ve tek dokunuşla geri yükleme şeridi (Android: `Downloads/YTM_Terminal/ytm_library_backup.json`; Windows: atomik `data/backups/ytm_library_backup.json`).
- **Doğrudan Otomatik Güncelleme (`v1.3.2+7`):** `CagatayKoroglu/Amoled-Player-yt-dlp` deposundan 6 saatlik otomatik kontrol, arka planda fail-closed SHA-256 doğrulamalı indirme ve tek dokunuşla **`Güncelle`** şeridi ([GUNCELLEME_REHBERI.md](GUNCELLEME_REHBERI.md)).

## Güvenlik
Ayrıntılı güvenlik politikası, uygulanan kontroller ve bilinen sınırlamalar için [SECURITY.md](SECURITY.md) dosyasına bakın.
- **OAuth & Kasa:** Yalnızca `drive.appdata` kapsamı, OAuth 2.0 PKCE (`S256`), CSRF `state` doğrulaması, Android Keystore (`AES-256-GCM`, `allowBackup="false"`) ve Windows DPAPI.
- **Şifreleme & Doğrulama:** İsteğe bağlı E2E şifreleme (`PBKDF2-HMAC-SHA256` + `HMAC-SHA256-CTR` + Encrypt-then-MAC, downgrade korumalı) ve GitHub Releases için fail-closed SHA-256 güncelleme doğrulaması.
- **Yerel Ağ Uyarısı:** LAN eşitleme ve yerel HTTP APK sunucusu (`python -m http.server`) şifresizdir; yalnızca güvenilir ağlarda kullanıp işlem bitince durdurun.

## Derleme ve Testler
- **Android:** `flutter build apk --release --split-per-abi`
- **Windows Taşınabilir:** `cd windows_tui; python build_portable.py` (çıktı: `dist_portable\YTM_Terminal.exe` + `SHA256SUMS.txt`)
- **Testler & Analiz:**
  - Flutter: `flutter analyze` ve `flutter test` (**144** Flutter birim & widget testi)
  - Windows: `cd windows_tui; python -m unittest test_backend.py -v` (**42** Windows birim testi)
