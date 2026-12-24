# YTM Terminal (`v1.5.0+12`)

Saf **`#000000` AMOLED** tasarımlı, reklamsız, düşük pil tüketimli **YouTube & YouTube Music** oynatıcısı — hem **Android** (Flutter) hem de **taşınabilir Windows** (Python + PyQt5 / PyInstaller) için.

> **Not:** Bu depo `yt-dlp/yt-dlp` çatallaması (fork) üzerine kuruludur. Orijinal `yt-dlp` kaynak kodları korunmuştur; orijinal belgeler için [README_YTDLP.md](README_YTDLP.md) dosyasına bakın. **YTM Terminal** kaynak kodları [`ytm_terminal/`](ytm_terminal/) klasöründedir.

---

## İndir (GitHub Releases)

Her platform için dosyalar **[GitHub Releases](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest)** altında **ayrı ayrı** yayınlanır — APK isteyen doğrudan APK'yı, EXE isteyen doğrudan EXE'yi indirebilir:

| Platform | İndirme | Açıklama |
| :--- | :--- | :--- |
| **Android (Önerilen)** | [app-arm64-v8a-release.apk](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/app-arm64-v8a-release.apk) | Modern 64-bit telefonlar |
| **Android (Eski Cihaz)** | [app-armeabi-v7a-release.apk](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/app-armeabi-v7a-release.apk) | 32-bit Android cihazlar |
| **Android (Emülatör)** | [app-x86_64-release.apk](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/app-x86_64-release.apk) | x86_64 / Android emülatör |
| **Windows Taşınabilir** | [YTM_Terminal.exe](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/YTM_Terminal.exe) | Kurulumsuz tek dosya *(ses çıkışı için `ffplay.exe` aynı klasörde veya `PATH` içinde olmalıdır)* |

- **Doğrulama (SHA-256):** [SHA256SUMS.txt](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/SHA256SUMS.txt) (tüm dosyalar), [SHA256SUMS-android.txt](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/SHA256SUMS-android.txt), [SHA256SUMS-windows.txt](https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/releases/latest/download/SHA256SUMS-windows.txt) ve tekil `.sha256` dosyaları.

> **⚠ İmzalama Notu (Önemli):** GitHub depo ayarlarında `ANDROID_KEYSTORE_*` gizli anahtarları (`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`) tanımlanana kadar CI üzerinden üretilen APK'lar her derlemede yeni bir geçici debug anahtarıyla imzalanır. Bu durum Android'de doğrudan üzerine kurulumu engeller (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`) ve kaldırma/yeniden kurma gerektirir. **Uygulamayı kaldırmadan sorunsuz Android güncellemeleri için GitHub Secrets altında kalıcı `ANDROID_KEYSTORE_*` anahtarlarını mutlaka tanımlayın.**

---

## Ekran Görüntüleri

| Keşfet (`v1.3.2`) | Sanatçı Profili & Engelleme | Arama & Aktif Oynatma | Şimdi Çalıyor |
| :---: | :---: | :---: | :---: |
| ![Keşfet](docs/screenshots/discover.png) | ![Sanatçı Profili](docs/screenshots/artist_profile.png) | ![Arama ve Oynatma](docs/screenshots/search_playing.png) | ![Şimdi Çalıyor](docs/screenshots/now_playing.png) |

---

## Özellikler

- **Pure `#000000` AMOLED & Sade Arayüz:** Gereksiz animasyon, albüm kapağı indirme veya şişkin menüler yok. Şarkı ve sanatçı işlemleri **üzerine gelince (hover)**, **basılı tutunca** ve **sağ tıkla** açılır.
- **Canlı Keşfet Sayfası:** Giriş gerektirmeden doğrudan YouTube Music `FEmusic_explore` ve `FEmusic_charts` üzerinden **Yeni Çıkanlar**, **Trendler & Hit Şarkılar** ve **Popüler & Yeni Sanatçılar** (`Tümü`, `Türkçe Pop`, `Türkçe Rap`, `Türkçe Rock`, `Alternatif`, `Elektronik`, `Akustik`, `Global Hit`, `Chill`).
- **Sanatçı Takip & Profil:** Arama sonuçlarında sanatçılar üstte görünür; profilde `Son Şarkılar`, `Popüler` ve `Tümü` sekmeleri vardır. Takip edilen sanatçıların en son şarkıları tek akışta listelenir.
- **Sanatçı Engelleme (Düet Destekli):** İstemediğiniz sanatçıları şarkı menüsünden veya sanatçı profilinden engelleyebilirsiniz (`feat.`, `ft.`, `&`, `,`, `ve`, `x` iş birlikleri dahil). Keşfet, Öneriler, Arama, Radyo ve Sıra listelerinden otomatik gizlenir; `Sanatçılar → Engelli` sekmesinden yönetilebilir.
- **Güvenli Çapraz Platform Eşitleme (Telefon ↔ PC):**
  - **Google Hesabı (`drive.appdata`):** Yalnızca yalıtılmış uygulama klasörü izni istenir (Drive dosyalarınıza, Gmail'inize veya YouTube geçmişinize **erişilmez**). OAuth 2.0 **PKCE (`S256`)** + `state` CSRF koruması, Android'de **Keystore AES-256-GCM**, Windows'ta **DPAPI**, isteğe bağlı uçtan uca (E2E) parola şifreleme ve tek dokunuşla yetki iptali (`revoke`).
  - Ayrıca isteğe bağlı Wi-Fi (LAN) 6 haneli PIN, GitHub Private Gist ve JSON yedekleme/içe aktarma desteği.
- **Kesintisiz Android Ses Motoru:** `InnerTubePlayerExtractor` (`VISIONOS` → `ANDROID_VR` öncelikli, çift noktalı doğrulama) ve `512 KB` parçalı yerel `LocalStreamProxy` ile `Source error` / `403` sorunları giderildi. Arka plan oynatma, bildirim kontrolleri ve otomatik radyo (`Up Next`) desteklenir.
- **Hızlı Şarkı Başlangıcı (`v1.3.2+7`):** Kalıcı `keep-alive` bağlantılar, yapışkan (sticky) `InnerTube` istemci seçimi (`VISIONOS` → `ANDROID_VR`), paralel aralık yoklaması (probe), `LocalStreamProxy` `chunk-0` RAM önbelleği / bir sonraki şarkı ön yüklemesi (prefetch) ve optimize edilmiş `ffplay` bayrakları.
- **Ses Kalitesi & Codec Rozeti (`v1.3.3+8`):** Opus 160k / AAC kalite öncelikli akış sıralaması ve arayüzde aktif codec rozeti.
- **Düşük RAM / CPU / Pil Tüketimi (`v1.3.3+8`):** `maxBufferDuration: 35s`, yalıtılmış `positionListenable` + `RepaintBoundary`, `ffplay -vn -sn -dn -threads 1` ve boşta kalma (idle) zamanlayıcısı.
- **Ek Güvenlik Korumaları (`v1.3.3+8`):** `expectedSha256` regex doğrulaması, symlink kontrolü ve `ffplay` URL / User-Agent enjeksiyon koruması.
- **Sanatçı Profili & Tüm Listelerde `Karıştır`:** Tüm oynatılabilir görünümlerde (Keşfet, Arama, Sanatçı Profili, Takip Edilenler, Beğenilenler, Çalma Listesi, Sıra, Şimdi Çalıyor / Mini Oynatıcı) tekilleştirilmiş, engelli-filtreli CSPRNG Fisher-Yates `Karıştır`.
- **Paket A (`v1.4.0+11`):**
  - **Tekrar Modu (`Kapalı / Liste / Tek`):** Android & Windows oynatıcılarda kalıcı döngü modu.
  - **Uyku Zamanlayıcısı:** `15 / 30 / 45 / 60 dk` veya `Şarkı Sonunda Dur` (hafif geri sayım, pil dostu).
  - **Otomatik Ses Dengeleme (`loudnessDb`):** InnerTube `loudnessDb` değeriyle parçalar arası ses sıçramalarını yumuşatma (Android `setVolume`, Windows sıkı doğrulanmış `ffplay -af volume=...dB`).
  - **YouTube Linkinden Doğrudan Çalma:** Android `Paylaş / Aç` intent yakalayıcı (`ACTION_VIEW` / `ACTION_SEND`, sıkı HTTPS + host allowlist + `videoId` doğrulaması) ve hem Android hem Windows arama çubuğuna link yapıştırıp çalma.
  - **Android SAF Yedek Seçici:** `ACTION_OPEN_DOCUMENT` (`5 MiB` sınır) ile kaldırma/yeniden kurma sonrası `ytm_library_backup.json` dosyasını tek dokunuşla geri yükleme.
  - **Sabitlenmiş Windows Bağımlılıkları:** `windows_tui/requirements.txt` ile tekrarlanabilir CI derlemesi.
- **Paket B (`v1.5.0+12`):**
  - **SponsorBlock (`music_offtopic` & `sponsor`):** Gizlilik dostu **k-anonymity** (SHA-256 yalnızca ilk 4 hex karakter gönderilir, `64 KB` sınır); `Kapalı / Sor (Atla) / Otomatik` modları (döngü korumalı).
  - **Çevrimdışı Ses Önbelleği (LRU):** Uygulamaya özel klasörde ham Opus/M4A önbellek (`Kapalı / 200 MB / 500 MB / 1 GB`), atomik `.part` yazım, `60 MiB`/dosya sınırı, symlink/traversal koruması ve çevrimdışı sıfır-veri oynatma (`-protocol_whitelist file`).
  - **Senkronize Şarkı Sözleri (`LRCLIB`):** İstek üzerine çalışan, saf `#000000` AMOLED monospace `.lrc` görünümü (`512 KB` sınır, düz metin yedeği, satıra dokunup sarma).
- **Veri Koruma & Otomatik Yedekleme (`v1.3.4+9`):**
  - Kurulum öncesi **APK imza uyuşmazlığı uyarısı** (`checkApkSignatureMatch`): yeni APK farklı bir anahtarla imzalanmışsa kurulumdan önce uyarır ve tek dokunuşla yedekleme sunar.
  - **Sıfır gizli bilgi içeren** otomatik yerel kütüphane yedeği ve tek dokunuşla geri yükleme şeridi (yalnızca favoriler, takip/engelli sanatçılar ve çalma listeleri; token, şifre veya DPAPI verisi içermez).
  - Android'de `Downloads/YTM_Terminal/ytm_library_backup.json` (kütüphane boşsa tek dokunuşla **`Geri Yükle`** şeridi); Windows'ta atomik `data/backups/ytm_library_backup.json` (`.exe` güncellemelerinde `./data/` korunur).
- **Doğrudan Otomatik Güncelleme (`v1.3.2+7`):** `CagatayKoroglu/Amoled-Player-yt-dlp` deposundan 6 saatlik otomatik sürüm kontrolü, arka planda **fail-closed SHA-256** doğrulamalı indirme ve tek dokunuşla **`Güncelle`** şeridi; ABI seçimi, ZIP/APK veya PE `MZ` başlık doğrulaması ve SHA-sabitlenmiş GitHub Actions sürüm iş akışı ([GUNCELLEME_REHBERI.md](ytm_terminal/GUNCELLEME_REHBERI.md)).

---

## Kurulum & Derleme

### Android (Flutter)
```bash
cd ytm_terminal
flutter pub get
flutter test
flutter build apk --release --split-per-abi
```
Çıktı APK'lar `ytm_terminal/build/app/outputs/flutter-apk/` altında oluşturulur (`arm64-v8a`, `armeabi-v7a`, `x86_64`).

### Windows Taşınabilir (Python 3.11 + PyQt5 + PyInstaller)
```bash
cd ytm_terminal/windows_tui
python -m unittest test_backend.py -v
python build_portable.py
```
Taşınabilir paket (`YTM_Terminal.exe` + `ffplay.exe` + `SHA256SUMS.txt`) `ytm_terminal/windows_tui/dist_portable/` altında oluşturulur. Veriler `./data/ytm_terminal.db`, atomik otomatik kütüphane yedeği `./data/backups/ytm_library_backup.json` ve DPAPI korumalı `./data/google_sync.dpapi` / `./data/app_secrets.dpapi` içinde tutulur.

---

## Güvenlik Özeti

Ayrıntılı güvenlik politikası, uygulanan kontroller ve bilinen sınırlamalar için [SECURITY.md](SECURITY.md) dosyasına bakın.

| Katman | Uygulama |
| :--- | :--- |
| Google OAuth Kapsamı | Yalnızca `https://www.googleapis.com/auth/drive.appdata` |
| OAuth Akışı | Sistem tarayıcısı + Authorization Code + PKCE (`S256`) + sabit zamanlı `state` CSRF + CSP kaçışlı geri çağırım |
| Token & Gizli Anahtar Saklama | OAuth belirteçleri ve `github_token` SQLite yerine Android Keystore AES-256-GCM / Windows DPAPI (`google_sync.dpapi`, `app_secrets.dpapi`) kasasında tutulur |
| Android Platform Sertleştirme | `android:allowBackup="false"`, hassas dosyaları hariç tutan yedekleme kuralları, genel şifresiz HTTP'yi kapatan `network_security_config.xml` (yalnızca loopback açık), `updates/` klasörüyle sınırlı `FileProvider` |
| İsteğe Bağlı E2E | `PBKDF2-HMAC-SHA256` + `HMAC-SHA256-CTR` (Encrypt-then-MAC) ve parola ayarlıyken düz metne düşmeyi (downgrade) reddetme |
| Bağlantı Kesme | `oauth2.googleapis.com/revoke` + yerel kasa ve Keystore temizleme |
| LAN Eşitleme (İsteğe Bağlı) | Varsayılan olarak kapalı (opt-in); 6 haneli CSPRNG PIN, başarısız denemelerde `429` kilitleme, boyut/eşzamanlılık sınırı (yalnızca güvenilir yerel ağlar için) |
| Akış & Medya Güvenliği | `LocalStreamProxy` oturum belirteci, `Host` doğrulaması ve yalnızca HTTPS allowlist upstream; `ffplay` `-protocol_whitelist` kısıtı |
| Güncelleme Bütünlüğü | Android ve Windows güncelleyicilerde HTTPS/allowlist zorunluluğu ve fail-closed **SHA-256** doğrulaması (Android'de ZIP/PK + paket adı kontrolü; Windows'ta PE `MZ` + `SHA256SUMS.txt`) |
| CI/CD İş Akışı | En az yetkili GitHub Actions (`contents: read`, ayrı yayınlama işi için `contents: write`), `persist-credentials: false`, `timeout-minutes` ve commit SHA ile sabitlenmiş action'lar |

---

## Dizin Yapısı

```text
├── .github/workflows/ytm-terminal-release.yml  # Aktif GitHub Actions sürüm iş akışı
├── docs/screenshots/               # Uygulama ekran görüntüleri
├── SECURITY.md                     # Güvenlik politikası ve uygulanan kontroller
├── ytm_terminal/
│   ├── lib/                        # Flutter Android uygulaması
│   ├── android/                    # Android native (Keystore & APK yükleyici)
│   ├── test/                       # 144 Flutter birim & widget testi
│   ├── windows_tui/                # Taşınabilir Windows (PyQt5 + PyInstaller, 42 Windows birim testi)
│   ├── .github/workflows/release.yml
│   ├── DESIGN.md
│   ├── GUNCELLEME_REHBERI.md
│   └── SECURITY.md
├── yt_dlp/                         # Orijinal yt-dlp fork dosyaları
└── README_YTDLP.md                 # Orijinal yt-dlp README
```
