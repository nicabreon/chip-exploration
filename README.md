# Lautan sel

Lautan sel adalah konsep prosesor tanpa CPU pusat. Isinya jutaan sel kecil;
setiap sel berisi memori, unit hitung, dan pemeriksa izin, dan hanya
tersambung ke tetangganya. Program dipetakan sebagai graf *dataflow* ke ruang
chip. Data besar diam di sel; data yang mengalir hanya berpindah ke sel
terdekat.

Dokumen konsepnya ada di claude.ai:
[Prosesor impian: lautan sel](https://claude.ai/artifact/KPP3s2iE1zn9PMEGrrpZVz).

Repositori ini terpisah dari AZK silicon dan hanya ada di mesin lokal (belum
ada *remote*).

## Status

| Tahap | Isi | Status |
| --- | --- | --- |
| 0 | Folder, aturan kerja | Selesai |
| 1 | Energi satu lompatan antar sel dibanding satu operasi hitung | Selesai: satu lompatan 100 µm ≈ 1,15× penjumlahan 32 bit, 1,3× MAC INT8 (`docs/energi-lompatan.md`) |
| 2 | Simulator sel dalam Rust, empat pekerjaan uji | Selesai: komunikasi AI ≤ 25% mulai blok bobot 8×8 per sel (≈1% pada 16 KiB); FFT selebar *wafer* didominasi komunikasi (`docs/simulasi-sel.md`) |
| 2b | Energi baca SRAM lokal (CACTI 22 nm, diskala ke 7 nm) | Selesai: baca bobot lebar ≈ 13% energi AI; lompatan ≈ 1,3–2,2× baca 32 bit lokal; bocoran pada suhu tinggi jadi risiko terbesar (`docs/energi-sram.md`) |
| 3 | RTL satu sel, dibandingkan dengan simulator | Selesai: mesh RTL sampai 8×8 memberi hasil dan lalu lintas persis simulator; lompatan 135–184 fJ, MAC dengan pengendali 878 fJ (4× MAC telanjang); *clock gate* blok wajib (sel diam 391 → 4,7 fJ/siklus); Artix-7 muat ≈ 67 sel, 66,6 MHz (`docs/sel-rtl.md`) |
| 4 | Nexys Video (Artix-7 XC7A200T): mesh sel di FPGA | Selesai: mesh 4×4 (50 MHz) dan 7×7 (40 MHz, 49 sel, 97% *slice* terisi) menjalankan lapisan AI berulang-ulang di papan tanpa galat; siklus, lintasan *link*, dan MAC sama persis dengan simulator (`docs/papan.md`) |
| 5 | Kernel penata ruang mini | Selesai: sel v0.1 lebih hemat di FPGA (LUT −28%, 94,6 MHz); sel v0.2 membawa tag wilayah, anggaran MAC, dan *scrub* (≈1% energi per MAC, 1,7% luas mesin); skenario kernel 8×8 lulus di papan, 12.975 *run* tanpa galat; pemadatan lokal ≈40–50 ribu siklus dan 3–5 µJ (model) (`docs/kernel.md`) |
| 6 | Sel vektor melawan pembanding yang dibuat sendiri (larik sistolik, inti RV32 *in-order*, inti *out-of-order*), semua diukur di ASAP7 | Sebagian. AI: sel vektor L=16 324 fJ/MAC, seri dengan sistolik 16×16 pada batch 16, kalah pada batch 64 (1,25× energi, 2,9× kepadatan), menang pada batch 4. Kode penuh keputusan: sel aliran data memakai 2,8–3,7× energi dan ±15× luas logika inti RV32I *in-order*, kecepatan setara sampai 1,5× lebih lambat. Inti *out-of-order* belum diukur (`docs/pembanding.md`) |

## Susunan

| Folder | Isi |
| --- | --- |
| `rtl/` | Verilog-2005: `rtl/cell` sel dan mesh, `rtl/board` rancangan papan |
| `fpga/` | Batasan pin Nexys Video |
| `sim/` | Simulator sel (Rust) |
| `tb/` | *Testbench* iverilog |
| `tools/` | Skrip ukur |
| `docs/` | Hasil ukur dan catatan rancangan |
| `target/` | Keluaran alat; tidak di-commit |

## Lisensi

Belum ditentukan pemilik proyek. Sampai diputuskan, berkas tidak memakai
kepala SPDX dan repositori tidak dibagikan.
