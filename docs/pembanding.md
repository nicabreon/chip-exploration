# Tahap 6: pembanding empiris

## Hasil A: lapisan AI, sel vektor lawan larik sistolik (terukur)

Sel vektor melawan larik sistolik: **seri dalam energi pada batch sedang,
sistolik lebih hemat dan jauh lebih padat pada batch besar, sel menang pada
batch kecil.** Di tingkat unit hitung, sel tidak mengalahkan akselerator khusus.

Cara ukur sama untuk keduanya: ASAP7 RVT TT, yosys + abc, simulasi *netlist*
iverilog, energi dari `tools/liberty.py`; baca SRAM 128 bit 540 fJ (CACTI
16 KiB, skala 7 nm diasumsikan). Mode jam terbaik masing-masing: sel `sleep`
(blok tidur saat diam), sistolik `gated`.

| Calon | MAC/siklus | Pemakaian | fJ/MAC logika | fJ/MAC SRAM | **fJ/MAC** | Luas logika | **MAC/siklus per mm²** |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Sel L = 1 (mesin + *router*) | 0,96 | 96% | 841 | 34 | **875** | 1.501 µm² | 640 |
| Sel L = 4 | 3,5 | 87% | 410 | 34 | **444** | 1.642 µm² | 2.110 |
| Sel L = 8 | 6,1 | 77% | 336 | 34 | **370** | 1.843 µm² | 3.330 |
| Sel L = 16 | 10,0 | 62% | 290 | 34 | **323** | 2.223 µm² | **4.490** |
| Sistolik 16×16, batch 4 | 34 | 13% | 436 | 27 | **463** | 16.800 µm² | 2.030 |
| Sistolik 16×16, batch 16 | 114 | 44% | 282 | 21 | **303** | 16.800 µm² | 6.770 |
| Sistolik 16×16, batch 64 | 217 | 85% | 240 | 20 | **259** | 16.800 µm² | **12.920** |

- Sel: mesin dari `LANES="1 4 8 16" tools/measure-cell.sh`, ditambah *router*
  316 µm² untuk luas. Energi lompatan *router* belum masuk (perkiraan +2 sampai
  +15 fJ/MAC, bergantung pemetaan).
- Sistolik: `tools/measure-sys.sh` (`rtl/ref/sys_array.v`), 4 petak bobot per
  ukuran batch, termasuk register *skew*. SRAM dihitung untuk baris bobot,
  vektor masukan, dan hasil (baca dan tulis, 4 per baris).
- Tanpa *clock gating*, sistolik 1.103 / 448 / 307 fJ/MAC (batch 4 / 16 / 64).
- Luas tidak memuat SRAM: sel membawa 16 KiB per sel, sistolik juga butuh
  buffer di luar larik.
- Frekuensi belum diukur (belum ada STA untuk ASAP7); MAC/siklus per mm²
  mengasumsikan frekuensi yang sama.
- **Derau sintesis:** mesin L = 1 yang ditulis ulang memberi 841 fJ, padahal
  sel v0.2 dengan logika yang sama terukur 992 fJ. Selisih di bawah ±15%
  dianggap seri.

Bacaannya:

| Batch | Energi | Kepadatan |
| --- | --- | --- |
| 4 | sel 1,4× lebih hemat | sel 2,2× lebih padat |
| 16 | seri (323 lawan 303 fJ) | sistolik 1,5× lebih padat |
| 64 | sistolik 1,25× lebih hemat | sistolik 2,9× lebih padat |

1. Satu pengendali untuk 16 MAC memotong energi per MAC dari 875 ke 323 fJ
   (2,7×) dan luas per MAC 11×. Tuas yang dicatat di tahap 3 terbukti.
2. Sel L = 16 hanya memakai 62% lajurnya: tiap token butuh ≈2 siklus
   *dispatch* untuk 4 siklus kerja. *Dispatch* yang tumpang-tindih adalah
   perbaikan berikutnya.
3. Separuh luas sel adalah biaya fleksibilitas (tabel tugas, pemicu, *router*,
   tag, anggaran). Keunggulan lautan sel untuk AI, bila ada, harus datang dari
   tingkat sistem: bobot yang diam di SRAM tanpa DRAM, batch kecil, dan banyak
   program terisolasi. Itu belum diukur.

Sel vektor: parameter `L` di `rtl/cell/cell_engine.v`. Ia lulus uji fungsi
dengan *checksum* yang sama untuk L = 1, 2, 4, 8, 16. Syaratnya: n kelipatan
L, dan akumulator awal serta alamat bobot sejajar L. Mesh dan papan masih
memakai L = 1.

## Hasil B: kode penuh keputusan, sel aliran data lawan CPU *in-order*

Untuk pengurutan, tabel *hash*, dan pengurai teks, **lautan sel memakai
2,8–3,7× energi dan ±15× luas logika inti RV32I *in-order* sederhana, dengan
kecepatan setara (1 lompatan per token) sampai 1,5× lebih lambat (2
lompatan).** Ini jawaban terukur untuk pertanyaan terbuka ke-5 di dokumen
konsep: bagian umum konsep, dalam bentuk sel aliran data, lebih boros dari
CPU biasa.

### Cara ukur

- Program: `bench/sort.c` (quicksort 512 bilangan), `bench/hash.c` (tabel
  *hash* 1024 slot, 512 sisip, 1024 cari), `bench/parse.c` (CSV 160 baris).
  RV32I tanpa kali/bagi, `-O2`, GCC 13.2. *Checksum* dari versi PC menjadi
  jawaban yang harus sama di setiap mesin.
- **CPU**: `rtl/ref/rv32_core.v`, lima tahap IF ID EX MEM WB, ditulis baru
  untuk perbandingan ini: *forwarding* penuh, cabang diputus di EX dan
  ditebak tidak diambil, *register file* dari *flip-flop*. Diukur seperti
  sistolik (`tools/measure-rv32.sh`): netlist ASAP7, simulasi seluruh
  program, energi dari *toggle*. Setiap ambil instruksi, *load*, dan *store*
  dihargai satu baca SRAM 32 bit 16 KiB (230 fJ), sebagai *cache* L1 yang
  selalu kena.
- **Sel**: dua bagian.
  1. Biaya satu penyalaan simpul diukur pada RTL `rtl/cell/df_pe.v`: sel
     aliran data skalar dengan 32 slot tugas, penyimpan operan, antrean
     siap, ALU, STEER, LOAD/STORE. Sel ini menjalankan graf perulangan
     (`tb/tb_df_pe.v`, 20 penyalaan per iterasi) di netlist ASAP7
     (`tools/measure-dfpe.sh`).
  2. Jumlah penyalaan, token, dan waktu tiap program dihitung oleh
     `tools/dfmodel.py`. Alat ini menjalankan biner yang sama instruksi demi
     instruksi dan memperlakukannya sebagai graf:
     - setiap instruksi satu penyalaan; lompatan tanpa syarat gratis;
       konstanta dilipat ke *immediate*;
     - nilai yang menyeberangi cabang melewati satu STEER per wilayah cabang
       (sampai *post-dominator* langsungnya), seperti mesin aliran data
       berbasis *steer*;
     - nilai yang dibaca lebih dari dua kali butuh simpul salinan (sel punya
       dua tujuan);
     - memori berurutan menurut program lewat satu port, tanpa spekulasi.

  *Checksum* model sama dengan program asli, dan jumlah instruksinya sama
  dengan `instret` inti RTL.
- Energi sel = penyalaan × 3.544 fJ + token × lompatan × 140 fJ (*router*
  v0.2, `docs/kernel.md`) + operasi memori × 230 fJ. Tidak ada ambil
  instruksi: graf diam di sel.

### Hasil (keduanya *clock-gated*; `python3 tools/compare-b.py`)

| Program | Mesin | Siklus | Waktu relatif | Operasi | nJ | Energi relatif | Luas logika |
| --- | --- | --- | --- | --- | --- | --- | --- |
| sort | RV32I *in-order* | 85.093 | 1,00 | 66.355 instruksi | 145 | 1,00 | 784 µm² |
| sort | sel, 1 lompatan | 65.278 | 0,77 | 111.347 penyalaan (38.438 STEER) | 427 | **2,94** | 12.949 µm² (6 sel) |
| sort | sel, 2 lompatan | 93.211 | 1,10 | sama | 455 | 3,13 | sama |
| hash | RV32I *in-order* | 54.843 | 1,00 | 44.630 instruksi | 93 | 1,00 | 784 µm² |
| hash | sel, 1 lompatan | 54.994 | 1,00 | 67.887 penyalaan (21.866 STEER) | 257 | **2,76** | 10.790 µm² (5 sel) |
| hash | sel, 2 lompatan | 80.450 | 1,47 | sama | 272 | 2,93 | sama |
| parse | RV32I *in-order* | 208.708 | 1,00 | 165.960 instruksi | 344 | 1,00 | 784 µm² |
| parse | sel, 1 lompatan | 203.848 | 0,98 | 313.353 penyalaan (146.343 STEER) | 1.186 | **3,44** | 12.949 µm² (6 sel) |
| parse | sel, 2 lompatan | 295.477 | 1,42 | sama | 1.258 | 3,66 | sama |

Angka dasar:

| Ukuran | RV32I | Sel `df_pe` |
| --- | --- | --- |
| Energi logika | 1,41–1,45 pJ/siklus; 1,77–1,83 pJ/instruksi (IPC 0,78–0,81) | 3,54 pJ/penyalaan (0,62 penyalaan/siklus) |
| Tanpa *clock gating* | 3,44–3,59 pJ/instruksi | 12,0 pJ/penyalaan |
| SRAM | 0,29–0,36 pJ/instruksi (ambil + *load*/*store*) | hanya *load*/*store* |
| *Flip-flop* | 1.301 | 4.217 (tabel tugas 1.792 bit, operan 2.048 bit) |
| Luas | 784 µm² satu inti | 1.842 µm² + *router* 316 µm² per 32 simpul |

### Mengapa sel kalah

1. **Lebih banyak kerja.** Tanpa penghitung program, setiap nilai yang hidup
   melewati cabang harus di-STEER. Hasilnya 1,5–1,9 penyalaan per instruksi
   CPU; pada pengurai teks, STEER saja hampir sama dengan jumlah instruksi.
2. **Setiap penyalaan lebih mahal.** Satu penyalaan (3,5 pJ) mahal karena
   simpul membaca entri tabel 56 bit dan dua operan dari penyimpan 32 slot,
   lalu menulis token ke penyimpan lagi. CPU membaca *register file* yang
   lebih kecil dan membayar ambil instruksi 230 fJ dari SRAM.
3. **Program harus diam di sel.** 135–192 simpul statis memenuhi 5–6 sel.
   CPU menyimpan 120 instruksi yang sama di SRAM, 480 byte.
4. **Kecepatan tidak menolong.** Tanpa spekulasi, keputusan menunggu
   predikat. Sel hanya setara inti *in-order* bila token rata-rata 1
   lompatan, dan inti *out-of-order* lebih cepat lagi.

Supaya energinya setara inti *in-order*, satu penyalaan harus ≤ ±1 pJ, atau
3,5× lebih hemat dari `df_pe`. Untuk mendekati angka itu, tabel dan operan
harus pindah ke SRAM (dan CPU mendapat perlakuan yang sama), dan
STEER harus dipangkas dengan *compiler* aliran data sungguhan. Luasnya tetap
kalah jauh.

### Neraca: berapa yang benar-benar menghitung

`rtl/ref/alu_stage.v` adalah ALU inti RV32I saja, di antara register masuk dan
keluar. Diukur (`tools/measure-alu.sh`) dengan fungsi dan operan 32 bit acak,
hasilnya 463 fJ per operasi dan 104 µm². Itu batas atas, karena data program
berubah lebih sedikit. Dari ±2,2 pJ per instruksi RV32I, hitung paling
banyak 21%, data di SRAM ±3%, dan ±76% adalah biaya memutuskan: ambil
instruksi, dekode, *register file*, pipa, dan kendali. Pada sel aliran data,
porsi memutuskan ±85%.

Laporan "What costs energy is deciding, not moving data" (`docs/report.md`,
berbahasa Inggris) merangkum tahap 1–6 dengan angka CPU dan GPU dari sumber
terbit; `VERIFY.md` memetakan tiap angkanya ke perintah yang menghasilkannya.

### Batas pengukuran ini

- Sisi sel adalah **model berbiaya terukur**, bukan mesh sel aliran data
  utuh dalam RTL. Biaya per penyalaan berasal dari RTL; jumlahnya dari jejak
  program.
- Model menguntungkan sel dalam beberapa hal:
  - sel tak terbatas, tanpa antrean di *router*;
  - simpul salinan tanpa tambahan waktu;
  - 1 lompatan per token pada baris terbaik.
- Model merugikan sel dalam hal lain:
  - grafnya diturunkan dari biner yang dialokasikan untuk register CPU,
    bukan dari *compiler* aliran data;
  - memori diurutkan penuh.
- Kedua RTL adalah rancangan pertama oleh penulis yang sama, dengan
  penyimpanan *flip-flop*. Energi CPU belum memuat *cache miss*; untuk
  program sekecil ini memang tidak ada.
- Inti *out-of-order* (BOOM) belum diukur.

## Rencana awal

## Pertanyaan

Lautan sel hanya layak bila kinerja per watt dan per mm² silikonnya lebih
baik dari yang terbaik yang sudah ada. Pertanyaannya dua, dan masing-masing
bisa mematikan konsep:

| | Pertanyaan | Pembanding |
| --- | --- | --- |
| A | Menangkah lautan sel di kasus terbaiknya sendiri, lapisan AI? | larik sistolik INT8 ala TPU |
| B | Bisakah program penuh keputusan (pengurutan, tabel *hash*, pengurai) berjalan hemat sebagai graf? | inti RISC-V *in-order* (paling hemat) dan *out-of-order* (paling cepat) |

Pembanding dibuat atau disintesis sendiri dan diukur dengan alur yang sama
seperti sel: ASAP7 7 nm, *netlist* gerbang, aktivitas dari simulasi, SRAM dari
CACTI. Angka terbitan tidak bisa dibandingkan langsung, karena proses, presisi,
dan cara ukurnya berbeda. Angka itu dipakai sebagai pemeriksa kewajaran.

Hasil B digambar sebagai grafik, bukan satu angka: energi per tugas (dan luas)
melawan waktu per tugas. Lautan sel lolos bila titiknya di kiri-bawah garis
antara inti *in-order* dan *out-of-order*.

## Bukti terbitan (dibaca 2026-12-16)

| Sumber | Cara ukur | Temuan |
| --- | --- | --- |
| [Zaruba dan Benini, Ariane (CVA6) di GF 22FDX](https://arxiv.org/abs/1904.05442) | silikon, diukur di *tester* | 51,8 pJ per instruksi untuk beban campuran termasuk *cache*; 21,6 pJ untuk instruksi ALU saja; *cache* instruksi bagian terbesar (≈26%). Sampai 1,7 GHz |
| [Fu dkk., CF'25: CVA6, CVA6S+, C910 di GF22FDX](https://arxiv.org/html/2505.24363v1) | simulasi *netlist* pasca-*layout*, bukan silikon | IPC rata-rata: *in-order* 0,70, *in-order superscalar* 0,94, *out-of-order* C910 1,61. Menurut penulisnya, C910 bersaing dalam GOPS/W, dan bertentangan dengan anggapan bahwa OoO pasti boros energi. Angka GOPS/W hanya ada di gambar yang belum terbaca |
| [Azizi dkk., ISCA 2010](https://www.seas.upenn.edu/~leebcc/documents/azizi2010-isca-opt.pdf) | model rancangan dan sirkuit | inti *in-order* dua-isu dan *out-of-order* dua-isu yang dioptimalkan menutup sebagian besar garis terbaik energi–kinerja, dalam 3% dari optimal |
| [Blem dkk., HPCA 2013, "Power Struggles"](https://research.cs.wisc.edu/vertical/wiki/index.php/Isa-power-struggles) | daya diukur pada prosesor ARM dan x86 nyata | ISA tidak menentukan efisiensi; mikroarsitektur yang menentukan |

Bacaannya untuk lautan sel:

- *Out-of-order* tidak otomatis kalah hemat. Jadi pembanding B harus memuat
  keduanya.
- Satu instruksi CPU 64 bit di 22 nm ≈ 20–50 pJ (silikon), dan sebagian besar
  bukan untuk hitungannya: ambil instruksi, *cache*, dan memori maya. Satu MAC
  sel v0.2 dengan pengendali ≈1 pJ di ASAP7 7 nm (model). Prosesnya berbeda,
  jadi ini belum perbandingan. Tetapi selisihnya cukup besar untuk layak diukur
  dengan adil.

## Rencana

1. **A: sel vektor.** Satu pengendali untuk 4, 8, atau 16 MAC per siklus,
   bobot dibaca lebar dari SRAM. Ukur pJ/MAC dan MAC/mm², termasuk SRAM dan
   lompatan.
2. **A: pembanding.** Larik sistolik 16×16 INT8 yang ditulis sendiri, dengan
   lapisan AI yang sama.
3. **B: inti *in-order*.** RV32I lima tahap yang ditulis sendiri, diukur di
   ASAP7 pada pengurutan, tabel *hash*, dan pengurai.
4. **B: inti *out-of-order*.** Mensintesis inti terbuka (misalnya BOOM) ke ASAP7.
   Ini perlu mengunduh kode pihak ketiga, jadi menunggu izin pemilik.
5. **B: lautan sel.** Simpul banding, STEER, MERGE, LOAD/STORE di simulator;
   program yang sama dipetakan sebagai graf.
