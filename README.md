# YTM Terminal (`v1.3.1+6`)

Saf **`#000000` AMOLED** tasarımlı, reklamsız, düşük pil tüketimli **YouTube & YouTube Music** oynatıcısı — hem **Android** (Flutter) hem de **taşınabilir Windows** (Python + PyQt5 / PyInstaller) için.

> **Not:** Bu depo `yt-dlp/yt-dlp` çatallaması (fork) üzerine kuruludur. Orijinal `yt-dlp` kaynak kodları korunmuştur; orijinal belgeler için [README_YTDLP.md](README_YTDLP.md) dosyasına bakın. **YTM Terminal** kaynak kodları [`ytm_terminal/`](ytm_terminal/) klasöründedir.

---

## Ekran Görüntüleri

| Keşfet (`v1.3.1`) | Sanatçı Profili & Engelleme | Arama & Aktif Oynatma | Şimdi Çalıyor |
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
  - Ayrıca Wi-Fi (LAN) PIN, GitHub Private Gist ve JSON yedekleme/içe aktarma desteği.
- **Kesintisiz Android Ses Motoru:** `InnerTubePlayerExtractor` (`VISIONOS` → `ANDROID_VR` öncelikli, çift noktalı doğrulama) ve `512 KB` parçalı yerel `LocalStreamProxy` ile `Source error` / `403` sorunları giderildi. Arka plan oynatma, bildirim kontrolleri ve otomatik radyo (`Up Next`) desteklenir.
- **Kolay Güncelleme (`v1.3.1+6`):** Açılışta sessiz sürüm kontrolü, cihaza uygun ABI APK seçimi, **SHA-256** ve ZIP/APK başlık doğrulaması, doğrudan APK/LAN bağlantısı kurulumu ve GitHub Actions otomatik sürüm iş akışı ([GUNCELLEME_REHBERI.md](ytm_terminal/GUNCELLEME_REHBERI.md)).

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
Taşınabilir paket (`YTM_Terminal.exe` + `ffplay.exe`) `ytm_terminal/windows_tui/dist_portable/` altında oluşturulur. Veriler `./data/ytm_terminal.db` ve DPAPI korumalı `./data/google_sync.dpapi` içinde tutulur.

---

## Güvenlik Özeti

| Katman | Uygulama |
| :--- | :--- |
| Google OAuth Kapsamı | Yalnızca `https://www.googleapis.com/auth/drive.appdata` |
| OAuth Akışı | Sistem tarayıcısı + Authorization Code + PKCE (`S256`) + `state` CSRF |
| Token Saklama | Android Keystore AES-256-GCM / Windows DPAPI |
| İsteğe Bağlı E2E | PBKDF2-HMAC-SHA256 + HMAC-SHA256-CTR (Encrypt-then-MAC) |
| Bağlantı Kesme | `oauth2.googleapis.com/revoke` + yerel kasa temizleme |
| APK Güncelleme | HTTPS (veya yerel LAN) + ZIP/PK kontrolü + SHA-256 doğrulama |

---

## Dizin Yapısı

```text
├── docs/screenshots/               # Uygulama ekran görüntüleri
├── ytm_terminal/
│   ├── lib/                        # Flutter Android uygulaması
│   ├── android/                    # Android native (Keystore & APK yükleyici)
│   ├── test/                       # 51 Flutter birim & widget testi
│   ├── windows_tui/                # Taşınabilir Windows (PyQt5 + PyInstaller)
│   ├── .github/workflows/release.yml
│   ├── DESIGN.md
│   └── GUNCELLEME_REHBERI.md
├── yt_dlp/                         # Orijinal yt-dlp fork dosyaları
└── README_YTDLP.md                 # Orijinal yt-dlp README
```
