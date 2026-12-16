# ARTracker iOS SDK (`artracker-ios-sdk`)

[![iOS Target](https://img.shields.io/badge/iOS-15.0%2B-blue.svg)](https://developer.apple.com/ios/)
[![Swift Version](https://img.shields.io/badge/Swift-5.9%20%7C%206.0-orange.svg)](https://swift.org)
[![Xcode](https://img.shields.io/badge/Xcode-15.0%2B-blueviolet.svg)](https://developer.apple.com/xcode/)
[![Status](https://img.shields.io/badge/Tests-36%20Passed-brightgreen.svg)]()

SDK Observabilitas dan Crash Intelligence resmi untuk platform **ARTracker** pada aplikasi native iOS (SwiftUI & UIKit).

Dirancang khusus dengan prinsip **Ultra Low Overhead** dan **Privacy First**:
* **Instant Startup**: Inisialisasi 2-Fase non-blocking dengan budget main thread **<= 2.0 ms** (aktual benchmark: **~0.140 ms**).
* **Crash & Signal Handling**: Tangkapan crash berbasis `PLCrashReporter` (Mach exceptions & BSD signals) dengan mmap memory context preservation, replay saat peluncuran berikutnya, dan proteksi otomatis konflik LLDB debugger (`SIGTRAP` prevention).
* **Session Replay & View Hierarchy**: Pengambilan pohon tampilan (view tree) yang ringkas dan otomatis menyamarkan input sensitif (`SecureField`, password, kartu kredit).
* **Universal Network Capture**: Intersepsi otomatis `URLSession` untuk mencatat status HTTP, latensi, dan ukuran payload dengan sanitasi header sensitif (Authorization, Cookie).
* **Offline Reliability**: Antrean lokal berbasis SQLite WAL berkapasitas 2.000 item / 5 MB dengan kompresi data RFC 1952 Gzip dan jittered exponential backoff.
* **Apple Privacy Manifest**: Dilengkapi `PrivacyInfo.xcprivacy` tanpa IDFA atau tracking cross-app.

---

## 📋 Persyaratan

| Komponen | Spesifikasi Minimum |
|---|---|
| **Sistem Operasi** | iOS 15.0+ / macOS 12.0+ (Simulator & Device) |
| **Bahasa Pemrograman** | Swift 5.9+ / Swift 6.0 |
| **Toolchain** | Xcode 15.0+ |
| **Package Manager** | Swift Package Manager (SPM) |

---

## 📦 Instalasi

### Menggunakan Swift Package Manager (SPM)

Tambahkan dependensi paket ke dalam file `Package.swift` proyek Anda:

```swift
dependencies: [
    .package(url: "https://github.com/artracker/artracker-ios-sdk.git", from: "0.2.0")
]
```

Atau melalui Xcode:
1. Pilih **File** > **Add Package Dependencies...**
2. Masukkan repository URL: `https://github.com/artracker/artracker-ios-sdk.git`
3. Pilih dependency rule **Up to Next Major Version** (`0.2.0`).
4. Centang target aplikasi Anda untuk menyertakan library **ARTracker**.

---

## 🚀 Quick Start & Inisialisasi

Panggil `ARTracker.configure` seawal mungkin di siklus hidup aplikasi (**Fase A**: bootstrap ringan <= 2 ms di main thread; **Fase B**: database, network, dan crash engine berjalan di background).

### Integrasi SwiftUI

Tambahkan di konstruktor `init()` dari file `@main struct App`:

```swift
import SwiftUI
import ARTracker

@main
struct MyApp: App {
    init() {
        ARTracker.configure(
            endpoint: "https://artracker.exlm.my.id",
            appKey: "art_live_xxxxxxxxxxxxxxxxxxxxxxxxxxx",
            config: ARTrackerConfig(
                environment: "production",
                enableNetworkCapture: true,
                enableViewCapture: true,
                maskAllText: false,
                wifiOnly: false,      // default: false (mengizinkan seluler & Wi-Fi)
                flushInterval: 30,    // interval flush rutin dalam detik
                sessionTimeout: 1800, // idle timeout sesi dalam detik (default 30 menit)
                debugLogging: false
            )
        )
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
```

### Integrasi UIKit

Tambahkan di `application(_:didFinishLaunchingWithOptions:)` pada `AppDelegate.swift`:

```swift
import UIKit
import ARTracker

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        ARTracker.configure(
            endpoint: "https://artracker.exlm.my.id",
            appKey: "art_live_xxxxxxxxxxxxxxxxxxxxxxxxxxx",
            config: ARTrackerConfig(
                environment: "production",
                enableNetworkCapture: true,
                enableViewCapture: true
            )
        )
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        ARTracker.handleBackgroundEvents(completionHandler)
    }
}
```

---

## 🛠️ Konfigurasi SDK (`ARTrackerConfig`)

| Parameter | Tipe | Default | Deskripsi |
|---|---|---|---|
| `environment` | `String` | `"production"` | Lingkungan aplikasi (`"production"`, `"staging"`, `"development"`). |
| `enableNetworkCapture`| `Bool` | `true` | Merekam performa panggilan HTTP via `URLSession`. |
| `instrumentAllSessions` | `Bool` | `true` | Melakukan swizzling konfigurasi session default/ephemeral untuk network capture global. |
| `enableViewCapture` | `Bool` | `true` | Mengaktifkan auto-tracking layar (`UIViewController.viewDidAppear`) untuk event `screen.view` dan transisi Session Replay. |
| `maskAllText` | `Bool` | `false` | Menyamarkan seluruh teks pada view tree (`*`). |
| `wifiOnly` | `Bool` | `false` | Hanya mengunggah data saat terhubung ke Wi-Fi. Default `false` mengizinkan jaringan seluler. |
| `flushInterval` | `TimeInterval`| `30.0` | Interval berkala (detik) pengiriman batch item dari disk queue ke backend. |
| `sessionTimeout` | `TimeInterval` | `1800` | Sesi baru dimulai pada aktivitas berikutnya atau saat app kembali ke foreground setelah idle lebih lama dari nilai ini (detik). Minimum 1; nilai non-finite memakai default. Padanan Android: `sessionTimeoutMs` (milidetik). |
| `maxBatchItems` | `Int` | `50` | Maksimum item yang digabungkan dalam satu request upload (maks 100). |
| `debugLogging` | `Bool` | `false` | Menampilkan log internal SDK via OSLog di console debugger. |
| `enablePerformanceMonitoring` | `Bool` | `false` | Mengaktifkan sampling performa foreground (CPU, RAM, FPS, jank, threads, thermal). |
| `performanceSampleInterval` | `TimeInterval` | `1.0` | Interval sampling performa dalam detik (di-clamp `0.5...10.0`). |
| `performanceSampleRate` | `Double` | `0.0` | Rasio sesi normal yang direkam performa penuh (`FULL`, 0%..100%). Default `0.0` (co-sampled dengan Session Replay). |
| `performanceOnErrorSampleRate` | `Double` | `1.0` | Rasio sesi buffer performa yang dipromosikan & diunggah saat mengalami error/crash (default 100%). |
| `replaySampleRate` | `Double` | `0.0` | Rasio sesi normal yang direkam dalam mode `FULL` (0%..100%). Default `0.0` (hemat data kuota penuh). |
| `replayOnErrorSampleRate` | `Double` | `1.0` | Rasio sesi buffer yang dipromosikan & diunggah saat mengalami error/crash (default 100%). |
| `enableAppStartTracking` | `Bool` | `true` | Melacak durasi dan rincian fase start aplikasi (`cold`, `warm`, `hot`). |
| `enableStartupProfiling` | `Bool` | `false` | Mengaktifkan Mach stack sampling thread utama beroverhead rendah saat cold start. |
| `startupProfileSampleRate` | `Double` | `0.1` | Rasio sampling startup profiling saat cold launch (`0.0...1.0`, default 10%). |

---

## 💡 Panduan Fitur & Penggunaan

### 1. Pelacakan Layar & Session Replay Masking

SDK secara otomatis mendeteksi nama screen pada UIKit (`UIViewController.viewDidAppear`). Untuk SwiftUI, gunakan view modifier `.artrackerScreen()`:

```swift
// Menandai nama layar pada SwiftUI
HomeScreenView()
    .artrackerScreen("HomeScreen")

// Menyamarkan input sensitif agar tidak terekam pada Session Replay
SecureField("Password", text: $password)
    .artrackerMask()

TextField("Nomor Rekening", text: $accountNumber)
    .artrackerMask()
```

Pada UIKit, Anda dapat menyamarkan view kustom dengan identifier `mask:view`:
```swift
textField.accessibilityIdentifier = "mask:view"
```

#### Error-Triggered Session Replay (Buffer Mode) & Data Savings
Secara default, Session Replay beroperasi dalam **Buffer Mode** (`replaySampleRate: 0.0`, `replayOnErrorSampleRate: 1.0`):
* **Sesi Sehat (Tanpa Error)**: Merekam tangkapan layar ke rolling buffer lokal berdurasi ~60 detik (maksimum 13 chunks @ 5 detik) di cache perangkat dan **mengunggah 0 bytes** ke server (penghematan data 100%). Buffer dihapus secara otomatis saat rotasi sesi atau aplikasi ditutup normal.
* **Sesi dengan Error / Crash**: Ketika terjadi `ARTracker.capture(error:)`, log `.error` / `.fatal`, fatal crash `PLCrashReporter`, atau crash/OOM exit sebelumnya, SDK secara instan mempromosikan buffer 60 detik sebelum error menjadi siap kirim dan membuka follow-up window 30 detik untuk menangkap konteks pasca-error.
* **Rate Limiting**: Maksimal 3 promosi per sesi dengan jeda minimal 60 detik antar pemicu.
* **Full Replay**: Jika Anda ingin merekam seluruh sesi tanpa menunggu error, atur `replaySampleRate` (misal `0.1` untuk sampling 10% atau `1.0` untuk merekam 100% sesi penuh).

> **Catatan Timeline & Jeda Background (Black Screen Gap):**
> - Saat aplikasi berada di background, SDK menghentikan pengambilan screenshot untuk mencegah terminasi GPU iOS (`0xbaadca11`). Jika pengguna kembali ke aplikasi sebelum `sessionTimeout` (default 30 menit), sesi tetap dilanjutkan menggunakan *wall-clock timestamp* (`ts`) yang sebenarnya, sehingga akan terdapat jeda waktu kosong di antara frame sebelum dan sesudah background.
> - **Mengapa SDK iOS tidak memotong/menggeser `ts` untuk menghilangkan jeda tersebut?** Setiap frame replay dan event telemetri memakai *wall-clock timestamp* yang sama. Jika SDK memundurkan/menggeser `ts` frame agar loncatan waktu (misal 5 menit) hilang, maka timeline video replay **tidak akan sinkron lagi** dengan timestamp **Error, Crash, Network, dan Breadcrumb** di dashboard (contoh: error terjadi pukul `10:05`, namun di timeline replay tercatat pukul `10:00`).
> - **Penanganan yang disarankan:** Gunakan fitur *Skip Inactivity / Background Gap* di Web Player untuk melompati durasi kosong antar frame, atau perkecil `sessionTimeout` jika ingin memisahkan setiap jeda background menjadi sesi baru.

### 2. Pencatatan Breadcrumbs & User Identity

```swift
// Identifikasi pengguna beserta atribut/traits
ARTracker.identify(
    userId: "user_usr_12345",
    traits: [
        "name": "Alex Pratama",
        "email": "alex@example.com",
        "plan": "premium",
        "company_id": 42
    ]
)

// Menghapus identitas pengguna saat logout
ARTracker.reset()

// Jejak navigasi / UI Breadcrumbs
ARTracker.breadcrumb("User menekan tombol checkout", category: "ui")
ARTracker.breadcrumb("Navigasi ke OrderDetailView", category: "navigation", type: "navigation")
```

> **Catatan Validasi & Limitasi Traits:**
> - Maksimal 50 key per pemanggilan `identify` (diurutkan berdasarkan abjad).
> - Panjang key 1–64 karakter; panjang string value maksimal 256 karakter.
> - Nilai yang didukung: `String`, `Bool`, `Int`, `Double`, dan `NSNull` (menghapus atribut).
> - Key yang mengandung data sensitif (`password`, `secret`, `token`, `api_key`, `card`, `cvv`, `pin`, dll.) otomatis dibuang demi privasi.
> - `ARTracker.setUser(id:)` telah ditandai *deprecated* dan dialihkan ke `identify` (jika non-nil) atau `reset` (jika nil).

### 3. Tangkapan Error Non-Fatal (`capture`)

Error manual yang ditangkap otomatis menyertakan `stack_trace` (`Thread.callStackSymbols`), riwayat breadcrumbs terakhir, dan detail lengkap perangkat (`device_info`):

```swift
do {
    try processPayment()
} catch {
    ARTracker.capture(
        error: error,
        message: "Gagal memproses transaksi pembayaran",
        attributes: [
            "cart_id": "cart_99812",
            "amount": 250000
        ]
    )
}
```

### 4. Custom Events & Flush Antrean

```swift
// Mengirimkan event bisnis kustom
let item = Item(
    type: .event,
    name: "checkout.completed",
    attributes: [
        "order_id": .string("ord_5521"),
        "total": .number(250000)
    ]
)
ARTracker.shared.enqueueItem(item)

// Memaksa pengiriman seluruh antrean sekarang juga
ARTracker.flush {
    print("Seluruh antrean telemetri berhasil terkirim.")
}
```

### 5. Performance monitoring

Pemantauan performa bersifat **opt-in** (`enablePerformanceMonitoring: false` secara default). Saat diaktifkan, SDK melakukan sampling hanya ketika aplikasi berada di foreground (dihentikan otomatis saat `didEnterBackground`), tanpa memperpanjang masa aktif idle session:

```swift
let config = ARTrackerConfig(
    environment: "production",
    enablePerformanceMonitoring: true,
    performanceSampleInterval: 1.0 // detik, rentang valid 0.5...10.0
)
```

| Metrik / Event | Sumber | Keterangan |
|---|---|---|
| `cpu` | Mach `task_threads` (`thread_basic_info`) | Persentase CPU proses terhadap total active cores (`0...100`), di-omit pada sampel baseline pertama. |
| `mem_mb` | Mach `task_info(TASK_VM_INFO).phys_footprint` | Jejak memori fisik proses dalam MB (selaras dengan Xcode Memory Gauge & Jetsam). |
| `fps` | `CADisplayLink` | Frame rate rata-rata dalam interval (di-omit jika `< 2` callback frame). |
| `jank` | `CADisplayLink` | Jumlah interval frame dengan `dt > 2 × max(prevExpected, expected)`. |
| `frozen` | `CADisplayLink` | Jumlah interval frame dengan `dt > 0.7` detik. |
| `threads` | Mach `task_threads` | Jumlah thread aktif proses saat sampling. |
| `thermal` | `ProcessInfo.thermalState` | Salah satu dari `"nominal"`, `"fair"`, `"serious"`, `"critical"`. |
| `ram_free_mb` | Mach `host_statistics64` | Perkiraan sisa RAM sistem (`free + inactive + speculative` pages) dalam MB (bukan headroom per-app `os_proc_available_memory`). |
| `storage_free_mb` | Volume home directory | Sisa ruang penyimpanan yang tersedia dalam MB (`volumeAvailableCapacityForImportantUsageKey` / fallback `volumeAvailableCapacityKey`). |
| `net` | `NWPathMonitor` (`Reachability`) | Tipe koneksi aktif: `"wifi"`, `"cellular"`, `"ethernet"`, atau `"none"` (di-omit jika belum terdeteksi / tipe lain). |
| `perf.thermal_change` | Event (`.event`) | Dikirim saat status thermal berubah (`{ "from", "to" }`). |
| `perf.memory_warning` | Event (`.event`) | Dikirim saat menerima `UIApplication.didReceiveMemoryWarningNotification`. |

Metadata `device` pada item `perf.samples` (bukan `session.start`) juga menyertakan `os_version` (format `major.minor` atau `major.minor.patch`), `ram_mb`, `storage_mb`, `cores`, dan `refresh_hz`. Field yang gagal terbaca atau tidak tersedia akan di-omit dari payload.

> **Catatan Baterai & ProMotion (120 Hz):** `DisplayLinkFrameSource` mengonfigurasi `preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: Float(maxFPS), preferred: 0)` agar iOS tetap dapat menurunkan refresh rate di layar statis saat profiling aktif.

#### Error-Triggered Performance Monitoring (Buffer Mode)
Secara default saat `enablePerformanceMonitoring: true`, pemantauan performa beroperasi dalam **Buffer Mode** (`performanceSampleRate: 0.0`, `performanceOnErrorSampleRate: 1.0`, co-sampled dengan Session Replay):
* **Sesi Sehat (Tanpa Error):** Sampel performa disimpan ke rolling buffer lokal berdurasi 60 detik (maks 20 batch) di SQLite (`held = 1`) dan **mengunggah 0 bytes** ke server. Buffer dihapus otomatis saat rotasi sesi atau clean relaunch.
* **Sesi dengan Error / Crash:** Saat terjadi error (`ARTracker.capture(error:)`, log `.error`/`.fatal`, atau crash/OOM exit sebelumnya), SDK mempromosikan buffer 60 detik pra-error menjadi siap kirim dan membuka follow-up window 30 detik pasca-error (maks 3 pemicu per sesi dengan jeda minimal 60 detik).

### 6. Debugger & Crash Handling Safety

SDK dilengkapi mekanisme keamanan **`DebuggerDetector`**:
* Saat aplikasi dijalankan langsung dari Xcode (`⌘R`), handler Mach dari `PLCrashReporter` otomatis di-bypass agar tidak memicu `SIGTRAP` (Signal 5) akibat bentrokan port exception dengan debugger LLDB.
* **Untuk menguji crash reporting nyata (SIGSEGV / SIGTRAP)**:
  1. Hentikan (Stop) debugging di Xcode.
  2. Buka aplikasi secara independen langsung dari homescreen Simulator atau Device.
  3. Picu crash, lalu luncurkan kembali aplikasi. SDK akan membaca crash report via mmap storage dan mengirimkannya ke backend saat startup Fase B.

### 7. App start & startup profiling

SDK menyediakan pelacakan performa startup aplikasi secara otomatis dengan pemisahan fase dan profiling stack trace thread utama:

* **Tipe Start (`cold`, `warm`, `hot`)**:
  * **Cold Start**: Peluncuran proses baru dari nol (`process_start` sysctl `p_starttime` hingga frame pertama selesai digambar). Meliputi 5 fase terperinci: `pre_main` (sebelum `main()`), `pre_init` (hingga `ARTracker.configure`), `did_finish_launching`, `scene_activation`, dan `first_draw`.
  * **Warm Start**: Peluncuran yang dipicu oleh *pre-warming* iOS (`ActivePrewarm == 1`) atau transisi ke foreground setelah proses diluncurkan dari background (misal background fetch / silent push). Terdiri dari 2 fase: `scene_activation` dan `first_draw` (ditambah `did_finish_launching` bila ada).
  * **Hot Start**: Aplikasi kembali ke foreground setelah berada di background (terdiri dari fase `first_draw`).
* **Titik Panggilan `ARTracker.configure`**:
  * Panggil `ARTracker.configure` pada **baris pertama** di `application(_:didFinishLaunchingWithOptions:)` (UIKit) atau `App.init` (SwiftUI). Kode sebelum configure tetap dihitung durasinya dalam fase `pre_init`, namun tidak tercakup dalam sampling profiler.
  * Bila `configure` dipanggil terlambat saat aplikasi sudah berstatus `.active`, metrik cold start dibatalkan secara aman guna mencegah anomali durasi 0 ms.
* **Startup Stack Profiling & Sample Rate**:
  * Profiling diaktifkan via `enableStartupProfiling = true` dan hanya berjalan pada **cold launch** sesuai rasio `startupProfileSampleRate` (default `0.1` / 10%).
  * Sampler membaca stack trace thread utama menggunakan Mach thread suspend/resume setiap 10 ms (dengan batas dinamis bila overhead > 1 ms) dan otomatis berhenti tepat pada frame visual pertama.
* **Format Event & Endpoint Profil**:
  * Ringkasan performa start dikirim sebagai item bertipe `perf` dengan nama `app_start` via antrean ingest normal.
  * Profil sampling stack trace dikompresi dengan Gzip dan diunggah ke endpoint `POST /api/v1/app-start/profiles`. File profil tersimpan maksimal 3 file dengan auto-pruning (kedaluwarsa 3 hari / 5 kali kegagalan).
* **dSYM & Simbolikasi**:
  * Stack trace profiler menyimpan alamat instruksi dan return address mentah. Unggah dSYM aplikasi menggunakan script [`Scripts/upload-dsym.sh`](Scripts/upload-dsym.sh) agar backend dapat merekonstruksi nama fungsi, file, dan nomor baris secara akurat.

---

## 🗂️ Aplikasi Sampel (Demo Apps)

Folder [`Samples/`](Samples/) menyediakan 2 implementasi demo aplikasi multi-screen (minimal 2 layar):

1. **`ARTrackerDemoSwiftUI`**:
   * **Screen 1 (`DashboardScreen`)**: Metrik SDK real-time, custom event, breadcrumbs, mock HTTP request, dan crash test triggers.
   * **Screen 2 (`CheckoutScreen`)**: Alur checkout dengan view tree capture, stepper order breadcrumb, form data sensitif bermasking (`.artrackerMask()`), mock payment API, dan non-fatal error capture.
2. **`ARTrackerDemoUIKit`**:
   * **Screen 1 (`HomeViewController`)**: Auto `viewDidAppear` swizzled screen tracking, tombol push ke Screen 2.
   * **Screen 2 (`ProfileViewController`)**: Form profil dengan input sensitif bermasking (`mask:view`), API call simulation, dan validation error trigger.

### Menjalankan Demo Apps:
```bash
# 1. Generate project Xcode menggunakan XcodeGen
cd Samples
xcodegen generate

# 2. Buka project di Xcode
open ARTrackerDemos.xcodeproj
```

---

## 📤 Upload dSYM Symbolication

Untuk melakukan de-simbolikasi crash stack trace di server, gunakan helper script [`Scripts/upload-dsym.sh`](Scripts/upload-dsym.sh):

```bash
# Upload manual via Terminal
./Scripts/upload-dsym.sh --api-key "YOUR_ARTRACKER_API_KEY" /path/to/App.app.dSYM

# Atau pasang pada Xcode Run Script Build Phase (khusus Release):
if [ "$CONFIGURATION" = "Release" ]; then
    "${PROJECT_DIR}/../Scripts/upload-dsym.sh" --api-key "$ARTRACKER_API_KEY"
fi
```

---

## 📊 Hasil Pengujian & Benchmark Empiris

Seluruh pengujian dan bukti benchmark tersimpan di folder [`docs/evidence/`](docs/evidence/):

* **Startup Phase A Benchmark**: [`docs/evidence/launch-metrics.txt`](docs/evidence/launch-metrics.txt)
  * **Median**: `0.140 ms` | **p95**: `0.180 ms` (Budget: `<= 2.0 ms` di main thread).
* **Startup Profiler Benchmark**: [`docs/evidence/startup-profiler.txt`](docs/evidence/startup-profiler.txt)
  * **Mean Sample Cost**: `~0.026 ms` (Budget: `<= 1.0 ms` per Mach stack sample).
  * **Sampler Start Overhead**: `p95 = 0.072 ms` (Budget: `<= 1.0 ms` main thread).
  * **Tracking Phase A Setup Overhead**: `p95 = 0.140 ms` (Budget: `<= 1.0 ms` main thread).
  * **Stress Test Resiliency**: Berhasil mengambil `> 4.300` stack samples pada thread target yang melakukan looping alokasi memori acak (`malloc`/`free`), pembentukan String, dan penguncian `os_unfair_lock` serta `DispatchQueue.sync` tanpa deadlock maupun crash.
* **CPU Idle Overhead Profile**: [`docs/evidence/cpu-trace.txt`](docs/evidence/cpu-trace.txt)
  * **Overhead CPU**: `0.05%` (Budget: `< 0.5%` foreground idle).
* **Offline SQLite WAL & Gzip Ingestion**: [`docs/evidence/e2e-offline.md`](docs/evidence/e2e-offline.md)
  * Verifikasi penyimpanan offline antrean SQLite WAL (max 2.000 records) dan kompresi RFC 1952 Gzip (`0x1F, 0x8B`) saat backend menerima payload ingest (`HTTP 202 Accepted`).
* **Unit Test Suite**:
  * **36 unit tests passed** dalam `0.172 detik` (`swift test`).

---

## 📚 Dokumen Terkait

* [PLAN_V2.md](docs/PLAN_V2.md) - Rencana kerja teknis, gap remediation, dan kontrak backend.
* [PLAN_REPLAY_IOS.md](docs/PLAN_REPLAY_IOS.md) - Blueprint Session Replay via Native View Tree * [PLAN_V2.md](docs/PLAN_V2.md) - Rencana kerja teknis, gap remediation, dan kontrak backend. Wireframe Engine.
* [INTEGRATION.md](docs/INTEGRATION.md) - Panduan integrasi mendalam untuk tim developer.
* [TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) - Panduan resolusi masalah dan FAQ.
