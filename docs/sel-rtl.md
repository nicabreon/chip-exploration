# Tahap 3: RTL satu sel (sel v0)

## Pertanyaan

Tahap 1 dan 2 memakai potongan terpisah: *router* tahap 1 tanpa kendali
aliran, MAC INT8 tanpa pengendali, dan simulator yang menganggap tiap sel
bekerja sempurna satu operasi per siklus. Tahap ini menjawab tiga hal:

1. Apakah sel sungguhan (*router*, mesin tugas, SRAM) bisa menjalankan lapisan
   AI dengan hasil dan lalu lintas yang sama dengan simulator?
2. Berapa energi sel itu per lompatan, per MAC, dan per siklus diam, bila
   pengendalinya ikut dihitung?
3. Muatkah ia di Artix-7 pada Nexys Video, dan pada frekuensi berapa?

## Rancangan sel v0

Semua di `rtl/cell/`, Verilog-2005.

| Bagian | Isi |
| --- | --- |
| *Flit* (47 bit) | data 32 bit, nomor tugas tujuan 4 bit, x dan y tujuan 5 bit, bendera *multicast* kolom |
| `cell_router.v` | lima arah (lokal, timur, barat, selatan, utara); antrean masuk dua *flit* per arah sebagai satu-satunya register per lompatan; rute XY; arbiter *round-robin* per keluaran; *valid/ready*. *Multicast* kolom: di kolom tujuan, tiap sel yang dilewati mendapat salinan lokal lalu *flit* diteruskan ke y tujuan |
| `cell_engine.v` | 16 tugas, bukan instruksi. Token yang datang menyebut tugasnya. MACV: satu token berisi 4 nilai INT8 dan memicu `lanes × n` MAC dengan aliran bobot dari SRAM. ADDV: menjumlahkan token ke akumulator. SEND: setelah sinyal cukup, mengirim `n` akumulator ke sel lain atau ke *host*. 16 akumulator 32 bit; satu operasi per siklus |
| SRAM (`cell_sram` di `cell_top.v`) | 16 KiB, 1024 baris × 128 bit; dibaca satu baris per 16 MAC, baris berikutnya diminta saat byte terakhir dipakai, jadi aliran bobot berhenti hanya bila melompat |
| `cell_top.v`, `cell_mesh.v` | satu sel, dan mesh W × H. *Host* menyuntik token lewat port utara baris atas |
| `cell_cg.v` | *clock gate* blok: *router* dan mesin tidur (tanpa *clock*) saat tak ada pekerjaan |

Pemetaan lapisan AI sama dengan simulator: bobot diam di sel, aktivasi
disebar turun sepanjang kolom (*multicast*), jumlah parsial bergerak ke barat
satu lompatan per sel, dan kolom 0 mengirim hasil ke *host*.
`lautan-sim rtl-layer` membuat konfigurasi tugas, isi SRAM, token, dan hasil
yang diharapkan untuk mesh RTL (`sim/src/rtl.rs`).

Dua masalah ditemukan saat uji dan diperbaiki di rancangan:

- **Kebuntuan (*deadlock*).** Semula token dari *host* masuk lewat antrean
  lokal yang juga dipakai SEND. Mesin yang sedang SEND menunggu antrean itu
  kosong, sedangkan kepala antrean menunggu mesin. Kini *host* masuk lewat port
  utara baris atas, dan rantai tunggu menjadi tanpa siklus: MAC dan ADDV tidak
  pernah menunggu jaringan, SEND hanya menunggu sel di baratnya, dan kolom 0
  mengirim ke *host* yang selalu siap.
- **Satu siklus terlambat membaca SRAM.** Permintaan baca semula diregister
  dua kali (di mesin dan di SRAM), sehingga MAC pertama memakai data lama.
  Kini permintaan baca kombinasional.

## Uji fungsi terhadap simulator (terukur)

`tools/test-cell.sh`: iverilog menjalankan mesh RTL. Setiap hasil harus sama
dengan simulator Rust. Jumlah lintasan *link* dan jumlah MAC juga harus sama.

| Mesh | Blok bobot per sel | Batch | Hasil | Lintasan *link* (RTL = simulator) | MAC | Siklus RTL | Siklus simulator |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2×2 | 2×8 | 4 | 16 benar | 32 | 256 | 98 | 73 |
| 4×4 | 2×8 | 2 | 16 benar | 96 | 512 | 67 | 43 |
| 4×4 | 4×16 | 4 | 64 benar | 384 | 4.096 | 347 | 279 |
| 6×6 | 4×8 | 4 | 96 benar | 720 | 4.608 | 248 | 157 |
| 8×8 | 4×16 | 4 | 128 benar | 1.792 | 16.384 | 383 | 291 |

Lalu lintasnya sama persis, jadi angka komunikasi tahap 2 berlaku untuk sel
sungguhan. RTL 1,2–1,6× lebih lambat dari simulator. Dugaan penyebabnya (belum
diukur satu per satu):

- tiap token butuh satu siklus *dispatch*;
- salinan *multicast* lokal dan penerusannya berurutan, tidak bercabang dalam
  satu siklus;
- SEND mengirim satu akumulator per siklus;
- aliran bobot berhenti satu siklus saat berganti tugas.

## Energi di ASAP7 (terukur)

`tools/measure-cell.sh`, metode tahap 1:

- yosys memetakan ke ASAP7 RVT TT, *flip-flop* DFFHQNx1;
- iverilog menjalankan *netlist*, yang harus memberi *checksum* yang sama
  dengan RTL di setiap mode;
- `tools/liberty.py` menghitung energi dari *toggle*;
- 1 GHz, 0,7 V.

Tiga varian *clock*:

- **polos**: tanpa *clock gating*;
- **gated**: yosys `clockgate` menaruh tiap kelompok ≥ 4 register dengan
  *enable* yang sama di belakang satu ICGx1;
- **sleep**: varian gated, ditambah satu ICGx1 per blok yang mematikan
  seluruh *clock* *router* atau mesin saat diam.

`liberty.py` kini memodelkan sel ICG ASAP7 (`latch_posedge_precontrol`). Energi
ICG dihitung sebagai energi *clock*.

### *Router* (sel di tengah mesh 3×3)

| Mode | Polos | Gated | Sleep |
| --- | --- | --- | --- |
| Satu aliran barat→timur, satu *flit* per siklus | 761 fJ/lompatan | 183 fJ/lompatan | 184 fJ/lompatan |
| Lima aliran sekaligus (beban penuh) | 204 fJ/lompatan | 134 fJ/lompatan | 135 fJ/lompatan |
| Satu aliran, 25% siklus berisi *flit* | 2.865 fJ/lompatan | 524 fJ/lompatan | 412 fJ/lompatan |
| Diam | 694 fJ/siklus | 59 fJ/siklus | **2,0 fJ/siklus** |

- 500 *flip-flop*; luas sel 294–341 µm² (luas Liberty, tanpa kabel).
- Beban penuh tanpa *gating* (204 fJ) hampir sama dengan *router5* tahap 1
  (205 fJ). Itu cek silang metode.
- Kabel ke tetangga belum termasuk: 0,88 fJ/µm per lompatan (tahap 1, kapasitas
  kabel asumsi).

### Mesin tugas (tanpa SRAM)

MACV dengan 16 akumulator dan 4 *lane* (64 MAC per token), 48 token = 3.072 MAC
dalam 3.187 siklus.

| Varian | Per MAC (logika + *clock*) | Baca SRAM per MAC | Diam |
| --- | --- | --- | --- |
| Polos | 3.590 fJ | 34 fJ | 3.027 fJ/siklus |
| Gated | 877 fJ | 34 fJ | 332 fJ/siklus |
| Sleep | 878 fJ | 34 fJ | **2,7 fJ/siklus** |

- Detail mesin:
  - 2.181 *flip-flop*, 1.024 di antaranya tabel konfigurasi;
  - 103 ICG pada varian sleep;
  - luas sel 1.164–1.324 µm².
- Baca SRAM memakai CACTI 22 nm untuk 128 bit (1.542 fJ, terukur), dikali skala
  7 nm 0,35 (asumsi tahap 2b). Hasilnya 540 fJ per baca, satu baca per 16 MAC.
- Pada MACV, separuh energi per siklus adalah *clock* (405 dari 846 fJ). Sisanya
  pengali, penjumlah, *mux* pemilih akumulator dan byte bobot, serta penghitung.

## Apa artinya

1. **Komunikasi tetap murah.** Sel sungguhan memindahkan *flit* dengan 135–184 fJ
   per lompatan saat lalu lintas padat. Itu lebih murah dari 205 fJ yang dipakai
   tahap 2, dan lalu lintasnya sama persis dengan simulator. Kesimpulan tahap 2
   untuk AI tidak berubah.

2. **MAC yang bisa diprogram 4× lebih mahal dari MAC telanjang.** Mesin v0
   menghabiskan 878 fJ per MAC, sedangkan MAC INT8 telanjang tahap 1 221 fJ.
   - Anggaran per MAC untuk lapisan AI dengan blok 16 KiB:
     - mesin 878 fJ;
     - SRAM 34 fJ;
     - komunikasi ≈ 3 fJ (lompatan per MAC dari tahap 2b, dikali 184 fJ +
       kabel 100 µm 88 fJ).
   - Totalnya ≈ 915 fJ per MAC, 3,5× perkiraan tahap 2b (258 fJ).
   - Pembagiannya kini 96% mesin, 4% SRAM, 0,3% komunikasi.
   - Pemborosnya kendali dan *clock* per operasi, bukan jaringan.

3. **Tanpa *clock gate* blok, sel diam memakan daya seperti sel bekerja.**
   - Dengan *gating* per kelompok register saja, sel diam masih 391 fJ/siklus
     (*router* 59 + mesin 332). Itu 0,39 mW per sel, atau ≈ 390 W per sejuta
     sel diam pada 1 GHz.
   - Dengan *clock gate* blok, angkanya 4,7 fJ/siklus. Itu setara bocoran logika
     sel itu sendiri, dan di bawah bocoran SRAM 16 KiB pada 300 K (20–48
     fJ/siklus, tahap 2b).
   - Jadi *sleep gate* per blok wajib. Setelah itu, biaya sel diam ditentukan
     oleh bocoran SRAM, bukan logika.

4. **Lalu lintas jarang membuat lompatan lebih mahal.** Pada beban 25%, satu
   lompatan 412 fJ, bukan 184 fJ. *Crossbar* AND-OR kembali ke nol saat tak ada
   *flit*, sehingga tiap *flit* menyendiri mengisi dan mengosongkan seluruh
   bus. Menahan nilai terakhir di keluaran kemungkinan memotongnya (belum
   diukur).

## FPGA: Artix-7 XC7A200T di Nexys Video (terukur)

`tools/fpga-cell.sh`, Vivado 2026.2, *out-of-context*, XC7A200T-1SBG484C. Di
FPGA, `cell_cg` menjadi kabel biasa; penghematan *clock* hanya berlaku untuk
chip.

| Rancangan | LUT | *Flip-flop* | BRAM36 | DSP | Catatan |
| --- | --- | --- | --- | --- | --- |
| Satu sel (*place and route*) | 2.383 (*router* 1.034, mesin 1.276) | 1.976 | 4 | 0 | Fmax 66,6 MHz |
| Mesh 4×4 (sintesis saja) | 32.054 | 30.012 | 64 | 0 | ≈ 2.000 LUT per sel |
| Kapasitas XC7A200T | 134.600 | 269.200 | 365 | 740 | |

- **Batasnya LUT.** Muat ≈ 67 sel menurut LUT, 91 sel menurut BRAM. Mesh 7×7
  (49 sel, ≈ 73% LUT) realistis untuk tahap 4. 8×8 (≈ 95%) terlalu mepet untuk
  dirutekan.
- **Fmax 66,6 MHz** (periode 10 ns, *slack* −5,0 ns).
  - Jalur kritisnya: kepala antrean *router* → rute → arbiter → mesin menerima
    token ADDV di siklus yang sama → baca konfigurasi tugas → penjumlah
    akumulator 32 bit.
  - 20 level logika, 73% tunda kabel.
  - Register token di masukan mesin akan memotong jalur ini menjadi dua.
- Pengali INT8 dipetakan ke LUT, bukan DSP. Ada 740 DSP yang menganggur, jadi
  memindahkan MAC ke DSP akan memberi ruang LUT untuk lebih banyak sel.

## Batas

- Energi tanpa *glitch* (simulasi tanpa tunda), tanpa pohon *clock*, tanpa kabel
  di dalam blok selain 0,2 fF per *sink*. Sama dengan tahap 1.
- Uji fungsi mesh paling besar 8×8, satu jenis pekerjaan (lapisan AI). FFT,
  *reduce*, dan *axpy* belum dipetakan ke tugas sel.
- Mesin v0 belum memeriksa izin (pemeriksa izin di dokumen konsep) dan belum bisa
  dikonfigurasi ulang tanpa *reset*.
- SRAM tidak disintesis untuk ASAP7. Energinya dari CACTI 22 nm dengan skala
  asumsi, dan bocorannya belum ikut dalam angka diam di atas.
- 1 GHz di ASAP7 adalah asumsi. *Timing* *netlist* ASAP7 belum diperiksa (belum
  ada alat STA di sini). Energi dinamis per operasi tidak bergantung pada
  frekuensi, tetapi bocoran per siklus bergantung.

## Langkah berikut

Urut dari dampak terbesar:

1. **MAC lebih banyak per siklus.** Mesin yang menjalankan 4 *lane* sekaligus
   berbagi *dispatch*, penghitung, dan *clock* untuk 4 MAC. Ini tuas terbesar
   untuk angka 878 fJ (besarnya harus diukur).
2. **Tabel konfigurasi bukan *flip-flop*.** 1.024 bit konfigurasi memakan sekitar
   separuh *flip-flop* mesin. Sudah dikerjakan di sel v0.1 (LUTRAM); lihat
   `docs/kernel.md`.
3. **Keluaran *router* menahan nilai.** Untuk lalu lintas jarang.
4. **Register token di masukan mesin, MAC di DSP.** Untuk Fmax dan jumlah sel di
   FPGA. Sudah dikerjakan di sel v0.1: Fmax 66,6 → 94,6 MHz, LUT −28%; lihat
   `docs/kernel.md`.
5. **Tahap 4:** mesh di Nexys Video. Sudah dikerjakan; lihat `docs/papan.md`.
   Di sana mesh 7×7 jadi (78% LUT, tetapi 97% *slice*), jadi perkiraan "≈ 67
   sel menurut LUT" di atas terlalu optimis.

## Cara mengulang

| Perintah | Hasil |
| --- | --- |
| `tools/test-cell.sh` | uji fungsi mesh RTL terhadap simulator |
| `tools/measure-cell.sh` | tabel energi di atas (`CYCLES`, `TOKENS`, `MIN_CG`, `SRAM_READ_FJ` bisa diubah) |
| `tools/fpga-cell.sh` | sintesis Vivado (`PERIOD`, `MESH`) |
