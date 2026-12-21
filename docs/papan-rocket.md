# Walker di papan: Rocket 64-bit, DDR3, Linux

## Pertanyaan

Langkah 5 di `docs/memori-struktur.md` menguji walker di simulasi, dengan inti
RV32I dan model DRAM buatan kita sendiri. Apakah keunggulannya bertahan di
perangkat keras sungguhan: inti 64-bit yang bukan buatan kita, DDR3 sungguhan,
dan Linux biasa?

**Jawaban singkat:** ya, untuk pencarian tabel hash. Menyerahkan tabel yang baru
dibangun ke walker lalu mengerjakan 2.048 GET makan rata-rata 1,76 ms, lawan
8,89 ms untuk perangkat lunak terbaik di inti yang sama: **5,0× lebih cepat**,
dengan checksum yang sama. Tanpa ongkos serah-terima, bagian GET-nya 1,25 ms
(7,1×). Di samping inti *out-of-order* (NaxRiscv) keunggulannya sama: 5,4–5,7×.
Walker kalah kalau tabel berubah lebih sering dari sekitar sekali per 64–128
GET. Itu berlaku untuk tabel sampai 8,5 MiB, yang terbesar yang diuji. Untuk
pekerjaan lain: menelusuri rantai panjang 2,7–10,0×, menjumlah baris embedding
2,4–5,4×. Dengan cara membaca jawaban yang lebih baik, hashget di tabel 544 KiB
menjadi 7,2–8,1× di kedua inti ("Ke mana waktu pekerjaan pendek").

**Koreksi.** Versi pertama halaman ini memakai bitstream yang mode borongannya
salah menjawab sekitar satu dari 1,4 juta GET. Penyebab dan perbaikannya ada di
"GET yang salah". Angka di bawah diukur di bitstream yang sudah diperbaiki,
kecuali yang ditandai.

Semua angka di halaman ini diukur di papan pada 21 Desember 2026, kecuali yang
ditandai perkiraan. Mentahnya ada di `results/board-rocket.txt` dan
`results/board-nax.txt`.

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
- **`rtl/board/walk_clean.v`:** menyerahkan tabel ke walker, yaitu menulis balik
  baris tabel yang masih ada di cache CPU (lihat "Menyerahkan tabel").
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

| 2.048 GET | GET saja | Serah-terima | Jumlah | Terhadap perangkat lunak terbaik |
| --- | --- | --- | --- | --- |
| hashget, halaman 4 KiB (3 uji) | 11,7 ms | – | 11,7 ms | 0,8× |
| hashget, huge page (3 uji) | 9,3 ms | – | 9,3 ms | 1,0× |
| hashget AMAC, huge page (3 uji) | 10,7 ms | – | 10,7 ms | 0,8× |
| **hashget prefetch, huge page** (perangkat lunak terbaik, 20 uji) | **8,89 ms** (8,49–9,47) | – | **8,89 ms** | 1 |
| walker, perintah satu per satu lewat register (5 uji) | 3,63 ms | 0,57 ms | 4,20 ms | 2,1× |
| **walker, borongan** (20 uji) | **1,25 ms** (0,91–1,79) | 0,51 ms (0,39–1,28) | **1,76 ms** (1,32–2,94) | **5,0×** |

Angkanya rata-rata, termasuk selaan Linux (lihat di bawah). Pada 12 dari 20 uji
borongan yang GET-nya tidak kena selaan, rata-ratanya 0,93 ms.

AMAC adalah perangkat lunak terbaik di simulasi, tetapi di Rocket kalah dari
prefetch biasa.

### Dari mana percepatannya

Setiap kali satu hambatan hilang, yang berikutnya diukur dulu sebelum
dikerjakan (diukur di bitstream sebelum perbaikan; kesalahan sejarang itu tidak
mengubah waktunya):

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

### Menyerahkan tabel

Walker membaca DRAM langsung, jadi baris tabel yang masih ada di cache CPU dan
belum tertulis harus ditulis balik dulu. Rocket di sini tidak punya perintah
untuk itu dari program biasa.

| Cara, 8.192 simpul baru diubah semua | Waktu | Nilai basi |
| --- | --- | --- |
| tidak melakukan apa-apa (pembanding: ujinya memang peka) | – | sekitar 360 per putaran |
| membaca 1 MiB data lain sampai cache terdesak (cara lama) | 17,7 ms | 0 |
| **perintah walker (`walk_clean.v`)** | **0,27 ms** | **0 dari 700 putaran** |
| perintah yang sama, 1–2.048 simpul acak diubah | 0,42 ms | 0 dari 700 putaran |

- **Cara kerjanya:** membaca satu baris lewat port DMA koheren membuat cache
  menulis balik baris itu. Yang mahal adalah membaca seluruh tabel begitu. Jadi
  modul ini mengamati port memori CPU dan menyimpan satu bit per baris: menyala
  saat baris dibaca ke cache, padam saat ditulis balik. Hanya baris yang
  bitnya menyala yang dibaca.
- Untuk hashget itu rata-rata 595 dari 9.216 baris, 0,41 ms tanpa selaan. Cache
  hanya memuat 256 baris; sisanya kemungkinan besar baris yang pernah dibaca
  lalu dibuang tanpa ditulis, dan modul tidak bisa melihat itu.
- **Batasnya:** daerah yang diamati 16 MiB dan harus ditetapkan sebelum tabel
  dibangun; di luar itu tiap baris dibaca. Memori harus menjawab tulisan secara berurutan, seperti LiteDRAM.
- **Ongkosnya** 564 LUT dan 8 block RAM. Bitnya dibagi ke 8 bank, jadi 8 baris
  yang tidak perlu dibaca diperiksa dalam satu siklus.
- Angka di tabel ini dari versi pertamanya, yang mengamati 2 MiB dengan satu
  bank (376 LUT, satu block RAM). Versi 16 MiB: 0,18 ms untuk 8.192 simpul yang
  diubah semua, 0,41 ms untuk yang acak, 0 nilai basi dari 1.400 putaran.

### Selaan Linux

Uji borongan terbagi menjadi sekitar 0,93 ms dan 1,7 ms. Penyebabnya *tick*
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
| + serah-terima tabel, perbaikan GET yang salah | 43.424 | 0,47 ns |
| + daerah pengamatan 16 MiB | 43.550 | 0,19 ns |
| + penjumlah baris | 43.925 | 0,33 ns |

- `walker_litedram` sebelum ada penjumlah baris 4.185 LUT, 9,6% dari desain (sesudahnya
  4.587): walker 1.046,
  borongan 731, serah-terima 564, sisanya jembatan DRAM, register, dan meteran.
  Rocket sendiri 35.288. Dengan NaxRiscv: 36.603 LUT, sisa waktu 1,20 ns.
- Pada build borongan, jalur terpanjang ada di pembagi bilangan pecahan
  Rocket, bukan di walker. Naik-turunnya sisa waktu berasal dari penempatan.

## Di samping inti *out-of-order*

Inti *out-of-order* bisa meneruskan instruksi lain sambil menunggu memori, jadi
mungkin ia tidak butuh walker. Untuk mengujinya, Rocket diganti
[NaxRiscv](https://github.com/SpinalHDL/NaxRiscv) (RV64GC, dekode 2 instruksi,
ROB 64), di papan, clock, kernel, program, dan walker yang sama. Yang
dibandingkan adalah **walker lawan perangkat lunak terbaik di inti yang sama**.

| 2.048 GET, rata-rata | Rocket | NaxRiscv, bawaan | NaxRiscv, 8 miss |
| --- | --- | --- | --- |
| hashget biasa, huge page (20 uji) | 9,46 ms | 8,52 ms | 8,56 ms |
| perangkat lunak terbaik, jarak prefetch disetel (15 uji) | 8,79 ms | 7,75 ms | 7,71 ms |
| walker borongan + serah-terima (20 uji) | 1,61 ms | 1,44 ms | 1,36 ms |
| **Percepatan karena walker** | **5,5×** | **5,4×** | **5,7×** |
| rentang 95% | 4,8–6,3 | 4,9–6,0 | 5,2–6,3 |

- **Keunggulan walker bertahan.** Selisih antara ketiga kolom lebih kecil dari
  ketidakpastiannya, jadi jangan dibaca sebagai "lebih besar di out-of-order".
- **Mengganti inti hanya mempercepat perangkat lunaknya 1,13–1,14×.** Dugaan
  sebabnya: alamat simpul berikutnya baru diketahui setelah simpul sebelumnya
  datang, dan eksekusi *out-of-order* tidak bisa melompati itu. Ini belum diuji
  tersendiri.
- **Bukan karena cache-nya dibatasi.** NaxRiscv bawaan menunggu paling banyak 2
  baris sekaligus. Dinaikkan ke 8 (`fpga/rocket/nax-refill8.scala`), baris yang
  tidak saling bergantung turun dari 587 ke 424 ns per baris (`bench/mlp.c`),
  tetapi hashget hampir tidak berubah. Di kedua inti, hub koherensinya
  membatasi pembacaan baris di 4 sekaligus.
- **Jarak prefetch disetel di tiap konfigurasi** (1–16 GET di depan; AMAC 2–16
  slot). Yang terbaik 2 di Rocket dan 3 di NaxRiscv, hanya 0,5–3% lebih cepat
  dari 4 yang dipakai di tabel "Hasil". Angka Rocket di sini diukur ulang
  dengan cara yang sama, jadi sedikit berbeda dari 5,0× di atas.
- **Ukuran:** NaxRiscv 28.412 LUT (8 miss: 29.170), `walker_litedram` 3.864.

**Yang harus diubah di walker.** Hub NaxRiscv mengizinkan CPU menulis ke baris
yang masih dipegangnya tanpa membaca memori lagi. `walk_clean.v` mengenali baris
kotor dari pembacaan memori, jadi tulisan seperti itu tidak terlihat dan tabel
bisa basi. Dengan parameter `UPGRADE = 1`, bit sebuah baris tetap menyala setelah
dibersihkan. Ongkosnya: setelah perubahan kecil, serah-terima 1,06 ms, di Rocket
0,44 ms. Untuk hashget keduanya sekitar 0,5 ms.

**Pemeriksaannya:** 149,7 juta GET di kedua NaxRiscv, 0 yang salah, dan 880
serah-terima, 0 nilai basi (tanpa serah-terima: 17.154 nilai basi dari 40
putaran). `tools/test-nax-dma.sh` menyimulasikan intinya sendiri dengan port DMA-nya.

Data mentahnya di `results/board-nax.txt`.

## Kapan walker menang, dan kapan tidak

`bench/sweep.c` mengulang hashget untuk 33 titik (ukuran tabel, panjang rantai,
pola kunci, jumlah GET per borongan), 12 kali per titik. Perangkat lunak yang
dipakai di tiap titik adalah yang tercepat dari lima: biasa, prefetch 2, 4, atau
8 GET di depan, dan AMAC. Percepatannya sudah termasuk serah-terima seluruh
tabel yang baru dibangun, kecuali kolom atau baris "GET saja".

Sapuan pertama memperlihatkan walker kalah jauh untuk tabel di atas 2 MiB, karena
`walk_clean.v` waktu itu hanya mengamati 2 MiB dan membaca sisanya baris demi
baris. Setelah daerahnya diperluas ke 16 MiB, kekalahan itu hilang.

**Ukuran tabel** (rata-rata 2 simpul per bucket, 2.048 GET, kunci condong;
2 MiB → 16 MiB):

| Tabel | Rocket, GET saja | NaxRiscv, GET saja | Rocket | NaxRiscv |
| --- | --- | --- | --- | --- |
| 4 KiB | 2,7× | 3,3× | 2,6× → 2,6× | 3,0× → 3,0× |
| 17 KiB | 3,9× | 5,3× | 3,0× → 3,1× | 3,8× → 4,0× |
| 68 KiB | 4,7× | 6,6× | 4,1× → 4,1× | 5,9× → 5,0× |
| 272 KiB | 6,0× | 8,2× | 4,8× → 5,2× | 5,4× → 6,4× |
| 544 KiB | 6,9× | 8,5× | 4,8× → 5,9× | 5,9× → 6,5× |
| 1,1 MiB | 7,1× | 9,5× | 4,6× → 5,6× | 5,5× → 6,9× |
| 2,1 MiB | 6,6× | 10,7× | 3,2× → 5,5× | 2,9× → 7,4× |
| 4,3 MiB | 8,2× | 10,6× | **0,55×** → 6,0× | **0,45×** → 7,2× |
| 8,5 MiB | 8,7× | 11,4× | **0,23×** → 5,8× | **0,17×** → 6,6× |

| Waktu serah-terima | Rocket | NaxRiscv |
| --- | --- | --- |
| 544 KiB | 0,31 ms → 0,18 ms | 0,39 ms → 0,25 ms |
| 2,1 MiB | 1,5 ms → 0,24 ms | 1,7 ms → 0,31 ms |
| 4,3 MiB | 14,1 ms → 0,38 ms | 17,0 ms → 0,36 ms |
| 8,5 MiB | 39,1 ms → 0,55 ms | 47,6 ms → 0,55 ms |

**Panjang rantai** (16.384 simpul, 2.048 GET, daerah 16 MiB):

| Simpul dibaca per GET | 1,4 | 2,0 | 3,2 | 4,6 | 8,7 | 15 | 29 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Rocket | 3,4× | 4,2× | 5,4× | 8,4× | 9,9× | 12,2× | 12,8× |
| NaxRiscv | 4,6× | 5,5× | 7,0× | 8,4× | 10,6× | 11,6× | 12,1× |

**GET per borongan** (tabel 544 KiB, diserahkan ulang sebelum tiap borongan,
daerah 16 MiB):

| GET | 16 | 64 | 128 | 256 | 512 | 2.048 |
| --- | --- | --- | --- | --- | --- | --- |
| Rocket | **0,24×** | **0,61×** | 1,4× | 1,8× | 3,8× | 5,9× |
| NaxRiscv | **0,14×** | **0,46×** | 1,3× | 2,6× | 3,8× | 7,8× |
| Rocket, GET saja | 1,5× | 2,9× | 3,3× | 4,4× | 6,0× | 6,8× |

- **Dengan 2.048 GET per perubahan tabel, walker menang di semua ukuran** dari
  4 KiB sampai 8,5 MiB: 2,0–12,8×. Makin panjang rantainya, makin besar.
- **Walker kalah kalau tabel sering berubah.** Titik impasnya di antara 64 dan 128
  GET per perubahan untuk tabel 544 KiB (dengan daerah 2 MiB: 128–256). Untuk
  tabel 4,3 dan 8,5 MiB perkiraannya 100–190 GET, tadinya 4.000–15.000.
- **Tabel yang tidak berubah tidak butuh serah-terima**, jadi yang berlaku baris
  "GET saja": walker unggul sejak borongan 16 GET.
- **Tabel kecil yang muat di cache pun menang**, padahal dugaan awalnya kalah. CPU
  butuh sekitar 1 us (50 siklus) per GET walaupun datanya di cache, sedangkan
  walker mengerjakan 8 sekaligus. **Ini sangat bergantung pada clock 50 MHz:** di
  clock tinggi cache ikut cepat dan DRAM tidak, jadi di sana keunggulan untuk
  tabel kecil kemungkinan hilang.
- **Pola kunci tidak banyak berpengaruh:** kunci merata 2,0–8,3×, kunci condong
  2,6–7,4×.
- **Ketelitiannya:** titik yang sama (544 KiB, 2.048 GET) terukur tiga kali di tiap
  konfigurasi, dan selisihnya sampai 19%. Perbedaan sekecil itu di tabel jangan
  diartikan.
- **Pemeriksaannya:** semua checksum sama dengan PC. Tabel di atas 2 MiB dibangun
  ulang dengan nilai baru dan diserahkan 384 kali tanpa nilai basi yang terpakai.
  Di bitstream 16 MiB ini `cleandiag` menemukan 0 nilai basi dari 2.800
  serah-terima, dan `walkstress` 0 yang salah dari 171,6 juta GET.

Tabel lengkapnya: `tools/sweep-table.py`, dari `results/board-sweep.txt` (2 MiB,
termasuk NaxRiscv dengan 8 miss) atau `results/board-sweep-16m.txt`.

## Beban kerja lain: embedding dan rantai panjang

Hashget hanya satu jenis pekerjaan. `bench/sweep.c` sekarang juga menguji dua yang
lain, dengan cara yang sama: 12 ulangan per titik, lawan perangkat lunak tercepat di
inti yang sama. Kedua tabel ini memakai cara membaca jawaban yang lebih baik
("Ke mana waktu pekerjaan pendek"); mentahnya di `results/board-sweep-read.txt`.

**Embedding** (grup `e` dan `f`): menjumlah 16 angka dari satu baris tabel, 2.048
baris acak per borongan. Walker yang lama tidak bisa mengerjakannya, karena ia hanya
mengambil satu nilai. Sekarang ia punya mode penjumlah baris (`SUM = 1` di
`rtl/ref/walker.v`), dengan ongkos sekitar 370 LUT. Percepatan ditulis tanpa / dengan
serah-terima:

| Tabel, baris merata | Rocket: perangkat lunak → walker | | NaxRiscv | |
| --- | --- | --- | --- | --- |
| 16 KiB | 1,48 → 0,34 us | 4,4× / 3,7× | 0,94 → 0,29 us | 3,2× / 2,4× |
| 256 KiB | 1,62 → 0,34 us | 4,8× / 3,7× | 1,79 → 0,23 us | 7,7× / 5,1× |
| 1 MiB | 1,65 → 0,34 us | 4,9× / 3,9× | 1,85 → 0,22 us | 8,5× / 5,4× |
| 4 MiB | 1,64 → 0,32 us | 5,1× / 3,5× | 1,89 → 0,22 us | 8,6× / 4,2× |
| 8 MiB | 1,83 → 0,35 us | 5,3× / 2,9× | 1,87 → 0,24 us | 7,9× / 3,8× |

**Rantai** (grup `l` dan `m`): 65.536 simpul 64 byte berurutan acak, dipotong menjadi
beberapa rantai; tiap rantai ditelusuri sampai simpul terakhir. Waktu per simpul,
percepatan dengan serah-terima:

| Rantai sekaligus | Rocket: perangkat lunak → walker | | NaxRiscv | |
| --- | --- | --- | --- | --- |
| 1 | 1,35 → 0,49 us | 2,7× | 1,46 → 0,49 us | 3,0× |
| 2 | 0,86 → 0,25 us | 3,4× | 0,75 → 0,25 us | 3,0× |
| 4 | 0,80 → 0,13 us | 5,8× | 0,75 → 0,13 us | 5,5× |
| 8 | 0,80 → 0,08 us | 9,8× | 0,75 → 0,08 us | 9,4× |
| 64 | 0,80 → 0,08 us | 9,8× | 0,75 → 0,08 us | 9,4× |
| 1.024 | 0,83 → 0,08 us | 9,9× | 0,78 → 0,08 us | 9,6× |

- **Rantai: 2,7–3,4× untuk satu atau dua rantai, 8,2–10,0× mulai 8 rantai.** Dengan
  satu rantai tidak ada yang bisa dikerjakan bersamaan, jadi 2,7–3,0× itu murni dari
  jalan yang lebih pendek ke DRAM. Selebihnya dari 8 penelusuran sekaligus.
- **Embedding: keunggulannya lebih kecil**, 2,8–3,9× di Rocket dan 2,4–5,4× di
  NaxRiscv dengan serah-terima (tanpa: 3,8–5,8× dan 3,2–8,6×). Alamatnya sudah
  diketahui sejak awal, jadi prefetch bekerja baik.
- **Tabel embedding jarang berubah saat dipakai**, jadi angka tanpa serah-terima yang
  lebih mendekati pemakaian nyata.
- **Walker punya batas bawah: di pengukuran pertama sekitar 0,5 us per operasi di
  Rocket dan 0,3 us di NaxRiscv**, entah pekerjaannya satu baris embedding atau rantai 1,4–4,6 simpul. Di
  simulasi, dengan memori AXI tiruan yang lebih cepat, satu baris butuh 5 siklus; di
  papan 14–28 siklus. Sebabnya ada di "Ke mana waktu pekerjaan pendek".
- **Perangkat lunak pembandingnya diperkuat.** `mix` adalah AMAC dengan lebih sedikit
  pemeriksaan per simpul. Untuk rantai ia yang tercepat, kecuali untuk satu rantai.
  Untuk hashget ia menang di Rocket pada tabel besar dan rantai panjang, dan di
  NaxRiscv hanya pada rantai panjang. Akibatnya rentang hashget di bagian sebelumnya
  sedikit turun: 1,9–11,3×, bukan 2,0–12,8× (dengan cara membaca yang lebih baik
  3,0–11,2×). Untuk tabel 544 KiB, ukuran yang
  dipakai di tabel "Hasil", ia tidak mengubah apa-apa.
- **Pemeriksaannya:** 130 titik, semua checksum sama dengan PC; 171,7 juta GET tanpa
  yang salah, 2.800 serah-terima tanpa nilai basi.

### Ke mana waktu pekerjaan pendek

`bench/walkfloor.c` memecah satu borongan 2.048 GET (tanpa mengubah RTL). Median 40
ulangan, us per GET; embedding 1 MiB dan hashget 544 KiB:

| Bagian | Embedding, Rocket | Embedding, NaxRiscv | Hashget, Rocket | Hashget, NaxRiscv |
| --- | --- | --- | --- | --- |
| Seluruhnya, seperti di `sweep` | 0,45 | 0,31 | 0,48 | 0,36 |
| Walker saja, CPU diam | 0,22 | 0,23 | 0,35 | 0,35 |
| Walker saja, daftar pertanyaan tidak di cache CPU | 0,17 | 0,15 | 0,33 | 0,33 |
| CPU saja: membaca dan menjumlah jawaban | 0,27 | 0,16 | 0,26 | 0,16 |
| CPU saja, jawaban sudah di cache | 0,22 | 0,12 | 0,22 | 0,12 |
| Seluruhnya, CPU memeriksa kemajuan per kelompok | 0,42 | 0,24 | 0,42 | 0,36 |
| Sama, ditambah prefetch jawaban | 0,38 | 0,26 | 0,40 | 0,36 |

- **Dugaan semula, port koheren CPU, hanya sebagian kecilnya.** Daftar pertanyaan yang
  masih kotor di cache CPU menambah 0,02–0,08 us. Mengambil daftar kunci, yang tidak
  dipakai untuk embedding, menambah 0,02–0,05 us.
- **Di Rocket CPU-nya sendiri selambat walkernya.** Menjumlah jawaban untuk checksum
  butuh 11 siklus per GET walaupun datanya sudah di cache, dan 13 kalau belum. Ini
  ongkos ujinya, dan perangkat lunak pembanding juga membayarnya.
- **Keduanya kurang tumpang tindih.** Total embedding di Rocket (0,45 us) hampir sama
  dengan jumlah kedua bagian (0,49 us), padahal bisa mendekati yang terlama (0,27 us).
  Cara membaca jawaban ikut menentukan: memeriksa kemajuan per kelompok
  menurunkannya ke 0,38–0,42 us di Rocket dan dari 0,31 ke 0,24 us di NaxRiscv. Sisa
  selisih di Rocket belum dijelaskan.
- **Untuk hashget di NaxRiscv walkernya yang membatasi** (0,35 dari 0,36 us), dengan
  7,3 baca DRAM bersamaan dari maksimal 8.

Data mentahnya di `results/board-floor.txt`.

**Hasilnya setelah diperbaiki.** Sekarang `sweep` membaca jawaban per kelompok, dengan
atau tanpa prefetch, dan memakai yang lebih cepat dari keduanya. Bitstream-nya sama.
Percepatan dengan serah-terima, sebelum → sesudah:

| Pekerjaan | Rocket | NaxRiscv |
| --- | --- | --- |
| Embedding, 16 KiB–8 MiB | 2,1–2,9× → 2,8–3,9× | 1,6–4,5× → 2,4–5,4× |
| Hashget 544 KiB | 5,7–6,1× → 7,3–8,1× | 6,7–7,4× → 7,2–7,7× |
| Hashget, semua ukuran dan rantai | 1,9–10,0× → 3,0–10,0× | 2,5–11,3× → 3,2–11,2× |
| Rantai, 8 atau lebih | 7,8–9,8× → 8,3–10,0× | 8,2–10,1× → 8,2–9,6× |

Rantai tidak berubah karena jawabannya hanya sedikit. Borongan 64 GET di Rocket sekarang
impas (0,99×), tadinya 0,54×. Tabel "Hasil" dan "Kapan walker menang" masih memakai cara
lama, jadi angkanya untuk hashget lebih rendah dari yang di sini.

## GET yang salah

Bitstream borongan yang pertama menjawab "tidak ada" untuk 64 dari 88,8 juta
GET, padahal kuncinya ada. Diulang sendirian, GET yang sama benar.
- **Pola:** yang tercatat selalu GET pertama dari satu baris kunci (nomornya
  kelipatan 16), apa pun yang sedang dikerjakan CPU.
- **Penyebab:** Vivado menaruh dua penyangga kecil di `walk_batch.v` ke block RAM.
  Kata yang dibaca tepat saat ditulis bisa keluar dengan isi lama, jadi walker
  mencari kunci yang salah. Vivado memperingatkannya (Synth 8-6430) dan kita
  melewatkannya. Simulasi RTL tidak bisa memperlihatkannya.
- **Perbaikan:** penyangga itu dipaksa ke RAM terdistribusi, dan
  `tools/rocket-soc.sh` menolak bitstream kalau peringatan itu muncul lagi untuk
  bagian walker.
- **Bukti:** 154,9 juta GET di bitstream baru dalam dua kali boot, 0 yang salah
  (`bench/walkstress.c`). Dengan laju lama seharusnya sekitar 112.

Uji checksum biasa terlalu pendek untuk ini: satu putaran 27 uji hanya memuat
sekitar 6.000 GET borongan.

## Batasannya

- **Walker baru menang kalau GET-nya cukup banyak** untuk tiap perubahan tabel
  (lihat "Kapan walker menang, dan kapan tidak").
- **Tabel harus bersambung di memori fisik** (satu huge page, atau beberapa yang
  berurutan), karena walker memakai alamat fisik. CPU tidak
  boleh mengubah tabel selama walker bekerja.
- **Energi belum diukur.** Percepatan tidak otomatis berarti hemat: walker
  membaca DRAM lebih sering daripada CPU, karena ia tidak punya cache.
- **Kedua inti yang diuji kecil dan tanpa L2.** Inti *out-of-order* yang jauh
  lebih besar bisa mengerjakan beberapa GET sekaligus, jadi keunggulan walker
  bisa mengecil.
- **Tiga jenis beban kerja**, semuanya buatan sendiri: tabel hash (semua kuncinya
  ada), rantai, dan baris embedding.
- **50 MHz.** Yang berarti perbandingannya, bukan milidetiknya. Di clock tinggi,
  DRAM lebih jauh dalam hitungan siklus dan perbandingannya bisa berubah.

## Yang dipelajari di jalan

- **Bus MMIO Rocket 64-bit.** Membaca satu register 32-bit ternyata juga membaca
  register pasangannya. Karena membaca hasil walker menghapusnya dari antrean,
  program pertama menggantung bus. Semua akses hasil sekarang 64-bit.
- **Waktu harus dibaca sebelum menghentikan penghitung.** Panggilan sistem
  penghitung menambah sekitar 0,7 ms kalau ikut terukur. Kolom `cycles` di hasil
  mentah masih memuatnya, jadi yang dipakai adalah `ns`.
- **Baca peringatan alat, dan uji lama.** Kesalahan satu per 1,4 juta hanya
  kelihatan setelah puluhan juta GET, padahal peringatannya ada di log sejak
  build pertama.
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
- Untuk NaxRiscv: NaxRiscv `9f452d5` di `verilog/ext/NaxRiscv` milik
  pythondata-cpu-naxriscv, dengan SpinalHDL `c3626570` dan rvls `db0e5acb` di
  `ext/`-nya, serta Java 17 dan `sbt` di PATH.

| Langkah | Perintah | Waktu |
| --- | --- | --- |
| Simulasi walker papan, termasuk 29 kesalahan sengaja | `tools/test-walker-board.py` | 2 menit |
| Bitstream | `tools/rocket-soc.sh` | ±14 menit |
| Bitstream NaxRiscv | `CPU=naxriscv SOC=nax tools/rocket-soc.sh`; 8 miss: `SOC=nax8` dan `CPU_ARGS="--scala-file gen.scala --scala-file $PWD/fpga/rocket/nax-refill8.scala"` | ±10 menit |
| Simulasi NaxRiscv dengan port DMA-nya | `SOC=nax tools/test-nax-dma.sh` | setengah menit |
| Linux + program | `tools/rocket-linux.sh` | 1–2 menit kalau sudah pernah |
| Boot dan uji (Windows, dari `%TEMP%\litex-rocket`) | `powershell -File board-boot.ps1 -Bit board-clean.bit -Commands cmds.txt` | ±2,5 menit |
| Sama, dengan NaxRiscv | tambah `-Images images-nax`, `-Bit board-nax.bit` | ±2,5 menit |
| Kirim program kecil ke Linux yang sedang jalan | `python board-send.py COM3 1000000 console.log -f FILE -c 'PERINTAH'` | beberapa detik |
| Sapuan ukuran, rantai, borongan (di papan) | `echo 16 > /proc/sys/vm/nr_hugepages; /root/bench/sweep 12` | 1 menit |
| Embedding dan rantai (di papan) | `/root/bench/sweep 12 ef`, `/root/bench/sweep 12 lm` | 2 menit |
| Uji lama di papan | `/root/bench/walkstress 15`, `/root/bench/cleandiag 700 hp` | 1–2 menit |

Langkah-langkah ini sudah dicoba dari awal sampai akhir pada 21 Desember 2026,
kecuali membangkitkan Rocket dan menyiapkan LiteX dan Buildroot. Bitstream
`board-clean.bit` (daerah pengamatan 2 MiB) dan image Linux dibangun dari skrip ini. Ke-27 uji di papan
memberi checksum yang benar dan waktu yang setara dengan tabel di atas.

`cmds.txt` cukup berisi `/root/bench/run.sh`. Yang ditulis hanya memori
konfigurasi FPGA dan DDR3. Flash dan kartu SD tidak disentuh.
