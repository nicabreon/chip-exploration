# Tahap 6 (rencana): pembanding empiris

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
