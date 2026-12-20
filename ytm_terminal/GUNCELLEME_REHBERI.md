# YTM Terminal — Güncelleme ve Otomatik Sürüm Yayınlama Rehberi

Bu rehber, **YTM Terminal** uygulamasında güncellemelerin nasıl tek dokunuşla yapıldığını, GitHub Actions ile tek komutla nasıl otomatik sürüm yayınlandığını ve doğrudan APK / yerel ağ (LAN) üzerinden kurulum seçeneklerini açıklar.

---

## 1. Otomatik Güncelleme Rozeti ve Tek Dokunuşla Kurulum (Android)

Güncelleme penceresinden GitHub deponuzu (`kullanici/depo`) bir kez kaydettiğinizde:

1. **Açılışta Sessiz Kontrol:** Uygulama her açıldığında arka planda en son GitHub sürümünü sessizce kontrol eder (internet yoksa veya hata olursa kullanıcıyı rahatsız etmez).
2. **Yeşil Bildirim Rozeti:** Daha yeni bir sürüm yayınlandığında üst çubuktaki güncelleme butonunda yeşil bir bildirim noktası görünür.
3. **Cihaz Mimarisine Uygun APK Seçimi:** Uygulama telefonun işlemci mimarisini (`arm64-v8a`, `armeabi-v7a`, `x86_64`) otomatik algılar ve yalnızca cihazınıza uygun en küçük APK dosyasını seçer.
4. **Tek Dokunuşla Güvenli Kurulum:** **Tek Dokunuşla Güncelle** butonuna bastığınızda APK indirilir, geçerli APK/ZIP (`PK`) başlığı ve varsa **SHA-256** bütünlük özeti doğrulanır, ardından Android paket yükleyicisi otomatik açılır.
   - İlk seferde Android sizden **"Bilinmeyen uygulamaları yükle"** iznini açmanızı isteyebilir.
   - **Veri Koruma:** Güncelleme mevcut uygulamanın üzerine kurulur; favorileriniz, çalma listeleriniz ve ayarlarınız silinmez.

---

## 2. Tek Komutla Otomatik Sürüm Yayınlama (GitHub Actions)

Depoda hazır bulunan `.github/workflows/release.yml` iş akışı sayesinde yeni sürüm derleyip yayınlamak tek bir etiket (tag) göndermek kadar kolaydır:

1. Sürüm numarasını artırın:
   - `pubspec.yaml` içindeki `version` değerini güncelleyin (örn. `1.2.0+4`).
   - `lib/services/update_service.dart` içindeki `UpdateService.appVersion` değerini güncelleyin (örn. `'1.2.0'`).
   - (Windows da güncelleniyorsa) `windows_tui/ytm_backend.py` içindeki `APP_VERSION` değerini güncelleyin.
2. Değişiklikleri commit edip sürüm etiketi gönderin:

   ```bash
   git tag v1.2.0
   git push --tags
   ```

   *(Windows PowerShell için iki ayrı satırda `git tag v1.2.0` ve `git push --tags` çalıştırın.)*

3. **GitHub Actions Otomatik Çalışır:**
   - Java 17 ve Flutter `3.35.5` ortamını kurar.
   - `flutter test` ile tüm testleri çalıştırır.
   - `flutter build apk --release --split-per-abi` ile `arm64-v8a`, `armeabi-v7a` ve `x86_64` APK'larını derler.
   - Her APK için `.sha256` doğrulama dosyası üretir.
   - Tüm APK ve `.sha256` dosyalarını otomatik oluşturulan GitHub Release'e ekler.
4. Release yayınlandığı anda telefonlar yeni sürüm rozetini otomatik görür ve tek dokunuşla günceller!

> **İpucu:** Etiket göndermeden test derlemesi almak için GitHub → **Actions** → **Build & Release Android APKs** → **Run workflow** seçeneğini de kullanabilirsiniz.

---

## 3. Doğrudan APK Bağlantısı / Yerel Ağ (LAN) ile Güncelleme

GitHub Release oluşturmadan bilgisayarınızdan telefonunuza hızlıca yeni APK göndermek için:

1. Bilgisayarınızda APK'nın bulunduğu klasörde yerel bir HTTP sunucusu başlatın:
   ```powershell
   python -m http.server 8080
   ```
2. Uygulamadaki güncelleme penceresinde **Doğrudan APK Bağlantısı** alanına adresinizi yapıştırın:
   - Yerel Wi-Fi (LAN) örneği: `http://192.168.1.42:8080/app-arm64-v8a-release.apk`
   - Veya herhangi bir güvenilir HTTPS APK bağlantısı: `https://.../app-arm64-v8a-release.apk`
3. İndir ve yükle butonuna dokunun.

> **Güvenlik Politikası:** Genel internet adreslerinde düz `http://` bağlantıları güvenlik nedeniyle reddedilir. Yalnızca `https://` veya yerel ağ/loopback adresleri (`192.168.x.x`, `10.x.x.x`, `172.16-31.x.x`, `127.0.0.1`) kabul edilir. İndirilen dosya kurulumdan önce ZIP/APK (`PK`) başlığı ve sağlandıysa SHA-256 kontrolünden geçirilir; bozuk dosyalar otomatik silinir.

---

## 4. Windows (`YTM_Terminal.exe`) Uygulama İçi Güncelleme

> **Not:** Otomatik `.exe` değiştirme özelliği yalnızca derlenmiş taşınabilir `YTM_Terminal.exe` dosyasında çalışır.

1. Masaüstü uygulamasında güncelleme penceresini açıp `kullanici/depo` bilgisini girin (bir kez kaydedilir).
2. **Kontrol Et** → yeni sürümde `YTM_Terminal.exe` bulunduğunda **İndir ve Güncelle** butonuna tıklayın.
3. Yeni `.exe` indirilir, uygulama kapanır, mevcut `YTM_Terminal.exe` güncellenir ve yeni sürüm otomatik açılır. Taşınabilir `data/` klasörünüz korunur.

---

## 5. Sık Karşılaşılan Durumlar

| Durum | Olası Neden ve Çözüm |
| --- | --- |
| `404 / Release bulunamadı` | Depo adı `kullanici/depo` biçiminde hatalı olabilir veya henüz **Published** (Draft/Pre-release olmayan) bir Release yoktur. |
| `Uygun APK bulunamadı` | Release yayınlanmış ancak Assets bölümünde `.apk` dosyası yoktur. |
| `SHA-256 doğrulama hatası` | İndirme yarıda kesilmiş veya bozulmuş olabilir; bozuk dosya otomatik silinir, tekrar indirmeyi deneyin. |
| `Plain HTTP downloads are rejected` | Genel internet üzerinden `http://` linki girilmiştir; `https://` kullanın veya aynı Wi-Fi'daki yerel IP adresini (`192.168.x.x`) girin. |
| `Uygulama güncel` görünüyor | Release etiketi (`tag_name`), yüklü sürümden (`v1.1.0`) büyük değildir. |
| GitHub API hız sınırı (`403 / 429`) | Aynı IP'den çok sık kontrol yapılmıştır; birkaç dakika bekleyip tekrar deneyin. |
