# Walker di papan: Rocket 64-bit, DDR3, Linux

## Pertanyaan

Langkah 5 di `docs/memori-struktur.md` menguji walker di simulasi, dengan inti
RV32I dan model DRAM buatan kita sendiri. Apakah keunggulannya bertahan di
perangkat keras sungguhan: inti 64-bit yang bukan buatan kita, DDR3 sungguhan,
dan Linux biasa?

**Jawaban singkat:** ya, untuk pencarian tabel hash. 2.048 GET selesai dalam
rata-rata 1,53 ms, lawan 8,82 ms untuk perangkat lunak terbaik di inti yang
sama: **5,8× lebih cepat**, dengan checksum yang sama. Syaratnya, tabel sudah
didorong dari cache ke DRAM. Cara kita melakukannya sekarang makan 17,7 ms,
jadi untuk satu borongan saja walker malah kalah (lihat "Batasannya").

Semua angka di halaman ini diukur di papan pada 21 Desember 2026, kecuali yang
ditandai perkiraan. Mentahnya ada di `results/board-rocket.txt`.

## Sistemnya

| Bagian | Isi |
| --- | --- |
| FPGA | Artix-7 XC7A200T-1 (Nexys Video), 50 MHz |
| Inti | Rocket RV64GC, satu inti, *in-order*; cache data 16 KiB non-blocking dengan 8 MSHR; tanpa cache L2; TLB data 32 entri |
| Memori | DDR3 512 MB lewat LiteDRAM, 8 bank |
| Perangkat lunak | Linux 6.12, Buildroot (musl), semuanya di RAM |
| Walker | `rtl/ref/walker.v` dengan 8 konteks, tidak diubah selain satu keluaran (`d_sub`) |

Rocket, LiteX, dan LiteDRAM adalah proyek terbuka orang lain. Buatan kita:
- **`rtl/board/walker_litedram.v`:** register walker di 0x13000000, jembatan ke
  DRAM, dan meteran akses DRAM yang sedang berjalan. Meteran itu juga tampil
  di 8 LED papan.
- **`rtl/board/walk_batch.v`:** mode borongan. CPU memberi satu perintah untuk
  seluruh larik GET. Mesin ini membaca kunci dan nomor bucket dari memori,
  menyuapi walker, lalu menulis nilainya kembali sesuai urutan, lewat port DMA
  Rocket yang koheren dengan cache.
- **`tools/soc_nexys_walker.py`:** merangkai semuanya di LiteX, ditambah
  JTAGBone, yaitu jalur dari PC ke memori papan lewat kabel pemrograman.

## Beban kerja

hashget dari `docs/memori-struktur.md`: tabel, kunci, dan checksum yang sama
(`e4a2bc35`), 2.048 GET. Yang diukur hanya bagian GET-nya.

Pembanding perangkat lunaknya dibuat sekuat mungkin:
- **Prefetch:** Rocket tidak punya instruksi prefetch. Penggantinya load ke
  register x0, yang di cache non-blocking tidak menahan inti. Ini terbukti
  bekerja: miss yang berurutan turun dari 1.346 ns menjadi 584 ns per baris
  kalau 8 diminta sekaligus (`bench/mlp.c`).
- **Huge page 2 MiB** (`-hp`): dengan halaman 4 KiB, hampir setiap miss di data
  yang tersebar juga kena miss TLB, dan itu menambah sekitar 500–650 ns.

## Hasil

| 2.048 GET | Waktu | Terhadap perangkat lunak terbaik |
| --- | --- | --- |
| hashget, halaman 4 KiB | 11,4 ms (3 uji) | 0,8× |
| hashget, huge page | 9,1 ms (3 uji) | 1,0× |
| hashget AMAC, huge page | 10,6 ms (3 uji) | 0,8× |
| **hashget prefetch, huge page** (perangkat lunak terbaik) | **8,82 ms** (10 uji; 8,56–9,29) | 1 |
| walker, perintah satu per satu lewat register | 3,94 ms (3 uji) | 2,2× |
| **walker, borongan, satu port DRAM per bank** | **1,53 ms** (20 uji; 1,05–3,46) | **5,8×** |

Angkanya rata-rata, termasuk selaan Linux (lihat di bawah). Pada 10 dari 20 uji
borongan yang tidak kena selaan, rata-ratanya 1,07 ms.

AMAC adalah perangkat lunak terbaik di simulasi, tetapi di Rocket kalah dari
prefetch biasa.

### Dari mana percepatannya

Setiap kali satu hambatan hilang, yang berikutnya diukur dulu sebelum
dikerjakan:

1. **Perintah satu per satu (3,94 ms).** Satu tulis dan satu baca register
   makan sekitar 1.020 ns, atau 51 siklus. Walker rata-rata hanya mengerjakan
   1,4 akses DRAM sekaligus dari 8 yang ia sanggup: ia menunggu CPU.
2. **Borongan (1,9–2,6 ms).** CPU keluar dari jalur per GET. Akses bersamaan
   naik ke 2,2–2,9. Batasnya sekarang di DRAM.
3. **Satu port DRAM per bank (1,53 ms).** Crossbar LiteDRAM hanya membolehkan
   satu port memakai satu bank pada satu waktu, jadi bacaan ke bank berbeda
   saling menunggu. Dengan 8 port, satu untuk tiap bank:

| Data tersebar di semua bank, rantai 8 simpul | 1 port | 8 port |
| --- | --- | --- |
| Siklus per baca | 10,4 | **4,0** |
| Akses bersamaan (maksimal 8) | 2,3 | **7,1** |

   Batas berikutnya adalah jumlah konteks walker, yaitu 8.

### Selaan Linux

Uji borongan terbagi menjadi sekitar 1,06 ms dan 1,8 ms. Penyebabnya *tick*
kernel: setiap 4 ms (250 Hz), CPU diambil 0,5–0,7 ms (`bench/jitter.c`), lama
karena inti hanya 50 MHz. Uji 1 ms kadang kena, kadang tidak. Karena itu
bandingkan rata-rata banyak uji, jangan satu uji pendek.

### Ukuran dan timing

| Build | LUT | Sisa waktu setup |
| --- | --- | --- |
| Rocket saja | 38.992 | 0,88 ns |
| + walker, meteran, JTAGBone | 41.026 | 1,07 ns |
| + borongan | 42.154 | 0,07 ns |
| + satu port DRAM per bank | 42.925 | 0,34 ns |

- `walker_litedram` seluruhnya 3.605 LUT, 8,4% dari desain: walker 1.120,
  borongan 682, sisanya jembatan DRAM, register, dan meteran. Rocket sendiri
  35.357.
- Pada build borongan, jalur terpanjang ada di pembagi bilangan pecahan
  Rocket, bukan di walker. Naik-turunnya sisa waktu berasal dari penempatan.

## Batasannya

- **Dorongan cache belum masuk ke angka di atas.** Walker membaca DRAM langsung,
  jadi tabel yang baru dibangun harus keluar dulu dari cache CPU. Rocket di sini
  tidak punya perintah untuk itu dari program biasa, jadi kita membaca 1 MiB
  data lain: rata-rata 17,7 ms, sekali setiap tabel berubah.
  - Satu borongan 2.048 GET: 17,7 + 1,5 ms, **kalah** dari 8,8 ms.
  - Titik impasnya 2,4 borongan, sekitar 5.000 GET per perubahan tabel.
  - Cache-nya hanya 256 baris, jadi perintah *clean* seperti di simulasi
    semestinya jauh lebih murah. Itu belum dibuat di sini. Di simulasi,
    ongkosnya memang sudah dihitung.
- **Tabel harus di satu huge page**, karena walker memakai alamat fisik.
- **Energi belum diukur.** Percepatan tidak otomatis berarti hemat: walker
  membaca DRAM lebih sering daripada CPU, karena ia tidak punya cache.
- **Pembandingnya inti *in-order* tanpa L2.** Inti *out-of-order* bisa menumpuk
  miss sendiri, jadi keunggulan walker bisa mengecil.
- **Satu beban kerja, satu ukuran tabel.**
- **50 MHz.** Yang berarti perbandingannya, bukan milidetiknya. Di clock tinggi,
  DRAM lebih jauh dalam hitungan siklus dan perbandingannya bisa berubah.

## Yang dipelajari di jalan

- **Bus MMIO Rocket 64-bit.** Membaca satu register 32-bit ternyata juga membaca
  register pasangannya. Karena membaca hasil walker menghapusnya dari antrean,
  program pertama menggantung bus. Semua akses hasil sekarang 64-bit.
- **Waktu harus dibaca sebelum menghentikan penghitung.** Panggilan sistem
  penghitung menambah sekitar 0,7 ms kalau ikut terukur. Kolom `cycles` di hasil
  mentah masih memuatnya, jadi yang dipakai adalah `ns`.
- **Periksa image yang dikirim.** Hasil 18 Desember ditarik karena yang terkirim
  ternyata image lama. Sekarang setiap salinan dibandingkan byte per byte.
- **Linux lewat JTAG.** Lewat serial, pengiriman makan 231 detik; lewat JTAG 39
  detik. Data yang dikirim dibaca balik sebagian dan dicocokkan.

## Mengulanginya

Yang diperlukan di luar repositori ini:
- Vivado di Windows, dan LiteX di `~/litex` dengan `fpga/rocket/litex.patch`
  (LiteX `0795032fc`, LiteDRAM `17c5b51`, litex-boards `9a5961a6`).
- Rocket dengan cache non-blocking: rocket-chip `4f19770` dengan perubahan
  LiteX (`update.sh` di pythondata-cpu-rocket) dan
  `fpga/rocket/LitexConfig_linuxnb.scala`. Verilog hasilnya disalin ke
  `generated-src` di pythondata-cpu-rocket.
- Buildroot `a2aacc42` di `~/litex/buildroot`.

| Langkah | Perintah | Waktu |
| --- | --- | --- |
| Simulasi walker papan, termasuk 7 kesalahan sengaja | `tools/test-walker-board.py` | beberapa detik sampai 2 menit |
| Bitstream | `tools/rocket-soc.sh` | ±14 menit |
| Linux + program | `tools/rocket-linux.sh` | 1–2 menit kalau sudah pernah |
| Boot dan uji (Windows, dari `%TEMP%\litex-rocket`) | `powershell -File board-boot.ps1 -Bit board-ports.bit -Commands cmds.txt` | ±2,5 menit |
| Kirim program kecil ke Linux yang sedang jalan | `python board-send.py COM3 1000000 console.log -f FILE -c 'PERINTAH'` | beberapa detik |

Langkah-langkah ini sudah dicoba dari awal sampai akhir pada 21 Desember 2026,
kecuali membangkitkan Rocket dan menyiapkan LiteX dan Buildroot. Bitstream-nya
tidak identik dengan yang pertama (sisa waktu 0,68 ns, bukan 0,34), tetapi
ke-27 uji di papan memberi checksum yang benar dan waktu yang setara.

`cmds.txt` cukup berisi `/root/bench/run.sh`. Yang ditulis hanya memori
konfigurasi FPGA dan DDR3. Flash dan kartu SD tidak disentuh.
