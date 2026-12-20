# YTM Terminal (`v1.3.1+6`)

Saf **`#000000` AMOLED** tasarımlı, reklamsız, düşük pil tüketimli **YouTube & YouTube Music** oynatıcısı (Android Flutter + taşınabilir Windows PyQt5/PyInstaller).

## Ekran Görüntüleri

| Keşfet (`v1.3.1`) | Sanatçı Profili | Arama & Oynatma | Şimdi Çalıyor |
| :---: | :---: | :---: | :---: |
| ![Keşfet](docs/screenshots/discover.png) | ![Sanatçı Profili](docs/screenshots/artist_profile.png) | ![Arama ve Oynatma](docs/screenshots/search_playing.png) | ![Şimdi Çalıyor](docs/screenshots/now_playing.png) |

## Öne Çıkan Özellikler
- **Canlı Keşfet:** Yeni Çıkanlar, Trendler, Popüler & Yeni Sanatçılar ve tür/mod filtreleri.
- **Sanatçı Takip & Engelleme:** Düet/iş birliği destekli engelleme (`feat.`, `ft.`, `&`, `,`, `ve`, `x`), `Engelli` sekmesi ve tek dokunuşla geri alma.
- **Sade Hover / Basılı Tut Arayüzü:** Şarkı ve sanatçı işlemleri üzerine gelince, basılı tutunca veya sağ tıkla açılır.
- **Güvenli Google Eşitleme:** Yalnızca `drive.appdata`, OAuth 2.0 PKCE (`S256`), Android Keystore AES-256-GCM / Windows DPAPI ve isteğe bağlı E2E parola şifrelemesi.
- **Tek Dokunuşla Güncelleme:** Açılışta sessiz kontrol, ABI seçimi, SHA-256 doğrulama ([GUNCELLEME_REHBERI.md](GUNCELLEME_REHBERI.md)).

## Derleme
- **Android:** `flutter build apk --release --split-per-abi`
- **Windows Taşınabilir:** `cd windows_tui && python build_portable.py`
