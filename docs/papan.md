# Tahap 4: mesh sel di Nexys Video

## Pertanyaan

Tahap 3 membuktikan sel v0 di simulasi RTL. Tahap ini menjalankannya di
perangkat keras sungguhan: mesh sel di Artix-7 XC7A200T pada Nexys Video,
dengan lapisan AI yang sama, dan hasilnya diperiksa terhadap simulator Rust.

## Rancangan

Mesh di papan menguji dirinya sendiri, tanpa perangkat lunak di sisi PC selain
pembaca UART.

| Bagian | Isi |
| --- | --- |
| `rtl/board/board_runner.v` | menyimpan *image* lapisan AI dari `lautan-sim rtl-layer` di ROM FPGA; tiap *run*: *reset* mesh, tulis konfigurasi, suntik aktivasi per kolom, periksa setiap hasil terhadap tabel yang diharapkan, hitung lintasan *link* dan MAC; lalu ulangi terus |
| `rtl/board/board_top.v` | MMCM 100 → 50 atau 40 MHz, *reset* (tombol CPU RESET atau tombol tengah), baris status UART tiap 0,32 detik, LED |
| `rtl/board/uart_tx.v` | UART 115200 baud 8N1 |
| `fpga/nexys-video.xdc` | pin yang dipakai, dari `Nexys-Video-Master.xdc` Digilent (MIT) |

Satu *run* lulus bila:

- setiap hasil sama dengan simulator;
- tidak ada hasil lain;
- jumlah hasil, lintasan *link*, dan MAC sama dengan hitungan simulator.

Baris status (heksadesimal) memuat jumlah *run*, *run* gagal, galat, siklus,
hasil, lintasan *link*, dan MAC dari *run* terakhir, berdampingan dengan angka
simulator (`xout`, `xlnk`, `xmac`).

| LED | Arti |
| --- | --- |
| 0 | detak (berkedip) |
| 1 | semua *run* lulus |
| 2 | ada *run* gagal |
| 3 | *run* sedang berjalan |
| 7..4 | bit 19..16 jumlah *run* |

Memasang *bitstream* hanya mengisi memori konfigurasi FPGA. Isinya hilang saat
papan dimatikan, dan *flash* papan tidak disentuh.

## Simulasi dulu (terukur)

`tools/test-board.sh` menjalankan rancangan papan yang sama di iverilog,
termasuk UART, dan membaca baris statusnya. 4×4 dan 7×7 lulus, dengan angka
siklus, lintasan, dan MAC yang sama dengan uji mesh tahap 3.

## Hasil di papan (terukur)

Lapisan AI dengan blok bobot 4×16 per sel, batch 4, *seed* 21.

| | Mesh 4×4 | Mesh 7×7 |
| --- | --- | --- |
| *Clock* | 50 MHz | 40 MHz |
| *Slack* *setup* / *hold* | +0,660 / +0,032 ns | +0,087 / +0,010 ns |
| LUT | 31.500 (23,5%) | 103.987 (77,7%) |
| *Flip-flop* | 29.206 | 87.953 |
| BRAM36 | 64 | 202 (196 untuk SRAM sel, sisanya *image*) |
| *Slice* terisi | 34,8% | 97,0% |
| Waktu bangun Vivado | 16 menit | 31 menit |
| Siklus per *run* (suntik pertama → hasil terakhir) | 346 (sama dengan simulasi RTL) | 373 (sama dengan simulasi RTL) |
| Hasil per *run* | 64 benar dari 64 | 112 benar dari 112 |
| Lintasan *link* per *run* (= simulator) | 384 | 1.344 |
| MAC per *run* (= simulator) | 4.096 | 12.544 |
| *Run* per detik (termasuk menulis konfigurasi) | ≈ 51.700 | ≈ 17.500 |
| *Run* diamati, gagal | 240.689, 0 | 2.722.397, 0 (≈ 34 miliar MAC, 305 juta hasil diperiksa) |

Angka siklus, hasil, lintasan, dan MAC di papan sama persis dengan simulasi.
Jadi rangkaian simulator Rust → RTL → FPGA konsisten sampai ke tiap
lintasan *link*.

Sebagian besar waktu satu *run* habis untuk menulis konfigurasi: 1.904 kata
untuk 7×7, satu kata per siklus lewat satu bus. Lapisan AI sendiri selesai
dalam 373 siklus.

## Apa artinya

1. **Sel v0 bekerja di perangkat keras.** Ini bukan lagi model. 49 sel dengan
   *router*, mesin tugas, dan SRAM masing-masing menjalankan lapisan AI tanpa
   satu galat pun dalam 2,7 juta ulangan.
2. **Artix-7 200T penuh pada 49 sel.** *Slice* terisi 97%. Untuk lebih banyak
   sel di papan ini:
   - MAC dipindah ke DSP (740 DSP masih menganggur);
   - tabel konfigurasi dipindah ke LUTRAM;
   - jalur kritis (token langsung dari arbiter *router* ke akumulator,
     `docs/sel-rtl.md`) dipotong dengan register token di masukan mesin.
3. **Konfigurasi lewat satu bus itu lambat.** Pada chip sungguhan, konfigurasi
   dan bobot sebaiknya ikut mengalir lewat mesh (paket konfigurasi), bukan bus
   global. Ini juga bagian dari tugas kernel penata ruang (tahap 5).

## Batas

- Satu jenis pekerjaan (lapisan AI) dengan satu *image* per ukuran. *Image*
  lain perlu bangun ulang (16–32 menit), karena *image* disimpan di ROM FPGA.
- Energi di FPGA tidak diukur. FPGA tidak mewakili energi chip, dan
  `cell_cg` di FPGA hanya kabel.
- *Slack* 7×7 di 40 MHz tipis (+0,08 ns); 50 MHz tidak dicoba untuk 7×7.

## Cara mengulang

| Perintah | Hasil |
| --- | --- |
| `tools/test-board.sh` | simulasi rancangan papan, 4×4 dan 7×7 |
| `P=4 tools/fpga-board.sh build` lalu `program` lalu `read` | bangun, pasang, baca baris status 4×4 (`P=7` untuk 7×7) |

Membaca UART memakai PowerShell di Windows (`System.IO.Ports.SerialPort`,
COM3), dipanggil dari WSL.
