# 🎯 To Board

Ubah HP Android jadi **trackpad multitouch + keyboard lengkap** untuk desktop.
Tanpa hardware tambahan, tanpa driver yang harus di-sign, tanpa cloud - cukup
aplikasi Flutter di HP dan daemon native kecil di laptop.

```
+--------------------------+          +----------------------------------+
|  HP - aplikasi To Board  |          |  Desktop - touchpad-helper       |
|                          |  TCP     |                                  |
|  Trackpad  --- frame --> |--------->|  Windows 11: precision touchpad  |
|  Keyboard  --- key   --> |  :4321   |  Windows 10: fallback SendInput  |
|                          |          |  Linux: libei / uinput / XTest   |
+--------------------------+          +----------------------------------+
              USB (adb reverse) atau Wi-Fi / hotspot
```

## ✨ Keunggulan

- **🖱️ Precision touchpad asli di Windows 11.** Daemon membuat Precision
  Touchpad sintetis user-mode dengan `CreateSyntheticPointerDevice2` lalu
  mengirim kontak mentah lewat `InjectSyntheticPointerInput`. Windows sendiri
  yang menangani scroll, pinch-zoom, tap, tap-and-drag, dan gestur 3/4 jari -
  persis seperti trackpad laptop. Tanpa driver, tanpa sertifikat code-signing.
- **🧩 Satu codebase, tiga backend desktop.** Linux memakai libei (portal
  Wayland), lalu uinput, lalu XTest (X11). Windows 10 dan yang lebih lama
  jatuh ke event sintetis `SendInput`.
- **⌨️ Keyboard bergaya laptop.** Esc, F1-F12, PrtSc, Num, Del, PgUp/PgDn,
  Home/End, tombol panah, dua tombol Win, dan blok QWERTY lengkap. Tombol
  **Caps** dan **Num** menyala saat lock-nya aktif, dan daemon Windows
  mengirim status lock asli supaya highlight ikut berubah walau kamu menekan
  Caps/Num di keyboard fisik. Di Windows, tombol yang kamu tekan di keyboard
  fisik juga ikut ter-highlight di app (daemon memantau input dan mengirim
  `key <kode> <0\|1>`; event hasil injeksi app sendiri diabaikan agar tidak
  memantul). Di Linux keyboard memakai perangkat virtual terpisah supaya
  mengetik tidak mengganggu touchpad.
- **🖱️ Bayangan pointer fisik (Windows).** Saat layar touchpad terbuka,
  gerakan mouse/touchpad laptop ditampilkan sebagai titik dengan jejak
  memudar di area trackpad; klik fisik memunculkan ripple. Event yang
  disuntikkan app sendiri diabaikan supaya tidak memantul.
- **👆 Jejak jari di trackpad app dan touchpad fisik.** Sentuhan di app
  meninggalkan jejak per jari dengan warna berbeda, plus badge
  **“2 jari”/“3 jari”/“PALM”**. Di Windows 11, touchpad presisi laptop juga
  dibaca lewat Raw Input sehingga jumlah jari dan posisinya tampil sebagai
  badge **“fisik …”**. Touchpad sintetis milik daemon sengaja diabaikan agar
  trail app tidak tercermin dobel.
- **🔌 Jalan lewat USB dan Wi-Fi.** Daemon otomatis menjaga `adb reverse` selama
  service jalan, jadi USB cukup colok dan langsung konek (tanpa IP, tanpa port
  forwarding di router). Wi-Fi/hotspot jalan lewat TCP biasa dengan pencarian
  laptop otomatis di LAN.
- **🧭 Kontrol lewat tray Windows.** Daemon berjalan tersembunyi dan punya ikon
  di notification area (hidden icons). Klik kanan untuk **Show/Hide console**,
  **Restart service** (memulihkan koneksi tanpa cabut USB/ganti Wi-Fi), atau
  **Exit**. Klik dua kali untuk menampilkan/menyembunyikan konsol log.
- **🔒 Sepenuhnya offline.** Semua berjalan di perangkat kamu sendiri; tanpa
  akun, tanpa telemetry, tanpa internet.

## 🖥️ Dukungan platform

| Komponen | Platform | Status |
| --- | --- | --- |
| Aplikasi HP | Android | Target utama |
| Daemon | Windows 11 (precision touchpad) | Gestur native |
| Daemon | Windows 10/8/7 (`SendInput`) | Gestur di sisi aplikasi |
| Daemon | Linux Wayland (libei) | Direkomendasikan |
| Daemon | Linux Wayland (uinput) | Fallback multitouch mentah |
| Daemon | Linux X11 (XTest) | Fallback |
| Aplikasi desktop | Linux / Windows | Bisa menjalankan daemon lokal |

Scaffolding macOS dan iOS ada di project Flutter ini, tapi **belum punya
backend injeksi input**, jadi belum didukung.

## ⚙️ Cara kerja

HP berbicara lewat protokol baris sederhana ke daemon. Ada dua mode:

1. **Mode sentuhan mentah** - daemon melaporkan `backend=uinput` atau
   `backend=win32-touchpad`. Aplikasi mengirim setiap kontak sebagai frame
   `t <n> id:x,y ...`, lalu OS desktop yang menafsirkan tap, drag, scroll, dan
   gestur. Ini mode dengan fidelity paling tinggi.
2. **Mode sintetis** - backend lainnya. HP yang menafsirkan gestur lalu
   mengirim gerakan relatif, klik, scroll, dan chord tombol (`m`, `b`, `c`,
   `s`, `d`, `k`, `ch`).

Daemon selalu menjawab dengan satu baris state:

```
state ready backend=win32-touchpad
state ready backend=win32
state ready backend=ei|uinput|x11
```

## 📋 Kebutuhan

- **HP:** Android 7.0+ dengan USB debugging (mode USB) atau Wi-Fi / hotspot yang
  sama dengan laptop.
- **Flutter:** Dart SDK `^3.13.3` (disarankan Flutter 3.50 atau lebih baru).
- **Build Android:** Android SDK dan JDK yang didukung Android Gradle Plugin
  project ini (`com.android.application` 9.3.1, Kotlin 2.4.20, Gradle 9.5).
- **Daemon Windows:** MinGW-w64 GCC. Cara termudah lewat WinLibs via winget:
  ```bat
  winget install BrechtSanders.WinLibs.POSIX.UCRT
  ```
- **Daemon Linux:** GCC, `pkg-config`, dan paket development libei
  (`libei-1.0`) dan/atau XTest (`xtst`, `x11`). `/dev/uinput` butuh kernel
  headers yang sesuai dan izin akses.

## 🚀 Mulai cepat

### 1️⃣ Build daemon desktop

**Windows**

```bat
native\build_windows.bat
```

Kalau GCC belum ada di `PATH`, arahkan build secara eksplisit:

```bat
set CC=%LOCALAPPDATA%\Microsoft\WinGet\Packages\BrechtSanders.WinLibs.POSIX.UCRT_Microsoft.Winget.Source_8wekyb3d8bbwe\mingw64\bin\gcc.exe
native\build_windows.bat
```

Hasilnya: `native\build\touchpad-helper.exe`.

**Linux**

```bash
make -C native
```

Makefile mendeteksi backend otomatis lewat `pkg-config` dan menghasilkan
`native/touchpad-helper`. Paksa backend saat runtime dengan
`TOUCHPAD_BACKEND=ei|uinput|x11`.

### 2️⃣ Jalankan daemon

**Setup sekali jalan di Windows** (disarankan) - jalankan sebagai Administrator:

```bat
native\setup.bat
```

Script ini mencari (atau build) daemon, membuka TCP 4321 masuk di Windows
Firewall, opsional mendaftarkannya auto-start saat login, lalu menjalankannya
di `0.0.0.0:4321`. Daemon berjalan tersembunyi di background tanpa jendela
konsol; auto-start memakai launcher `.vbs` di folder Startup.

> **USB otomatis.** Selama service jalan, daemon menerapkan dan menjaga
> `adb reverse tcp:4321 tcp:4321` sendiri setiap beberapa detik, jadi HP yang
> dicolok belakangan atau reconnect langsung bisa dipakai tanpa menjalankan
> `adb reverse` manual. Syaratnya `adb` ada di PATH dan USB debugging aktif.
> `native\adb-reverse.bat` tetap tersedia sebagai fallback manual.

Setelah berjalan, cari ikon **To Board** di notification area (klik panah
`^` untuk hidden icons). Klik kanan untuk menu:

| Menu | Fungsi |
| --- | --- |
| Show / Hide console | Tampilkan atau sembunyikan jendela log. Tombol close konsol dinonaktifkan supaya service tidak ikut mati |
| Restart service | Benar-benar menutup service (listener + perangkat input), lalu start lagi; client lama diputus dan HP reconnect otomatis tanpa cabut USB/ganti Wi-Fi |
| Exit | Hentikan daemon dengan rapi (semua tombol/tombol keyboard dilepas) |

Saat konsol ditampilkan, ketik satu huruf tanpa Enter:

| Tombol | Fungsi |
| --- | --- |
| `q` | Exit (sama dengan menu Exit) |
| `r` | Restart service (stop lalu start ulang) |
| `b` | Background (sembunyikan konsol lagi) |

Manual:

```bat
native\build\touchpad-helper.exe --listen 4321 --host 0.0.0.0
```

**Linux**

```bash
native/touchpad-helper --listen 4321 --host 0.0.0.0
sudo ufw allow 4321/tcp     # sekali, untuk mode Wi-Fi/hotspot
```

> Untuk **USB saja**, bind ke loopback default, bukan `0.0.0.0`:
> `touchpad-helper --listen 4321`. Daemon menjalankan `adb reverse` otomatis;
> fallback manualnya:
>
> ```bat
> adb reverse tcp:4321 tcp:4321
> ```
>
> atau jalankan `native\adb-reverse.bat`.

### 3️⃣ Build dan pasang aplikasi HP

```bash
flutter pub get
flutter build apk --debug
```

Pasang `build\app\outputs\flutter-apk\app-debug.apk` di HP, atau jalankan
`flutter run` dengan device tersambung.

### 4️⃣ Hubungkan

Buka **Settings** di aplikasi dan pilih mode koneksi:

| Mode | Fungsinya | Persiapan |
| --- | --- | --- |
| **Kabel USB** | Aplikasi konek ke `127.0.0.1:4321` lewat `adb reverse` | Aktifkan USB debugging lalu colok kabel; reverse diurus daemon otomatis |
| **Wi-Fi / LAN** | Aplikasi konek ke IP laptop di port 4321 | Jalankan daemon dengan `--host 0.0.0.0`, satu subnet, tap **Scan** atau ketik IP |

Helper reverse USB (menjaga tunnel tetap hidup):

```bash
native/adb-reverse.sh      # Linux
native\adb-reverse.cmd     # Windows
```

Halaman Settings aplikasi menampilkan perintah lengkap dan tombol copy:
`adb reverse tcp:4321 tcp:4321`. IP laptop yang kosong otomatis fallback ke
mode USB.

> Catatan: daemon Windows **menjaga `adb reverse` sendiri** setiap beberapa
> detik selama service jalan, jadi tidak perlu perintah manual. Script
> `adb-reverse.cmd`/`.sh` tetap ada sebagai fallback, dan
> `native\reset-usb.bat` memaksa reset penuh bila tunnel benar-benar macet
> (script ini me-restart server adb, jadi sesi `flutter run`/Android Studio
> lain ikut terputus).

Di hotspot Android, HP biasanya `192.168.43.1` dan laptop mendapat alamat di
`192.168.43.0/24`; fitur **Scan** otomatis memeriksa subnet privat.

## 👆 Gestur

### Mode native (precision pad Windows 11, uinput Linux)

OS yang menafsirkan semuanya: kursor, scroll dua jari, pinch-zoom, tap,
tap-and-drag, dan gestur tiga/empat jari. Atur setelan touchpad di OS seperti
kamu mengatur hardware asli.

### Mode sintetis (Windows 10 `SendInput`, libei, XTest)

| Gestur | Aksi |
| --- | --- |
| Gerak satu jari | Pindahkan kursor |
| Tap satu jari | Klik kiri |
| Tap dua jari | Klik kanan |
| Tap tiga jari | Klik tengah |
| Double-tap, tahan, gerak | Drag lock |
| Gerak dua jari | Scroll (arah natural opsional) |
| Swipe tiga/empat jari ke atas | `Super + Tab` (task view) |
| Swipe tiga/empat jari ke bawah | `Super + D` (show desktop) |
| Swipe tiga/empat jari ke kiri | `Alt + Tab` (jendela berikutnya) |
| Swipe tiga/empat jari ke kanan | `Alt + Shift + Tab` (jendela sebelumnya) |
| Lima kontak atau lebih | Palm, diabaikan |

Chord tombol dikirim sebagai satu baris `ch` yang atomik, jadi paket yang
hilang tidak akan pernah meninggalkan modifier tertahan.

## 🎛️ Settings

Halaman Settings berupa halaman penuh dengan tombol **Reset** dan **Save**;
keluar tanpa menyimpan akan membuang perubahan.

| Bagian | Opsi |
| --- | --- |
| **Pointer** | Sensitivitas kursor, natural scrolling |
| **Scrolling** | Pengali kecepatan scroll |
| **Gestures** | Aktifkan gestur 3 jari, drag lock double-tap |
| **Connection** | USB vs Wi-Fi/LAN, scan LAN, IP laptop |

Default: sensitivitas `2.2x`, scroll `1.0x`, natural scrolling aktif, gestur
multi-jari aktif, drag lock aktif.

## 🛠️ Referensi daemon

```text
touchpad-helper [--listen <port>] [--host <addr>]
```

- Tanpa `--listen`, daemon berbicara lewat stdin/stdout. Aplikasi desktop
  memakai ini untuk menjalankan helper lokal.
- `--listen 4321` mendengarkan di loopback (USB + `adb reverse`).
- `--listen 4321 --host 0.0.0.0` mendengarkan di semua interface
  (Wi-Fi/hotspot).
- Khusus Linux: `TOUCHPAD_BACKEND=ei|uinput|x11` menimpa deteksi otomatis.

### Protokol

Satu perintah per baris. Koordinat di frame `t` dinormalisasi ke `[0, 1]`;
`t 0` melepas semua kontak.

| Perintah | Arti |
| --- | --- |
| `m <dx> <dy>` | Gerakan pointer relatif |
| `b <btn> <0\|1>` | Tekan/lepas tombol (1=L, 2=M, 3=R, 4=sisi, 5=extra) |
| `c <btn>` | Klik (tekan + lepas secara atomik) |
| `s <dx> <dy>` | Scroll halus, dalam piksel |
| `d <dx> <dy>` | Scroll diskret, dalam notch |
| `q` | Akhiri gestur scroll |
| `k <key> <0\|1>` | Status tombol (1=Ctrl, 2=Shift, 3=Alt, 4=Super, selain itu kode evdev) |
| `ch <k1,k2,...>` | Burst chord tombol atomik |
| `kb <0\|1>` | Perangkat keyboard virtual on/off |
| `t <n> <id>:<x>,<y> ...` | Frame sentuhan mentah (khusus backend raw-touch) |
| `ping` / `quit` | Cek hidup / matikan |

Baris output: `state ready backend=<name>`, `state lost <reason>`,
`locks <caps> <num>` (status Caps/Num Lock desktop, `0`/`1`),
`key <kode> <0\|1>` (tombol keyboard fisik ditekan/dilepas, kode evdev;
`key -1 0` = lepas semua saat sesi baru), `ptr <dx> <dy>` (gerakan pointer
fisik), `ptrbtn <btn> <0\|1>` (klik pointer fisik),
`pad <id> <tip> <x> <y>` (kontak touchpad fisik Windows; `x`/`y` 0..1000,
`tip` 1=menyentuh), `err <message>`, `pong`.

> Catatan privasi: sinkronisasi tombol fisik membuat daemon membaca aktivitas
> keyboard global di Windows. Daemon hanya mengirimnya saat app terhubung dan
> mengabaikan event yang ia suntikkan sendiri.
>
> Catatan keamanan: protokol ini teks polos tanpa autentikasi, dan mode LAN
> (`--host 0.0.0.0`) menerima koneksi dari perangkat mana pun di jaringan yang
> sama. Pakai hanya di Wi-Fi/hotspot tepercaya; untuk USB saja, bind ke
> loopback (`--listen 4321` tanpa `--host`).

## 📁 Struktur project

```text
android/                 Shell Android (ikon adaptive, manifest)
lib/
  main.dart              Shell aplikasi, halaman settings, UI koneksi
  src/touchpad_engine.dart   Transport (subprocess lokal, TCP) + protokol
  src/touchpad_surface.dart  Mesin gestur dan streaming sentuhan mentah
  src/keyboard_surface.dart  Keyboard virtual bergaya laptop
  src/touchpad_settings.dart Model setelan dan default
  src/host_scanner.dart      Pencarian laptop di LAN
native/
  main.c                 Daemon Linux (libei -> uinput -> XTest)
  win_helper.c           Daemon Windows (precision touchpad / SendInput)
  Makefile               Build Linux
  build_windows.bat      Build MinGW
  setup.bat              Firewall Windows, auto-start, launch
  reset-usb.bat          Reset paksa: adb server + daemon + adb reverse
  adb-reverse.sh/.cmd    Jaga tunnel reverse USB tetap hidup
test/                    Unit dan widget test
```

## ❓ Troubleshooting

| Gejala | Solusi |
| --- | --- |
| Aplikasi bilang `helper not found` | Build daemon dan taruh di `native/build/` atau di samping binary aplikasi |
| Kursor tidak bergerak di Windows 11 | Pastikan status aplikasi `win32-touchpad`; jalankan daemon dari sesi desktop normal |
| Windows 10 tidak punya gestur native | Normal: pakai tabel gestur sintetis di atas |
| Linux Wayland: tidak ada input | Pastikan akses libei/portal; coba `TOUCHPAD_BACKEND=uinput` setelah izin, atau `x11` di X11 |
| uinput permission denied | Masuk grup `input` dan tambahkan udev rule untuk `/dev/uinput`, lalu login ulang |
| Jendela konsol helper muncul sekilas | Normal saat dijalankan manual; `setup.bat`/launcher `.vbs` menjalankannya benar-benar hidden, dan helper menyembunyikan konsolnya sendiri bila tidak dipakai bersama terminal |
| Aplikasi masih bilang "Connected" padahal koneksi putus | Sudah ada heartbeat: jika tidak ada balasan `pong` selama 8 detik, aplikasi menandai koneksi lost dan mencoba reconnect otomatis. Bisa juga tekan **Retry** atau **Restart service** dari tray |
| Koneksi macet / perlu reset tanpa cabut kabel | Klik kanan ikon tray → **Restart service** (stop lalu start ulang) |
| USB tiba-tiba tidak bisa connect | Daemon sekarang memakai TCP keepalive dan menerima client terbaru, jadi sesi USB yang mati tidak lagi memblokir koneksi berikutnya. Jika tunnel `adb reverse` sendiri yang hilang (cabut/colok kabel), jalankan ulang `native/adb-reverse.cmd`/`.sh`, atau `native\reset-usb.bat` bila masih macet (perhatian: me-restart adb server) |
| Mode USB tidak bisa konek | Aktifkan USB debugging, jalankan `adb reverse tcp:4321 tcp:4321`, cek dengan `adb reverse --list` |
| Mode Wi-Fi tidak bisa konek | Daemon dijalankan dengan `--host 0.0.0.0`, TCP 4321 diizinkan di firewall, HP dan laptop satu subnet |
| Scan tidak menemukan apa pun | Ketik IP laptop manual; cek firewall dan pastikan daemon berjalan |

## 🧪 Development

```bash
flutter analyze
flutter test
```

Test suite mencakup logika gestur touchpad, input keyboard, parsing protokol,
dan pencarian laptop di LAN.
