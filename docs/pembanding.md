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
| Sel L = 16 | 10,0 | 62% | 290 | 34 | **324** | 2.223 µm² | **4.490** |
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
| 16 | seri (324 lawan 303 fJ) | sistolik 1,5× lebih padat |
| 64 | sistolik 1,25× lebih hemat | sistolik 2,9× lebih padat |

1. Satu pengendali untuk 16 MAC memotong energi per MAC dari 875 ke 324 fJ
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
