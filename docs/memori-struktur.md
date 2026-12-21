# Memori yang tahu struktur data

Tahap ini menguji satu konsep: **memori yang tahu struktur datanya sendiri dan
mengalirkan data ke CPU, dibanding sistem biasa (CPU + cache + DRAM).** Gagasan
ini dipopulerkan Blueshift Memory dengan nama "Cambridge Architecture". Rancangan
internal mereka tidak dipublikasikan, jadi yang diuji di sini adalah versi kita
sendiri, diukur dengan alur yang sama seperti tahap-tahap sebelumnya.

Tahap ini menggantikan "gerbang tahap 7" yang lama. Konsepnya sama, kini tanpa
sel: pengembangan sel dihentikan setelah tahap 6.

## Hipotesis dan cara gagalnya

Dengan inti, clock, DRAM, dan total SRAM yang sama, sistem dengan **walker** menyelesaikan beban kerja memory-bound lebih cepat (siklus per lookup)
dan lebih hemat (pJ per lookup, termasuk DRAM) daripada sistem biasa yang sudah
dioptimalkan sebaik mungkin. Walker adalah mesin di dekat DRAM yang
diberi deskripsi struktur data, lalu mengambil datanya sendiri secara berurutan
dan berlapis.

Hipotesis ini **gagal** kalau:
- sistem biasa yang dibantu cache non-blocking dan prefetch perangkat lunak
  mendekati hasilnya; atau
- luas chip untuk walker ternyata lebih berguna dipakai sebagai cache
  tambahan.

## Tiga sistem

| Sistem | Isi | Gunanya |
| --- | --- | --- |
| S0 | inti RV32I + cache D 16 KiB (blocking) + DRAM | gambaran CPU sederhana biasa |
| S0+ | S0 + cache non-blocking + prefetch perangkat lunak | pembanding kuat; tanpa ini hasilnya tidak jujur |
| S1 | inti RV32I + walker + scratchpad + DRAM | konsep "memori paham struktur" |

## Beban kerja

Datanya jauh lebih besar dari cache. Inputnya (indeks, kunci) dibuat sebelum
daerah terukur dan disimpan di SRAM chip. Semua dicek dengan checksum host.
- **chase** (`bench/chase.c`): pointer chasing satu siklus acak, 16.384 simpul
  × 64 byte = 1 MiB. Kasus kalibrasi dan kasus tersulit bagi walker.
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
  hashget (`e4a2bc35` sejak langkah 3) juga, dengan dan tanpa prefetch.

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
| chase | S0 | 111,5 | 10,0 | 89% | 1,00 |
| chase | S0+ (prefetch atau AMAC) | tidak berlaku: sama dengan S0 | | | |
| embed | S0 | 205,1 | 75,0 | 48% | 0,98 |
| embed | S0+ (prefetch) | **118,2** (1,73× lebih cepat) | 82,0 | 3% | 1,01 |
| embed | S0+ (AMAC, langkah 3) | 132,6 (1,55× lebih cepat) | 91,4 | 4% | 1,03 |
| hashget | S0 | 260,8 | 42,1 | 79% | 2,19 |
| hashget | S0+ (prefetch 2 tingkat) | **198,9** (1,31× lebih cepat) | 59,0 | 63% | 2,40 |
| hashget | S0+ (AMAC, langkah 3) | **159,7** (1,63× lebih cepat) | 125,4 | 7% | 2,29 |

Operasi berarti langkah (chase), lookup (embed), atau GET (hashget). Mentahnya
ada di `results/dram-s0.txt`. Angka hashget di sini dari langkah 3, setelah
checksum-nya diubah supaya tidak bergantung pada urutan selesainya GET (AMAC
menyelesaikan GET tidak berurutan). Perubahan itu menambah 4 instruksi per GET
dibanding angka langkah 2 (38,1 → 42,1); urutannya tetap sama.

### Artinya bagi S1
- **embed:** dengan prefetch, menunggu hampir hilang (3%). Yang tersisa adalah
  pekerjaan inti: 82 instruksi untuk menjumlah 16 angka, dengan CPI 1,4. S1
  tidak akan menang di sini hanya dengan menyembunyikan latensi. Ia harus
  memangkas instruksinya. Ini kembali ke separuh lain tesis kita: biaya memilih
  per instruksi. Walker yang mengalirkan baris ke lajur vektor atau mesin
  loop adalah bentuk yang tepat.
- **hashget:** walau sudah diprefetch, 64% waktu masih menunggu, karena simpul
  kedua dan seterusnya di rantai baru diketahui alamatnya setelah simpul
  sebelumnya datang. Di sini walker punya ruang paling besar:
  menelusuri banyak rantai sekaligus di dekat DRAM. Batas atasnya kira-kira
  2,8× terhadap S0+ kalau semua penantian hilang.
- **chase:** tidak ada yang membantu S0+. Walker hanya bisa menang lewat
  latensi per lompatan yang lebih pendek, karena posisinya dekat DRAM.

### Batasan S0+ yang masih perlu diuji sebelum menyimpulkan
- Prefetch hashget dua tingkat masih sederhana. Langkah 3 menguji teknik yang
  lebih kuat (AMAC).
- Jarak prefetch (4 dan 8) belum disetel. 8 MSHR belum divariasikan.
- Belum ada angka energi. Instruksi prefetch di S0+ menambah instruksi: 9%
  untuk embed, 40% untuk hashget dua tingkat.

## Langkah 3: AMAC, S0+ terkuat untuk hashget (selesai)

### Apa itu
AMAC (Kocberber dkk., VLDB 2015) menjalankan G = 8 GET sekaligus (sebanyak
MSHR cache), masing-masing sebagai mesin keadaan kecil.
- Setiap slot meminta (prefetch) bucket atau simpul berikutnya, lalu memberi
  giliran ke slot lain.
- Saat gilirannya kembali, barisnya semestinya sudah di cache. Dengan begitu
  simpul kedua dan seterusnya di rantai pun ikut tersembunyi.
- Ini cara perangkat lunak terbaik yang dikenal untuk menelusuri struktur
  berantai di CPU biasa. Kodenya di `bench/hashget.c` dengan `-DAMAC`,
  dijalankan sebagai `hashget-amac`.

### Hasil
Ada di tabel langkah 2: **159,7 siklus per GET, 1,63× lebih cepat dari S0,
menunggu DRAM tinggal 7%.**

Untuk kelengkapan, embed juga dibuat versi AMAC (`embed-amac`, 8 slot).
Hasilnya 132,6 siklus per lookup, **lebih lambat dari prefetch biasa**
(118,2). Prefetch biasa sudah menyembunyikan hampir semua penantian, jadi AMAC
hanya menambah pembukuan slot (91,4 vs 82,0 instruksi). AMAC berguna kalau
alamat berikutnya bergantung pada data (rantai hashget), bukan kalau alamatnya
sudah diketahui sejak awal (embed).

chase tidak punya versi prefetch maupun AMAC, dan bukan karena belum dicoba.
Programnya hanya satu rantai: alamat langkah k+1 baru diketahui setelah data
langkah k datang, dan tidak ada pekerjaan bebas lain untuk disisipkan.
Prefetch tidak punya alamat untuk diminta, dan AMAC tidak punya GET lain untuk
dijalankan bergantian. Jadi S0+ untuk chase sama persis dengan S0. Yang bisa
memotongnya hanya latensi per lompatan yang lebih pendek.

Tapi instruksinya naik **3× (42,1 → 125,4 per GET)**. Keadaan 8 slot tidak
muat di register, jadi setiap GET juga membaca SRAM 14,8 kali dan menulisnya
11,5 kali (S0: 2 dan 0). Waktunya sekarang habis untuk inti yang bekerja
(148 siklus per GET, CPI 1,18), bukan untuk menunggu.

### Temuan: menyembunyikan latensi dengan perangkat lunak mengubah menunggu menjadi memutuskan
Polanya sama di embed dan hashget. Begitu prefetch atau AMAC menghapus
penantian, hambatan pindah ke instruksi inti:
- embed: 82 instruksi untuk menjumlah 16 angka.
- hashget AMAC: 125 instruksi per GET. Sebagian besar adalah buku-besar: slot
  mana yang gilirannya, sedang di keadaan apa, dan baris mana yang diminta
  berikutnya.

Itu persis biaya memilih per operasi yang kita ukur di tahap 6, kini
muncul di sisi memori. CPU biasa bisa menyembunyikan DRAM, tetapi harus
membayarnya dengan memutuskan lebih banyak, satu instruksi demi satu.

### Target S1 yang kini jelas
- **hashget:** setiap GET butuh rata-rata 2,29 baris DRAM yang saling
  bergantung (±230 siklus latensi). Dengan 8 penelusuran sekaligus di
  perangkat keras, batasnya ±29 siklus per GET. Bus DRAM bukan batasnya
  (2,29 × 4 = 9 siklus per GET). Inti cukup menyerahkan kunci dan mengambil
  nilainya, sekitar 10 instruksi. Jadi ruang S1 terhadap AMAC kira-kira
  **5×** waktu, dan energinya juga turun karena 115 instruksi per GET hilang.
  Ini perkiraan; S1 yang akan mengukurnya.
- **embed:** walker yang hanya mengisi scratchpad tidak cukup, karena inti
  masih harus menjalankan 82 instruksi per baris. S1 untuk embed harus
  memasangkan walker dengan lajur vektor atau penjumlah di jalur
  datanya.
- **chase:** hanya latensi per lompatan yang bisa dipotong.

## Langkah 4: chase yang ditata ulang oleh perangkat lunak (selesai)

### Pertanyaan
Satu rantai bergantung tidak bisa dipercepat dengan prefetch atau AMAC, karena
N lompatan bergantung butuh paling sedikit N × latensi. Jalan keluarnya
mengubah struktur: menata ulang letak simpul supaya urutan penelusuran sama
dengan urutan alamat. Inilah gagasan "memori yang menata dirinya" ala
Blueshift. Langkah ini mengukur berapa ongkosnya kalau CPU biasa yang
melakukannya, sebagai pembanding untuk versi perangkat keras nanti.

### Programnya (`bench/chaselin.c`)
Rantai acak yang sama dengan chase (benih dan simpul sama), lalu dua fase yang
diukur terpisah:
1. **Tata ulang:** telusuri list lama sekali, salin setiap simpul ke area baru
   sesuai urutan penelusuran (simpul ke-k di baris ke-k), dan set `next`-nya
   ke k+1.
   - List ini satu-satunya pemegang pointernya, jadi tidak ada pointer lain
     yang perlu diperbaiki. Pada umumnya semua pointer itu perlu diperbaiki,
     dan itu menambah ongkos.
2. **Telusuri list baru**, tetap lewat field `next`-nya.

Versi `-pf` memberi petunjuk prefetch 8 simpul di depan, baik untuk tujuan
salinan maupun untuk penelusuran list baru. Ini berlaku karena letaknya kini
berurutan. Testbench kini mencetak baris "phase" untuk setiap tanda tambahan.

### Hasil (per simpul)

| Fase | Versi | Siklus | Instruksi | Menunggu | Baca / tulis DRAM | Row hit DRAM |
| --- | --- | --- | --- | --- | --- | --- |
| Telusuri list acak (chase, S0) | – | 111,5 | 10,0 | 89% | 1,00 / 0,02 | 7% |
| Tata ulang | tanpa petunjuk | 180,3 | 10,0 | 93% | 2,00 / 1,01 | 56% |
| Tata ulang | `-pf` | 122,5 | 17,0 | 84% | 2,03 / 1,01 | 56% |
| Telusuri list baru | tanpa petunjuk | 75,3 | 11,0 | 83% | 1,00 / 0,01 | 99% |
| Telusuri list baru | `-pf` | **21,0** | 18,0 | **4,8%** | 1,00 / 0,01 | 99% |

Sumber: `results/dram-s0.txt`, baris `phase` (tata ulang) dan `region`
(telusuri list baru).

### Yang terbaca
- **Penelusuran sesudah ditata ulang mencapai target: tunggu 4,8%, 5,3× lebih
  cepat** dari list acak (21,0 vs 111,5 siklus).
  - Sisa penantiannya tepat satu siklus per baris: siklus F1 saat cache
    menerima baris dari DRAM. Jadi penantian DRAM-nya sendiri sudah hilang.
  - Tanpa petunjuk prefetch, letak berurutan hanya membantu lewat row hit
    DRAM (latensi 60, bukan 100), jadi 75,3 siklus.
- **Petunjuk prefetch hampir menggandakan instruksi** di loop sekecil ini
  (10 → 18). Prefetcher sekuensial di perangkat keras akan menghapus ongkos
  ini. CPU modern punya prefetcher itu; cache kita belum.
- **Menata ulang mahal: 122,5 siklus per simpul**, lebih mahal dari satu kali
  penelusuran list acak. Penataan tidak bisa lepas dari penelusuran list lama,
  yang tetap satu rantai bergantung. Ditambah lagi, setiap simpul baru harus
  dibaca dulu dari DRAM sebelum ditulis (cache write-allocate), dan ditulis
  balik nanti. Lalu lintas DRAM-nya 2 baca + 1 tulis per simpul.
- **Titik impas: sekitar 1,35 penelusuran.** Penataan ulang oleh perangkat
  lunak rugi kalau list hanya ditelusuri sekali, dan untung sejak penelusuran
  kedua:

| Jumlah penelusuran | List acak (juta siklus) | Tata ulang + telusuri (juta siklus) | Untung |
| --- | --- | --- | --- |
| 1 | 1,83 | 2,35 | 0,78× (rugi) |
| 2 | 3,65 | 2,69 | 1,36× |
| 10 | 18,3 | 5,45 | 3,4× |
| banyak | – | – | mendekati 5,3× |

### Apa yang bisa diubah oleh penataan di sisi memori (S1)
Ongkos 122,5 siklus per simpul di atas adalah sasaran perangkat keras:
- Penelusuran list lama tetap rantai bergantung, tetapi latensi per lompatan
  lebih pendek karena mesinnya dekat DRAM.
- Tidak ada instruksi CPU (sekarang 17 per simpul), dan data tidak lewat cache
  maupun bus ke CPU.
- Tidak perlu membaca simpul tujuan sebelum menulisnya, karena satu baris
  penuh ditulis sekaligus. Lalu lintasnya 1 baca + 1 tulis, bukan 2 + 1.
- Bisa dikerjakan di latar belakang saat CPU melakukan hal lain, sehingga
  titik impasnya bergeser ke bawah 1.
Seberapa besar keuntungan itu, S1 yang akan mengukurnya.

## Langkah 5: S1 untuk hashget, walker di sisi DRAM (selesai, waktu saja)

### Rancangan (`rtl/ref/walker.v`, dapat disintesis)
- Letaknya di samping pengendali DRAM. Antrean pengendali (`tb/mem_arb.v`)
  menggabungkan permintaan cache dan walker, satu per siklus.
- **Bentuk tabel ditetapkan sekali** lewat register: alamat larik bucket,
  alamat simpul 0, ukuran simpul, dan posisi word key, value, dan next.
  Inilah "putuskan sekali".
- Per GET, CPU hanya menulis kunci dan nomor bucket, lalu membaca nilainya.
  CPU tidak menjalankan satu instruksi pun dari penelusurannya.
- Walker menelusuri sampai C rantai sekaligus (C konteks). Setiap baris
  yang datang langsung diputuskan: cocok, lanjut ke `next`, atau selesai.
- Antrean permintaan dan hasil masing-masing 16. Hasil membawa tag urutan GET,
  karena GET bisa selesai tidak berurutan.
- Membaca hasil saat antrean kosong membuat clock inti berhenti sampai ada
  hasil (sinyal baru `s_wait` di cache), jadi tanpa polling.
- Register ada di 0x20000; inti RV32I tetap tidak diubah.

### Koherensi: ongkos yang harus ikut dibayar
Run pertama memberi checksum salah. Tabel dibangun lewat cache write-back, jadi
sebagian baris terbaru masih kotor di cache dan belum sampai ke DRAM, padahal
walker membaca DRAM langsung. Perbaikannya: cache mendapat perintah
**clean** (store ke 0x30000) yang menulis semua baris kotor ke DRAM. Program
memanggilnya sebelum menyerahkan tabel. Ongkosnya (sekitar 2 siklus per baris
cache, 512 siklus + tulis-balik) ikut dihitung di daerah terukur.

### Hasil hashget (per GET)

| Sistem | Siklus | Lebih cepat dari S0 | Instruksi | Menunggu | Baca DRAM |
| --- | --- | --- | --- | --- | --- |
| S0 | 260,8 | – | 42,1 | 79% | 2,19 |
| S0+ prefetch | 198,9 | 1,31× | 59,0 | 63% | 2,40 |
| S0+ AMAC | 159,7 | 1,63× | 125,4 | 7% | 2,29 |
| **S1, 8 konteks** | **55,4** | **4,71×** (2,88× dari AMAC) | **31,0** | 30% | **4,26** |
| S1, 16 konteks | 43,2 | 6,04× (3,70× dari AMAC) | 31,0 | 9,8% | 4,26 |
| S1, 8 konteks, 30 siklus lebih dekat | 43,3 | 6,02× | 31,0 | 10% | 4,26 |
| S1, 16 konteks, 30 siklus lebih dekat | 42,3 | 6,16× | 31,0 | 8,0% | 4,26 |

"Lebih dekat" (`T_NEAR`) adalah anggapan bahwa akses walker 30 siklus
lebih singkat, karena tidak melewati jalur cache. Angka bawaannya 0 (tidak ada
keuntungan), supaya hasil utama tidak bergantung pada anggapan itu.

### Yang terbaca
- **S1 menang jauh dari CPU biasa terbaik: 2,9–3,7× lebih cepat dari AMAC,
  dengan instruksi 4× lebih sedikit** (31 vs 125). Keputusan "ke mana
  berikutnya" pindah dari instruksi CPU ke perangkat keras yang ditetapkan
  sekali.
- **Dengan 8 konteks, walker yang jadi hambatan.** Setiap GET butuh 4,26
  akses berurutan × sekitar 100 siklus ≈ 430 siklus, dibagi 8 konteks ≈ 54
  siklus per GET, cocok dengan 55,4 yang terukur. Dengan 16 konteks, atau
  dengan latensi lebih pendek, hambatannya pindah ke inti: 31 instruksi ≈ 39
  siklus per GET. Di titik itu menambah konteks tidak membantu lagi (16
  konteks + 30 siklus lebih dekat hanya 42,3).
- **Menunggu belum di bawah 5%.** Sisa 8–10% adalah inti yang menunggu hasil.
  Untuk turun lagi, inti harus punya pekerjaan lain (misalnya memproses nilai
  yang sudah ada), atau jumlah konteks harus menutup seluruh latensi.
- **Walker membaca DRAM hampir 2× lebih banyak** (4,26 vs 2,19–2,40 baris
  per GET). Ia tidak punya cache, jadi bucket dan simpul kunci populer
  (kuncinya condong Zipf) yang di S0 sering hit di cache, kini selalu dibaca
  dari DRAM. Untuk energi ini bisa menentukan, karena satu baca baris DRAM jauh
  lebih mahal dari satu instruksi. Perlu diukur sebelum menyimpulkan S1 lebih
  hemat. Perbaikan yang mungkin: cache kecil di walker untuk baris populer,
  atau walker memeriksa cache CPU dulu.
- **Perkiraan saya sebelumnya terlalu optimis** (±29 siklus per GET, 5× dari
  AMAC). Penyebabnya dua: jumlah baca DRAM per GET ternyata 4,26 bukan 2,29,
  dan ongkos inti 31 instruksi per GET.

## Langkah 6: S1 di papan, dengan Rocket 64-bit dan DDR3 (selesai, waktu saja)

Rinciannya di `docs/papan-rocket.md`. Walker yang sama dipasang di samping
pengendali DDR3 papan Nexys Video, bersama inti Rocket 64-bit yang menjalankan
Linux. Untuk hashget dengan tabel dan kunci yang sama:

| Sistem | 2.048 GET | Terhadap S0+ |
| --- | --- | --- |
| S0+ (prefetch, huge page): terbaik di papan | 8,89 ms | 1 |
| S1, perintah satu per satu | 4,20 ms | 2,1× |
| S1, borongan, satu port DRAM per bank | **1,76 ms** | **5,0×** |

Waktu S1 sudah termasuk menyerahkan tabel dari cache ke DRAM, rata-rata 0,5 ms
(`rtl/board/walk_clean.v`).

- Arahnya sama dengan simulasi: S1 menang jauh dari perangkat lunak terbaik.
  Angkanya tidak bisa dibandingkan langsung, karena inti, clock, dan DRAM-nya
  berbeda, dan mode borongan belum ada di simulasi langkah 5.
- **Memberi perintah per GET pun sudah terlalu mahal.** Dengan perintah satu
  per satu, walker lebih banyak menunggu CPU. Satu perintah untuk seluruh
  larik menghapus itu: "putuskan sekali" berlaku juga untuk cara menyuruh
  walker.
- **Serah-terima tabel bisa murah kalau dicatat siapa yang memegang apa.**
  Membersihkan cache dengan cara kasar makan 17,7 ms; dengan satu bit per baris
  tabel, 0,5 ms.
- Bitstream borongan yang pertama salah menjawab satu dari 1,4 juta GET. Sudah
  diperbaiki dan angkanya diukur ulang (`docs/papan-rocket.md`).

## Langkah berikutnya
1. **Pembanding *out-of-order*.** Inti yang bisa menumpuk miss sendiri adalah
   lawan terberat walker.
2. **Energi** untuk semua sistem: logika di netlist ASAP7 (termasuk walker),
   SRAM dari CACTI, DRAM per peristiwa, dan luas dalam µm²
   (`tools/measure-dram-energy.sh` sudah ada, belum dijalankan sampai selesai).
   Ini yang menentukan apakah 4,26 baca DRAM per GET tertutup oleh instruksi
   yang hilang.
3. Cache kecil untuk walker (baris populer).
4. S1 untuk chase: penata ulang di sisi memori. Untuk embed: walker +
   penjumlah (selesai di papan, `docs/papan-rocket.md`; belum di simulasi ini).
5. Uji kepekaan: latensi 50, 100, 150 ns, MSHR dan jumlah slot AMAC, ukuran
   data, dan kecondongan kunci.
