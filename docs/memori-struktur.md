# Memori yang tahu struktur data

Tahap ini menguji satu konsep: **memori yang tahu struktur datanya sendiri dan
mengalirkan data ke CPU, dibanding sistem biasa (CPU + cache + DRAM).** Gagasan
ini dipopulerkan Blueshift Memory dengan nama "Cambridge Architecture". Rancangan
internal mereka tidak dipublikasikan, jadi yang diuji di sini adalah versi kita
sendiri, diukur dengan alur yang sama seperti tahap-tahap sebelumnya.

Tahap ini menggantikan "gerbang tahap 7" yang lama. Konsepnya sama, kini tanpa
sel: pengembangan sel dihentikan setelah tahap 6.

## Hipotesis dan cara gagalnya

Dengan inti, clock, DRAM, dan total SRAM yang sama, sistem dengan **penjelajah
memori** menyelesaikan beban kerja memory-bound lebih cepat (siklus per lookup)
dan lebih hemat (pJ per lookup, termasuk DRAM) daripada sistem biasa yang sudah
dioptimalkan sebaik mungkin. Penjelajah memori adalah mesin di dekat DRAM yang
diberi deskripsi struktur data, lalu mengambil datanya sendiri secara berurutan
dan berlapis.

Hipotesis ini **gagal** kalau:
- sistem biasa yang dibantu cache non-blocking dan prefetch perangkat lunak
  mendekati hasilnya; atau
- luas chip untuk penjelajah ternyata lebih berguna dipakai sebagai cache
  tambahan.

## Tiga sistem

| Sistem | Isi | Gunanya |
| --- | --- | --- |
| S0 | inti RV32I + cache D 16 KiB (blocking) + DRAM | gambaran CPU sederhana biasa |
| S0+ | S0 + cache non-blocking + prefetch perangkat lunak | pembanding kuat; tanpa ini hasilnya tidak jujur |
| S1 | inti RV32I + penjelajah memori + scratchpad + DRAM | konsep "memori paham struktur" |

## Beban kerja

Datanya jauh lebih besar dari cache. Inputnya (indeks, kunci) dibuat sebelum
daerah terukur dan disimpan di SRAM chip. Semua dicek dengan checksum host.
- **chase** (`bench/chase.c`): pointer chasing satu siklus acak, 16.384 simpul
  × 64 byte = 1 MiB. Kasus kalibrasi dan kasus tersulit bagi penjelajah.
- **embed** (`bench/embed.c`): tabel 16.384 baris × 16 nilai 32-bit (1 MiB);
  4.096 lookup baris acak, tiap baris dijumlahkan (sum pooling).
- **hashget** (`bench/hashget.c`): tabel hash ala Redis, 8.192 bucket dan
  16.384 simpul 32 byte (load factor 2, berantai). 2.048 GET dengan kunci
  condong: peringkat r berpeluang sekitar 1/r, mirip Zipf s = 1.

Versi `-pf` dari program yang sama (`-DPREFETCH`) membawa petunjuk prefetch.
Itulah yang dijalankan S0+.

## Langkah 1: S0 dan model DRAM (selesai)

### Bagian-bagiannya
- **Inti:** `rtl/ref/rv32_core.v`, tidak diubah sedikit pun.
  - Saat cache menunggu DRAM, clock inti dan port instruksinya dihentikan oleh
    clock gate (latch) di luar inti, seperti di chip sungguhan.
  - Percobaan pertama memakai port "hold" di dalam inti. Cara itu memberi hasil
    simulasi yang sama, tetapi netlist inti berubah (+64 sel walau HOLD=0),
    jadi ditinggalkan supaya semua angka tahap 6 tetap berlaku.
- **Cache data:** `rtl/ref/dcache.v`.
  - 16 KiB, direct-mapped (satu pembanding tag, tanpa pemilih way), baris
    64 byte.
  - Write-back, write-allocate. Di langkah 1 blocking penuh; sejak langkah 2
    diberi MSHR (lihat di bawah).
  - Alamat dengan bit 31 = 1 adalah DRAM dan di-cache. Alamat lain langsung ke
    SRAM 64 KiB di chip seperti sebelumnya (kode, stack, data kecil).
  - Larik tag dan data memakai `rtl/ref/sram_line.v`. Ini model perilaku yang
    tidak disintesis; energinya dihitung per akses dengan harga CACTI, sama
    seperti SRAM lain di repositori ini.
- **DRAM:** `tb/dram_model.v`.
  - 8 bank, baris 8 KiB, kebijakan open-page.
  - Latensi ujung ke ujung (pengendali, PHY, perangkat): row hit `T_HIT` = 60
    siklus, row miss `T_MISS` = 100 siklus. Pada 1 GHz itu 60 dan 100 ns,
    angka umum untuk sistem DDR4 yang dibebani. Keduanya parameter, jadi uji
    kepekaan tinggal mengganti angkanya.
  - Tulis bersifat posted.
  - Mencatat jumlah baca, tulis, aktivasi baris, dan row hit. Energi DRAM
    nantinya dihitung per peristiwa dari angka-angka ini.
- **Testbench:** `tb/tb_rv32_dram.v`.
  - Store ke 0x10004 menandai awal daerah yang diukur, supaya fase membangun
    data tidak ikut terhitung.
  - Mencetak dua baris: seluruh run dan daerah terukur saja.
- **Uji:** `tools/test-dram.sh`.

### Pemeriksaan
- sort, hash, dan parse (datanya di SRAM chip) memberi checksum dan jumlah
  siklus **persis sama** dengan inti polos: 85093, 54843, 208708. Jadi cache
  dan clock gate tidak menambah apa pun kalau tidak dipakai.
- chase cocok dengan checksum host (`a0db641a`); embed (`466fb36c`) dan
  hashget (`5fe03c22`) juga, dengan dan tanpa prefetch.

### Kalibrasi: chase

Angka di bawah dari model langkah 2 (DRAM dengan banyak permintaan); hasil
model langkah 1 hanya berbeda <0,1%.

| Besaran | Nilai |
| --- | --- |
| siklus daerah terukur | 1.827.449, yaitu **111,5 per langkah** |
| instruksi per langkah | 10,0 |
| cache miss | 16.377 (hampir satu per langkah; muatan kedua di baris yang sama hit) |
| siklus menunggu DRAM | 1.630.836, yaitu **99,6 per miss = 89% dari waktu** |
| siklus inti bekerja | 196.613, yaitu 12 per langkah |
| row hit DRAM | 1.138 dari 16.633 akses (6,8%) |

- **Lolos:** waktu ≈ N × latensi. Rata-rata latensi baca yang diharapkan
  0,932 × 100 + 0,068 × 60 ≈ 97,3 siklus. Ditambah 2 siklus mesin keadaan
  cache dan sedikit write-back, hasilnya 99,6.
- Row hit 6,8% sesuai perkiraan acak. 1 MiB tersebar di 8 bank × 16 baris,
  jadi peluang baris yang sama masih terbuka ≈ 1/16.
- **89% waktu S0 habis menunggu DRAM.** Ini sejalan dengan klaim "71–73% siklus
  terbuang" di postingan Blueshift, dan lebih buruk karena pointer chasing
  adalah kasus terberat.

## Langkah 2: S0+ dan dua beban kerja lagi (selesai)

### Yang ditambahkan
- **DRAM melayani banyak permintaan sekaligus** (`tb/dram_model.v`).
  - Setiap baca membawa id yang kembali bersama datanya, jadi urutan selesainya
    bisa acak.
  - Bank sibuk `T_RC` = 45 siklus setelah aktivasi baris, 4 siklus setelah row
    hit.
  - Bus data membawa satu baris per 4 siklus (16 GB/s pada 1 GHz, satu kanal
    DDR4-2133).
  - Tulis posted: diterima seketika, tetapi tetap memakai bank dan slot bus.
  - Dengan satu permintaan per waktu, perilakunya sama dengan model langkah 1.
- **Cache dengan MSHR dan petunjuk prefetch** (`rtl/ref/dcache.v`).
  - Sampai 8 baris sekaligus dalam perjalanan dari DRAM (8 MSHR).
  - Petunjuk prefetch berupa load dari alamat `0xC0000000 | a`. Ini setara
    instruksi `prefetch.r` dari ekstensi Zicbop RISC-V, tanpa mengubah inti.
    Kalau baris a belum ada dan belum diminta, cache mengirim permintaan tanpa
    menahan inti. Kalau MSHR penuh, petunjuknya dibuang.
  - Miss biasa tetap menahan inti (inti in-order tidak bisa jalan tanpa
    datanya), tetapi kalau barisnya sudah diminta lewat prefetch, ia cukup
    menunggu sisa waktunya.
  - Baris yang datang butuh dua siklus. Di siklus pertama (F1), clock inti
    berhenti satu siklus supaya port baca bebas untuk membaca baris yang akan
    diganti. Di siklus kedua (F2), baris baru ditulis, dan baris lama dikirim
    ke DRAM kalau kotor.
- **S0 dan S0+ memakai perangkat keras yang sama.** Bedanya hanya program: S0+
  menjalankan versi `-pf`.
  - embed: prefetch baris untuk lookup ke-q+4.
  - hashget: software pipelining dua tingkat. Bucket kueri q+8 di-prefetch.
    Bucket kueri q+4 (yang semestinya sudah di cache) dibaca, lalu simpul
    pertamanya di-prefetch. Simpul lebih jauh di rantai tidak bisa diminta
    lebih awal.

### Hasil (daerah terukur, T_MISS 100, T_HIT 60, 8 MSHR)

| Program | Sistem | Siklus per operasi | Instruksi per operasi | Menunggu DRAM | Baca DRAM per operasi |
| --- | --- | --- | --- | --- | --- |
| chase | S0 = S0+ | 111,5 | 10,0 | 89% | 1,00 |
| embed | S0 | 205,1 | 75,0 | 48% | 0,98 |
| embed | S0+ | **118,2** (1,73× lebih cepat) | 82,0 | 3% | 1,01 |
| hashget | S0 | 256,8 | 38,1 | 81% | 2,19 |
| hashget | S0+ | **194,9** (1,32× lebih cepat) | 55,0 | 64% | 2,40 |

Operasi berarti langkah (chase), lookup (embed), atau GET (hashget). Mentahnya
ada di `results/dram-s0.txt`.

### Artinya bagi S1
- **embed:** dengan prefetch, menunggu hampir hilang (3%). Yang tersisa adalah
  pekerjaan inti: 82 instruksi untuk menjumlah 16 angka, dengan CPI 1,4. S1
  tidak akan menang di sini hanya dengan menyembunyikan latensi. Ia harus
  memangkas instruksinya. Ini kembali ke separuh lain tesis kita: biaya memilih
  per instruksi. Penjelajah yang mengalirkan baris ke lajur vektor atau mesin
  loop adalah bentuk yang tepat.
- **hashget:** walau sudah diprefetch, 64% waktu masih menunggu, karena simpul
  kedua dan seterusnya di rantai baru diketahui alamatnya setelah simpul
  sebelumnya datang. Di sini penjelajah memori punya ruang paling besar:
  menelusuri banyak rantai sekaligus di dekat DRAM. Batas atasnya kira-kira
  2,8× terhadap S0+ kalau semua penantian hilang.
- **chase:** tidak ada yang membantu S0+. Penjelajah hanya bisa menang lewat
  latensi per lompatan yang lebih pendek, karena posisinya dekat DRAM.

### Batasan S0+ yang masih perlu diuji sebelum menyimpulkan
- Prefetch hashget masih sederhana. Teknik perangkat lunak yang lebih kuat
  (misalnya AMAC: beberapa GET dijalankan bergantian sebagai mesin keadaan)
  bisa menutup sebagian penantian rantai. S1 harus dibandingkan dengan itu
  juga.
- Jarak prefetch (4 dan 8) belum disetel. 8 MSHR belum divariasikan.
- Belum ada angka energi. Instruksi prefetch di S0+ menambah 9–45% instruksi,
  dan itu ada harganya.

## Langkah berikutnya
1. hashget versi AMAC sebagai S0+ terkuat.
2. S1: penjelajah memori + scratchpad.
3. Energi: logika di netlist ASAP7, SRAM dari CACTI, DRAM per peristiwa (sumber
   angkanya dicantumkan). Luas dalam µm².
4. Uji kepekaan: latensi 50, 100, 150 ns, MSHR, ukuran data, dan kecondongan
   kunci.
5. Konfirmasi waktu di papan Nexys Video dengan DDR3, tanpa menyentuh flash.
