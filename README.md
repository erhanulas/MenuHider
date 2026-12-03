<p align="center"><img src="hidden/Assets.xcassets/AppIcon.appiconset/icon_128@2x.png" width="128" alt="MenuHider"></p>

# MenuHider

macOS menü çubuğunu düzenleyen, Türkçe arayüzlü açık kaynaklı uygulama. [Hidden Bar](https://github.com/dwarvesf/hidden) temel alınarak geliştirilmiştir.

## İndir ve kullan

[GitHub sürümleri](https://github.com/erhanulas/MenuHider/releases). `.pkg` dosyasını açarak kurabilir veya ZIP dosyasını açıp **MenuHider.app** uygulamasını **Uygulamalar** klasörüne taşıyabilirsiniz. macOS 13 ve üzeri, Apple Silicon ve Intel desteklenir. İmzalama ve noter onayı bilgisi sürüm notlarında yer alır.

- Simgeleri göstermek veya gizlemek için menü çubuğundaki oka tıklayın.
- Düzeni değiştirmek için ⌘ tuşuna basarak simgeleri sürükleyin. Gizlemek istediğiniz simgeleri görünür sınır çizgisinin soluna taşıyın.
- Oka sağ tıklayarak **Ayarlar**, **Otomatik Gizle** ve **Çık** seçeneklerine ulaşabilirsiniz.

GitHub’dan indirilen macOS 27 sürümünde doğrudan gizleme varsayılandır. İlk gizlemede macOS izin isterse **Sistem Ayarları → Gizlilik ve Güvenlik → Aygıt Denetimi ve Veri Erişimi** bölümünde MenuHider’a izin verin. Mikrofon kullanılırken MenuHider simgeleri açık bırakır.

## Güncelleme

**Ayarlar → Hakkında → Güncellemeleri Kontrol Et…** düğmesini kullanın. Yeni sürüm varsa Sparkle GitHub Releases üzerinden indirir, EdDSA imzasını doğrular ve **Yükle ve Yeniden Başlat** işlemiyle uygulamayı güncelleyip tekrar açar. Ayarlar korunur. Arka planda otomatik kontrol ve sistem profili gönderimi varsayılan olarak kapalıdır.

## Geliştirme

Xcode ve macOS 13+ gerekir. Paket bağımlılıkları Xcode tarafından indirilir. Deneysel genişlik, yerleşim ve tanı seçenekleri yalnızca Debug derlemelerinin sağ tık menüsündedir.

```sh
xcodebuild -project 'Hidden Bar.xcodeproj' -scheme 'Hidden Bar' \
  -configuration Debug-Direct -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO test
```

Dağıtım ve güncelleme imzalama adımları: [docs/RELEASING.md](docs/RELEASING.md).

## Lisans ve kaynak

MIT lisansı. Orijinal Hidden Bar: Copyright © 2019 Dwarves Foundation. Kaynak geçmişi ve [LICENSE](LICENSE) korunmuştur. Güncelleme altyapısı [Sparkle](https://sparkle-project.org/), klavye kısayolları [HotKey](https://github.com/soffes/HotKey) kullanır. Yeni uygulama ikonu imagegen ile üretilmiştir.
