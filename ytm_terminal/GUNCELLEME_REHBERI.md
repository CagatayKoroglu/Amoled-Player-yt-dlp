# YTM Terminal — Güncelleme ve Otomatik Sürüm Yayınlama Rehberi

Bu rehber, **YTM Terminal** uygulamasında güncellemelerin nasıl tek dokunuşla yapıldığını, GitHub Actions ile tek komutla nasıl otomatik sürüm yayınlandığını ve doğrudan APK / yerel ağ (LAN) üzerinden kurulum seçeneklerini açıklar.

---

## 1. Otomatik Güncelleme Rozeti ve Tek Dokunuşla Kurulum (Android)

Güncelleme penceresinden GitHub deponuzu (`kullanici/depo`) bir kez kaydettiğinizde:

1. **Açılışta Sessiz Kontrol:** Uygulama her açıldığında arka planda en son GitHub sürümünü sessizce kontrol eder (internet yoksa veya hata olursa kullanıcıyı rahatsız etmez).
2. **Yeşil Bildirim Rozeti:** Daha yeni bir sürüm yayınlandığında üst çubuktaki güncelleme butonunda yeşil bir bildirim noktası görünür.
3. **Cihaz Mimarisine Uygun APK Seçimi:** Uygulama telefonun işlemci mimarisini (`arm64-v8a`, `armeabi-v7a`, `x86_64`) otomatik algılar ve yalnızca cihazınıza uygun en küçük APK dosyasını seçer.
4. **Tek Dokunuşla Güvenli Kurulum:** **Tek Dokunuşla Güncelle** butonuna bastığınızda APK indirilir, HTTPS/yönlendirme politikası, geçerli APK/ZIP (`PK`) başlığı ve **SHA-256** bütünlük özeti doğrulanır, ardından Android paket yükleyicisi açılır.
   - GitHub Releases güncellemelerinde **SHA-256 doğrulaması zorunludur (fail-closed)**: release metadata (`digest`) veya eşleşen `.sha256` özet satırı yoksa/uyuşmuyorsa kurulum güvenlik nedeniyle durdurulur ve bozuk dosya silinir.
   - İlk seferde Android sizden **"Bilinmeyen uygulamaları yükle"** iznini açmanızı isteyebilir.
   - **Veri Koruma:** Güncelleme mevcut uygulamanın üzerine kurulur; favorileriniz, çalma listeleriniz ve ayarlarınız silinmez.

---

## 2. Tek Komutla Otomatik Sürüm Yayınlama (GitHub Actions)

Depo kökünde hazır bulunan `.github/workflows/ytm-terminal-release.yml` (şablon: `ytm_terminal/.github/workflows/release.yml`) iş akışı sayesinde yeni sürüm derleyip yayınlamak tek bir etiket (tag) göndermek kadar kolaydır:

1. Sürüm numarasını artırın:
   - `pubspec.yaml` içindeki `version` değerini güncelleyin (örn. `1.3.1+6`).
   - `lib/services/update_service.dart` içindeki `UpdateService.appVersion` değerini güncelleyin (örn. `'1.3.1'`).
   - (Windows da güncelleniyorsa) `windows_tui/ytm_backend.py` içindeki `APP_VERSION` değerini güncelleyin.
2. Değişiklikleri commit edip sürüm etiketi gönderin:

   ```powershell
   git tag v1.3.1
   git push --tags
   ```

   *(Windows PowerShell için iki ayrı satırda `git tag v1.3.1` ve `git push --tags` çalıştırın. Elle tetiklenen `workflow_dispatch` etiketleri `^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$` biçimine uymalıdır.)*

3. **GitHub Actions Otomatik Çalışır:**
   - **Android işi (`build-android`):** Java 17 ve Flutter `3.35.5` kurar; `flutter analyze` ve `flutter test` çalıştırır; `arm64-v8a`, `armeabi-v7a` ve `x86_64` APK'larını derler ve `.sha256` özet dosyaları üretir.
   - **Windows işi (`build-windows`):** `windows-latest` üzerinde `test_backend.py` testlerini çalıştırır, taşınabilir `YTM_Terminal.exe` derler ve `SHA256SUMS.txt` üretir.
   - **Yayınlama işi (`publish-release`):** Yalnızca bu iş `contents: write` iznine sahiptir; derlenen APK'ları, `YTM_Terminal.exe` dosyasını ve SHA-256 özetlerini GitHub Release'e yükler.
4. Release yayınlandığı anda telefonlar yeni sürüm rozetini otomatik görür ve tek dokunuşla günceller!

> **Android Release İmzalama (CI Secrets):** Üretim sürümlerinin güvenli biçimde üzerine kurulabilmesi için GitHub → **Settings → Secrets and variables → Actions** altında şu secret değerlerini tanımlayın:
> - `ANDROID_KEYSTORE_BASE64` (release `.jks`/`.keystore` dosyasının tek satır Base64 çıktısı)
> - `ANDROID_KEYSTORE_PASSWORD`
> - `ANDROID_KEY_ALIAS`
> - `ANDROID_KEY_PASSWORD`
>
> CI bu anahtarı depo dışındaki geçici `$RUNNER_TEMP` dizinine yazar ve iş bitiminde (`if: always()`) otomatik siler. Bu secret'lar tanımlı değilse geliştirici kolaylığı için uyarı verilerek debug imzalı derleme alınır; **herkese açık üretim sürümleri için mutlaka gerçek release keystore kullanın.**

> **İpucu:** Etiket göndermeden test derlemesi almak için GitHub → **Actions** → **Build & Release YTM Terminal** → **Run workflow** seçeneğini kullanabilirsiniz. Monorepo/fork yapısında bu iş akışının çalışması için depo kökündeki `.github/workflows/` dizininde yer almalıdır.

---

## 3. Doğrudan APK Bağlantısı / Yerel Ağ (LAN) ile Güncelleme

GitHub Release oluşturmadan bilgisayarınızdan telefonunuza hızlıca yeni APK göndermek için:

1. Bilgisayarınızda **yalnızca APK'nın bulunduğu boş bir klasörde** geçici yerel HTTP sunucusu başlatın:
   ```powershell
   python -m http.server 8080
   ```
   > **⚠ Güvenlik Uyarısı (Yalnızca Güvenilir LAN):** `python -m http.server` kimlik doğrulaması olmadan `0.0.0.0` (tüm yerel ağ) üzerinde **şifresiz HTTP** yayını yapar. Bu yöntemi **yalnızca güvendiğiniz ev/özel Wi-Fi ağında** kullanın (kafe/ortak Wi-Fi'da kesinlikle kullanmayın), kurulum tamamlanır tamamlanmaz terminalde `Ctrl+C` ile sunucuyu durdurun ve mutlaka APK'nın **SHA-256 özetini** doğrulayın.
2. Uygulamadaki güncelleme penceresinde **Doğrudan APK Bağlantısı** alanına adresinizi yapıştırın:
   - Tercih edilen güvenli seçenek (HTTPS): `https://.../app-arm64-v8a-release.apk`
   - Yalnızca güvenilir yerel Wi-Fi (LAN) testi: `http://192.168.1.42:8080/app-arm64-v8a-release.apk`
3. İndir ve yükle butonuna dokunun (doğrudan URL'de SHA-256 boş bırakılırsa uygulama açık onay uyarısı gösterir).

> **Güvenlik Politikası:** Genel internet adreslerinde düz `http://` bağlantıları ve yönlendirmelerde `https://` → `http://` düşüşleri reddedilir. Ayrıca Android `network_security_config.xml` genel şifresiz HTTP trafiğini kısıtlar (loopback hariç); bu nedenle mümkün olduğunda **HTTPS + SHA-256** kullanın. İndirilen dosya kurulumdan önce ZIP/APK (`PK`) başlığı ve SHA-256 kontrolünden geçirilir; doğrulanamayan veya bozuk dosyalar otomatik silinir.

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
| `SHA-256 doğrulama hatası` / `eksik özet` | GitHub Releases güncellemeleri fail-closed çalışır: özet bulunamazsa veya indirme bozulmuşsa dosya silinir ve kurulum durdurulur. Release'de `.sha256` dosyasının veya GitHub `digest` alanının bulunduğundan emin olun. |
| `Plain HTTP downloads are rejected` | Genel internet üzerinden `http://` linki girilmiştir veya `https -> http` yönlendirmesi yapılmıştır; `https://` kullanın. |
| `Uygulama güncel` görünüyor | Release etiketi (`tag_name`), yüklü sürümden (`v1.3.1`) büyük değildir. |
| GitHub API hız sınırı (`403 / 429`) | Aynı IP'den çok sık kontrol yapılmıştır; birkaç dakika bekleyip tekrar deneyin. |
