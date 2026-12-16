# Simulator sel: lompatan per operasi (tahap 2)

## Pertanyaan

Tahap 1 menunjukkan satu lompatan antar sel kira-kira semahal satu
penjumlahan 32 bit. Karena itu konsep ini hanya hemat bila nilai yang
dipindah dipakai berkali-kali sebelum pindah lagi. Tahap 2 menghitung berapa
lompatan yang benar-benar dibutuhkan per operasi (h) pada empat jenis
pekerjaan dari dokumen konsep, lalu berapa bagian energi yang habis untuk
komunikasi.

Usulan gerbang dari tahap 1: porsi komunikasi ≤ 25% untuk pekerjaan AI.

## Simulator

Kode ada di `sim/`, dalam Rust tanpa pustaka luar. Jalankan
`tools/measure-sim.sh`; selesai dalam sekitar 4 detik.

- **Program** berupa graf *dataflow*. Setiap simpul sudah ditempatkan di
  sebuah sel. Penempatan ditulis tangan per pekerjaan, belum oleh kompiler.
- **Setiap siklus:**
  - setiap sel menjalankan paling banyak satu simpul yang masukannya sudah
    lengkap;
  - setiap tautan antar tetangga memindahkan paling banyak 32 bit per arah.
- **Nilai yang dipakai di banyak sel** dikirim sebagai satu pohon
  *multicast* XY, sehingga setiap tautan di pohon itu dilewati sekali.
- **Setiap hasil dicek:**
  - nilai keluaran dibandingkan dengan jawaban acuan yang dihitung terpisah
    dari graf (FFT dibandingkan dengan DFT langsung);
  - jumlah lompatan dibandingkan dengan rumusnya.

  Kalau ada yang meleset, sapuan berhenti. Semuanya cocok persis.
- **Uji di `sim/tests/sim.rs`** memeriksa:
  - pohon *multicast*;
  - satu lompatan per siklus;
  - lebar tautan untuk nilai 8, 32, dan 64 bit;
  - kebenaran keempat pekerjaan;
  - hasil yang sama di setiap jalan.
- **Energi** memakai angka tahap 1 pada kabel 100 µm:
  - satu lompatan flit 32 bit = 293 fJ;
  - `add32` = 256 fJ, `mac8` = 221 fJ, `mac32` = 937 fJ;
  - setengah *butterfly* FFT dihitung 2 `mac32` + 1 `add32`. Angka ini
    turunan, bukan hasil ukur.

## Hasil (diukur di simulator)

Kolom "porsi komunikasi" = energi lompatan / (energi lompatan + energi
operasi). Energi SRAM lokal tidak dihitung; lihat batas di bawah.

### Per elemen: `y = a·x + b`, 1.024 elemen per sel

| Mesh | h (flit/operasi) | Porsi komunikasi | ALU sibuk |
| --- | --- | --- | --- |
| 4×4 | 0,0018 | 0,1% | 99% |
| 32×32 | 0,0020 | 0,1% | 94% |

Hanya `a` dan `b` yang berpindah, sekali ke setiap sel.

### Reduksi: jumlah semua elemen, 1.024 elemen per sel

| Mesh | h | Porsi komunikasi | ALU sibuk |
| --- | --- | --- | --- |
| 4×4 | 0,0009 | 0,1% | 99% |
| 32×32 | 0,0010 | 0,1% | 89% |

Satu jumlah sementara per sel, satu lompatan masing-masing.

### Lapisan AI: `Y = W·X`, INT8, bobot diam, 512×512, batch 4

| Mesh | Blok bobot per sel | Bobot per sel | h | Porsi komunikasi | ALU sibuk |
| --- | --- | --- | --- | --- | --- |
| 2×2 | 256×256 | 64 KiB | 0,0024 | 0,3% | 100% |
| 8×8 | 64×64 | 4 KiB | 0,017 | 2,2% | 100% |
| 32×32 | 16×16 | 256 B | 0,071 | 8,6% | 92% |
| 64×64 | 8×8 | 64 B | 0,137 | 15,2% | 61% |

Dengan rumus yang sama (dicek sama persis dengan simulator), porsinya hanya
bergantung pada ukuran blok bobot per sel, bukan pada lebar mesh:

| Blok bobot per sel | Bobot per sel | h | Porsi komunikasi |
| --- | --- | --- | --- |
| 4×4 | 16 B | 0,31 | 29% |
| 8×8 | 64 B | 0,16 | 17% |
| 32×32 | 1 KiB | 0,039 | 4,9% |
| 128×128 | 16 KiB | 0,0098 | 1,3% |

### FFT radix-2, 65.536 titik kompleks 64 bit

| Mesh | Titik per sel | h | Porsi komunikasi | ALU sibuk | Tautan sibuk |
| --- | --- | --- | --- | --- | --- |
| 4×4 | 4.096 | 0,75 | 9,4% | 89% | 22% |
| 8×8 | 1.024 | 1,75 | 19,4% | 62% | 31% |
| 16×16 | 256 | 3,75 | 34,1% | 35% | 36% |
| 32×32 | 64 | 7,75 | 51,6% | 19% | 37% |

Rumus untuk mesh yang lebih lebar, 64 titik per sel. Kolom jalur ekspres
hanya menghitung energi kabel per jarak sel, tanpa *router* di sel yang
dilewati. *Repeater* dan *router* di ujung jalur belum dihitung, jadi kolom
itu adalah asumsi.

| Mesh | h | Porsi, lompatan biasa | Porsi, jalur ekspres |
| --- | --- | --- | --- |
| 64×64 | 14 | 66% | 37% |
| 256×256 | 46 | 87% | 66% |
| 1024×1024 | 157 | 96% | 87% |

## Apa artinya

1. **Gerbang usulan untuk AI lolos dengan jarak lebar.** Porsi komunikasi di
   bawah 25% begitu setiap sel memegang blok bobot 8×8 (64 B). Dokumen konsep
   menyebut puluhan KiB per sel. Dengan 16 KiB, porsinya sekitar 1%.
   Lalu lintasnya didominasi jumlah sementara 32 bit yang dijumlah
   sepanjang baris, bukan aktivasi 8 bit.
2. **Per elemen dan reduksi praktis bebas komunikasi** (0,1%). Ini sesuai
   prinsip 1: data besar diam.
3. **FFT dan pekerjaan sejenisnya tidak cocok untuk wilayah selebar
   *wafer*.**
   - Porsi komunikasinya naik mengikuti lebar mesh, bukan mengikuti data per
     sel: setiap titik harus menyeberang sejauh (lebar − 1) di x dan di y.
   - Pada 32×32 sel, separuh energi untuk komunikasi; pada 1024×1024,
     96%.
   - Jalur ekspres menurunkannya, tetapi kabelnya sendiri tetap sepanjang
     jarak yang ditempuh.
   - Dua konsekuensi untuk kernel penata ruang: pekerjaan seperti ini perlu
     diberi wilayah yang padat dan kecil, dan biayanya perlu dilaporkan
     terus terang, bukan dijanjikan hemat. Dokumen konsep memang sudah
     menulis "tetap mahal". Sekarang ada angkanya.
4. **Waktu, bukan energi, yang lebih dulu menderita pada blok kecil.**
   - ALU sibuk turun ke 61% (AI, blok 8×8) dan 19% (FFT, 64 titik per sel).
   - Tautan tidak penuh (paling sibuk 37%). Penyebabnya adalah latensi
     rantai reduksi dan tahap FFT yang saling menunggu, bukan lebar
     tautan.

## Batas dan asumsi

| Hal | Status | Akibat |
| --- | --- | --- |
| Energi baca SRAM lokal | **Tidak dihitung.** ASAP7 terbuka tidak punya model dayanya | Setiap MAC membaca satu bobot. Bila baca SRAM semahal MAC, energi AI kira-kira dua kali lipat dan porsi komunikasi justru turun. Ini sekarang angka tak diketahui yang terbesar |
| Energi pemicu *dataflow* (tabel token yang menunggu) | **Tidak dihitung** | Mesin *dataflow* nyata membayar pencocokan token per operasi; ini perlu diukur di RTL tahap 3 |
| Penempatan | Ditulis tangan, mendekati ideal | Kompiler nyata bisa lebih buruk |
| Antrean *router* | Tak terbatas; terdalam 4.096 nilai (FFT 4×4) | Energi tidak berubah; siklus bisa lebih lama dengan kendali aliran nyata |
| Nilai 8 bit | Dianggap berbagi flit dengan sempurna | Lompatan aktivasi sedikit diremehkan |
| Aktivasi lapisan AI | Dianggap sudah ada di baris atas | Lapisan berikutnya bisa memakai orientasi berganti (bobot ditransposisi) supaya keluaran di kolom 0 langsung menjadi masukannya; belum disimulasikan |
| Jalur ekspres | Hanya di rumus, tidak di simulator | Lihat asumsi di atas |
| Satu operasi per sel per siklus, rute XY saja | Penyederhanaan | — |
| Energi per operasi dan lompatan | Dari tahap 1 (ASAP7, data acak, kabel 0,2 fF/µm asumsi) | Semua batas tahap 1 ikut terbawa |

## Langkah berikutnya

- **Energi baca SRAM lokal.** Ini celah terbesar. Pilihannya: CACTI
  (model analitik) atau *compiler* SRAM terbuka. Keduanya perlu diunduh,
  jadi tanya pemilik dulu.
- **Tahap 3, RTL satu sel.** Isinya ALU, pemicu *dataflow*, dan *router*
  dengan satu tahap register dan *clock gating*. Energinya diukur dengan
  alat tahap 1 dan perilakunya dibandingkan dengan simulator ini.
