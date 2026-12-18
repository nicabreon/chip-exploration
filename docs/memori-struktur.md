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

Data jauh lebih besar dari cache:
- **chase**: pointer chasing pada satu siklus acak. Kasus kalibrasi dan kasus
  tersulit bagi penjelajah.
- **embedding lookup**: baris-baris acak dari tabel besar (belum ada).
- **hash GET ala Redis**: hash kunci lalu telusuri bucket, kunci condong Zipf
  (belum ada).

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
  - Write-back, write-allocate, blocking.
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
  - Tulis bersifat posted (diakui setelah 4 siklus).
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
- chase cocok dengan checksum host (`a0db641a`).

### Kalibrasi: chase, 16384 simpul × 64 byte = 1 MiB (64× cache)

| Besaran | Nilai |
| --- | --- |
| siklus daerah terukur | 1.828.267, yaitu **111,6 per langkah** |
| instruksi per langkah | 10,0 |
| cache miss | 16.377 (hampir satu per langkah; muatan kedua di baris yang sama hit) |
| siklus menunggu DRAM | 1.631.654, yaitu **99,6 per miss = 89% dari waktu** |
| siklus inti bekerja | 196.613, yaitu 12 per langkah |
| row hit DRAM | 1.143 dari 16.633 akses (6,9%) |

- **Lolos:** waktu ≈ N × latensi. Rata-rata latensi baca yang diharapkan
  0,931 × 100 + 0,069 × 60 ≈ 97,2 siklus. Ditambah 2 siklus mesin keadaan
  cache dan sedikit write-back, hasilnya 99,6.
- Row hit 6,9% sesuai perkiraan acak. 1 MiB tersebar di 8 bank × 16 baris,
  jadi peluang baris yang sama masih terbuka ≈ 1/16.
- **89% waktu S0 habis menunggu DRAM.** Ini sejalan dengan klaim "71–73% siklus
  terbuang" di postingan Blueshift, dan lebih buruk karena pointer chasing
  adalah kasus terberat.

Ini baru langkah 1. Belum ada angka energi, dan belum ada pembanding S0+ atau
S1.

## Langkah berikutnya
1. Beban kerja embedding lookup dan hash GET (Zipf), dengan checksum host.
2. S0+: cache non-blocking (beberapa miss sekaligus) dan prefetch perangkat
   lunak.
3. S1: penjelajah memori + scratchpad.
4. Energi: logika di netlist ASAP7, SRAM dari CACTI, DRAM per peristiwa (sumber
   angkanya dicantumkan). Luas dalam µm².
5. Uji kepekaan: latensi 50, 100, 150 ns, ukuran data, dan kecondongan kunci.
6. Konfirmasi waktu di papan Nexys Video dengan DDR3, tanpa menyentuh flash.
