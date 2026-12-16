# Tahap 5: kernel penata ruang mini

## Pertanyaan

Dokumen konsep menyebut kernel lautan sel sebagai penata ruang: ia membagi
wilayah sel ke program, bukan potongan waktu. Mekanismenya ada di sel, dan
kebijakannya berjalan sebagai program biasa. Dua pertanyaan terbuka konsep
menyangkut tahap ini:

- Berapa luas dan energi yang dimakan pemeriksa izin di setiap sel?
- Seberapa cepat kernel bisa merapatkan wilayah yang terpecah-pecah?

Tahap ini menjawab keduanya untuk versi mini, dan menjalankan kernelnya di
papan. Sebelum itu, atas permintaan pemilik, sel dibuat lebih hemat (v0.1)
supaya papan muat lebih banyak sel.

## Sel v0.1: lebih hemat, perilaku sama

Tiga perubahan, tanpa mengubah perilaku sel v0:

| Perubahan | Isi |
| --- | --- |
| Register token | token dari *router* masuk register dulu, jadi jalur kritis *router* → mesin terpotong; satu siklus lebih per token |
| Tabel di LUTRAM | tabel tugas (2 × 16 × 32 bit) dan 16 akumulator jadi RAM kecil dengan satu port tulis dan baca asinkron. Yang harus dilihat untuk semua tugas sekaligus (apakah tugas itu SEND, berapa sinyal yang ditunggu) dan penanda akumulator terisi tetap di *flip-flop* |
| MAC di DSP | `cell_mac` (akumulator + a × b, INT8) jadi modul sendiri; Vivado memetakannya ke satu DSP48 |

Uji: `tools/test-cell.sh` (2×2 sampai 8×8) dan `tools/test-board.sh` lulus.
Hasil, lintasan *link*, dan MAC tetap sama persis dengan simulator. Siklus
naik 1–7 per lapisan karena register token.

### Artix-7, satu sel (terukur, Vivado 2026.2, *place and route*, periode 10 ns)

| | Sel v0 | Sel v0.1 | Sel v0.2 |
| --- | --- | --- | --- |
| LUT | 2.383 | 1.710 (−28%) | 1.984 |
| *Flip-flop* | 1.976 | 1.098 (−44%) | 1.183 |
| Mesin: LUT / FF | 1.276 / 1.476 | 725 / 598 | 836 / 632 |
| *Router*: LUT / FF | 1.034 / 500 | 951 / 500 | 1.081 / 540 |
| DSP / BRAM36 | 0 / 4 | 1 / 4 | 1 / 4 |
| Fmax | 66,6 MHz | 94,6 MHz | 94,1 MHz |
| Mesh 4×4, sintesis saja | 32.054 LUT | 22.067 LUT | 25.005 LUT |

Kini *router* yang terbesar. Antrean masukannya (5 × 2 *flit*) dan
*crossbar*-nya adalah sasaran berikutnya bila papan perlu lebih banyak sel.
Di v0.2, *router* tumbuh 14% karena *flit* 4 bit lebih lebar dan pembanding
tag untuk *multicast*; mesin tumbuh 15% karena tag, anggaran, dan
pemeriksaannya.

### ASAP7, energi (terukur, `tools/measure-cell.sh`, *clock gate* blok)

| | Sel v0 | Sel v0.1 | Sel v0.2 |
| --- | --- | --- | --- |
| MAC dengan pengendali | 878 fJ | 915 fJ | 992 fJ |
| Mesin diam, *clock gate* per register | 332 fJ/siklus | 304 fJ/siklus | 313 fJ/siklus |
| Mesin diam, tidur | 2,7 fJ/siklus | 2,7 fJ/siklus | 2,8 fJ/siklus |
| Luas mesin | 1.173 µm² | 1.183 µm² | 1.208 µm² |
| Lompatan, beban penuh | 135 fJ | 135 fJ | 140 fJ |
| Luas *router* | 294 µm² | 294 µm² | 316 µm² |

Perubahan yang menolong FPGA hampir netral di chip, tetapi tidak gratis:

- Versi pertama v0.1 memberi MAC 972 fJ (+11%). Penjumlah ADDV kini membaca
  akumulator lewat port baca bersama, jadi ikut berganti nilai di setiap
  siklus MAC walau tidak dipakai. Masukannya kini ditahan 0 bila tidak
  dipakai: 915 fJ (+4%).
- Sisanya datang dari register token dan port baca bersama.

## Sel v0.2: mekanisme kernel

| Mekanisme | Di sel | Siapa yang menulis |
| --- | --- | --- |
| Tag wilayah | register 4 bit `own` (0 = sel bebas). Mesin hanya menerima token yang membawa tag selnya; token lain diambil lalu dibuang dan dihitung (`ev_deny`). Token yang dikirim sel membawa tagnya | kernel, alamat 0x020 |
| Anggaran | jatah MAC (24 bit). Bila habis, mesin berhenti: tugasnya ditinggalkan, tidak ada SEND, dan setiap token yang tiba dibuang, supaya jaringan tetap mengalir | kernel, alamat 0x021 |
| *Scrub* | 1.024 siklus: SRAM dinolkan satu baris per siklus, mesin ditahan *reset* (tugas, akumulator, tag, anggaran). *Router* tetap jalan, jadi lalu lintas wilayah lain lewat | kernel, alamat 0x022 |

*Flit* bertambah 4 bit (51 bit): tag wilayah pengirim. *Multicast* kolom kini
hanya menyalin ke sel yang tagnya sama, jadi wilayah di bawah bisa disuapi
lewat wilayah di atasnya tanpa mengganggunya. Bus konfigurasi hanya milik
kernel; program tidak punya instruksi untuk menulisnya.

Ini versi mini dari capability di konsep: wilayah dicek, belum alamat dan hak
per penunjuk.

### Ongkosnya (terukur)

- **ASAP7:** uji A/B pada v0.2 dengan pemeriksa tag dan anggaran diputus:
  MAC 981 fJ dan luas mesin 1.188 µm². Jadi mekanisme itu sendiri ≈ 1%
  energi per MAC dan 1,7% luas mesin.
  - Sisa kenaikan dari v0.1 (915 → 981 fJ) tidak datang dari logika
    pemeriksa: jalur MAC tidak berubah. Dugaan: variasi pemetaan `abc` dan 4
    bit tag di register token. Belum diselidiki.
- ***Router*:** luas +7,5% dan lompatan +3,5%, karena *flit* 4 bit lebih
  lebar.
- **Artix-7:** LUT +16% dibanding v0.1 (1.710 → 1.984), Fmax tetap ≈94 MHz.
  Di FPGA ongkosnya lebih terasa daripada di ASAP7: *flit* yang lebih lebar
  memperbesar setiap *multiplexer* *router*, dan LUT FPGA tidak sehemat gerbang
  standar untuk itu.

## Kernel mini

Kebijakan berjalan di *host*, dalam Rust (`sim/src/kernel.rs`):

| Bagian | Isi |
| --- | --- |
| `Space` | siapa memiliki setiap sel; *first fit* untuk persegi panjang |
| `Image::place` | pemuat: program dibuat untuk wilayahnya sendiri di (0, 0), lalu digeser ke wilayah mana pun dan diberi tag. Tujuan SEND ikut digeser dan diperiksa tetap di dalam wilayah |
| `Kernel` | `load` (cari wilayah, tag, konfigurasi, anggaran), `free` (*scrub* setiap sel), `run` (suntikan wilayah-wilayah diselang-seling, jadi semuanya bekerja bersamaan) |
| `Script` | perintah untuk papan: tulis konfigurasi, jalankan fase, tunggu *scrub* |

Di papan, `rtl/board/board_kernel.v` menjalankan *script* itu. Ia menjadi
tangan kernel, bukan otaknya. Kernel di konsep tersebar di sel-sel cadangan
setiap ubin; di sini ia masih di luar mesh. Itu sengaja: yang diuji adalah
mekanismenya.

## Skenario di papan

Mesh 8×8 dibagi empat kuadran 4×4. Setiap program adalah lapisan AI (blok
bobot 4×16 per sel, batch 4).

| Fase | Langkah kernel | Yang harus terjadi |
| --- | --- | --- |
| 0 | muat A (0,0), B (4,0), C (0,4), D (4,4) | A dan B: 64 hasil benar masing-masing |
| | C: kolom 0-nya mengirim hasil ke tugas ADDV milik A, seperti program yang lolos dari pemeriksaan pemuat | 64 token ditolak sel A; hasil A tetap benar |
| | D: anggaran 100 MAC per sel, padahal butuh 256 | 16 sel berhenti, tidak ada hasil dari D |
| 1 | lepas B dan D (*scrub*); muat E di bekas B: tugas B tanpa bobot ditulis; muat F di bekas D | E: 64 hasil, semuanya 0 (SRAM sudah dinolkan; tanpa *scrub*, bobot B akan bocor ke hasil E). F: 64 hasil benar |
| 2 | lepas C; muat A lagi di (0,4) | hasil sama persis dengan A di (0,0): program yang sama di tempat lain |

Satu *run* lulus bila setiap hasil sama dengan yang diharapkan untuk fasenya
dan selnya, tidak ada hasil lain, dan MAC (26.176), token ditolak (64), dan
sel berhenti (16) sama dengan hitungan kernel.

### Simulasi (terukur, `tools/test-kernel.sh`, iverilog)

Lulus, empat *run* berturut-turut. Baris status:

    LK  p=00000008 runs=00000003 fail=00000000 errs=00000000 cycl=00003786
        outs=00000140 xout=00000140 deny=00000040 xden=00000040
        macs=00006640 xmac=00006640 stop=00000010 xstp=00000010 scrb=000003ff

Satu *run* penuh 14.214 siklus. Sebagian besar untuk 4.182 perintah
konfigurasi (dua siklus per perintah) dan tiga *scrub* (1.023 siklus
masing-masing).

### Uji mutasi (terukur)

Untuk memastikan pemeriksaan benar-benar menangkap kesalahan, tiga mekanisme
dirusak satu per satu pada salinan RTL:

| Mutasi | Hasil |
| --- | --- |
| tanpa pemeriksaan tag (`tag_ok = 1`) | GAGAL |
| *scrub* tidak menolkan SRAM | GAGAL |
| anggaran diabaikan (`stopped = 0`) | GAGAL |
| tanpa mutasi | LULUS |

### Di papan (terukur)

`KERNEL=1 P=8 tools/fpga-board.sh build` (sel v0.2, 50 MHz): *timing*
terpenuhi (WNS +0,170 ns, WHS +0,021 ns, *build* 35 menit).

| Sumber daya | Terpakai | Dari |
| --- | --- | --- |
| LUT | 108.388 (81%) | 133.800 |
| *Flip-flop* | 71.308 (27%) | 267.600 |
| *Slice* | 31.210 (93%) | 33.450 |
| BRAM36 | 268 (73%) | 365 |
| DSP | 64 (9%) | 740 |

Di papan: 12.975 *run* berturut-turut dalam ≈3,5 detik, 0 gagal, 0 galat.
Setiap baris status sama dengan simulasi: hasil, token ditolak, MAC, sel
berhenti, dan siklus 14.214 per *run*.

    LK  p=00000008 runs=000032af fail=00000000 errs=00000000 cycl=00003786
        outs=00000140 xout=00000140 deny=00000040 xden=00000040
        macs=00006640 xmac=00006640 stop=00000010 xstp=00000010 scrb=000003ff

Mesh 9×9 dengan sel v0.1 (lapisan AI tahap 4) muat tetapi meleset *timing*
di 50 MHz (WNS −0,277 ns; *slice* 99,9%, BRAM 91%). Sel ke-82 tidak muat:
setiap sel memakai 4 BRAM36.

## Fragmentasi dan pemadatan (model, `lautan-sim kernel-frag`)

Pertanyaan konsep: seberapa cepat kernel merapatkan wilayah? Model ini tidak
mengukur perangkat keras. Ia memakai kebijakan kernel yang sama (`Space`,
*first fit*) pada lautan 64×64 dengan aliran program acak.

Asumsinya:

- tiap langkah satu program tiba; lebar dan tinggi acak dari 2, 4, 8, 16;
- umur geometris;
- satu sel yang dipindah membawa 4.128 *flit* (16 KiB SRAM penuh + 32 kata
  tugas);
- semua sel berpindah serentak dengan rute XY;
- waktu = *flit* pada *link* tersibuk (satu *flit* per siklus per *link*):
  batas bawah;
- energi = lompatan (model tahap 1) + baca dan tulis SRAM (CACTI, tulis
  dianggap sama dengan baca).

Kebijakan bila program baru tidak muat padahal sel kosong cukup:

| Kebijakan | Isi |
| --- | --- |
| tidak | tolak program |
| penuh | tata ulang semua wilayah, terbesar dulu |
| lokal | pilih tempat yang paling sedikit menabrak wilayah lain; pindahkan hanya wilayah yang tertabrak ke tempat kosong |

| Beban ditawarkan | Pemadatan | Program diterima | Sel terpakai rata-rata | Pemadatan per 1000 program | Sel dipindah per pemadatan | Siklus per pemadatan (batas bawah) | Terlama | Energi per pemadatan |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 50% | tidak | 99,2% | 49,4% | 0 | - | - | - | - |
| 50% | penuh | 99,9% | 50,9% | 6,5 | 2.402 | 127.684 | 165.120 | 117,3 µJ |
| 50% | lokal | 100,0% | 50,9% | 9,7 | 108 | 50.345 | 123.840 | 4,9 µJ |
| 70% | tidak | 96,0% | 59,9% | 0 | - | - | - | - |
| 70% | penuh | 98,5% | 67,6% | 28,3 | 2.403 | 126.641 | 198.144 | 104,5 µJ |
| 70% | lokal | 99,2% | 69,3% | 64,8 | 93 | 47.053 | 132.096 | 4,3 µJ |
| 90% | tidak | 92,3% | 65,9% | 0 | - | - | - | - |
| 90% | penuh | 94,8% | 76,5% | 42,1 | 2.452 | 126.487 | 189.888 | 98,5 µJ |
| 90% | lokal | 96,6% | 81,5% | 138,7 | 77 | 43.412 | 132.096 | 3,6 µJ |
| 110% | tidak | 89,0% | 69,5% | 0 | - | - | - | - |
| 110% | penuh | 91,0% | 80,0% | 42,6 | 2.569 | 125.814 | 198.144 | 98,4 µJ |
| 110% | lokal | 93,3% | 87,4% | 192,2 | 68 | 40.499 | 132.096 | 3,2 µJ |

Bacaannya:

1. **Fragmentasi nyata, tetapi tidak parah.** Tanpa pemadatan, pada beban
   110% hanya 69,5% sel terpakai, dan 11% program ditolak.
2. **Pemadatan lokal jauh lebih baik dari penataan ulang total.**
   - Pemakaian sel naik ke 87,4%.
   - Sel yang dipindah per pemadatan 22–38× lebih sedikit (68–108 dibanding
     2.402–2.569).
   - Energinya ≈3–5 µJ, dibanding ≈100 µJ.
3. **Jawaban untuk konsep:** satu pemadatan lokal ≈40–50 ribu siklus, atau
   ≈45 µs pada 1 GHz. Waktunya dibatasi *link* tersibuk, karena satu sel
   membawa 16 KiB. Itu terjadi sekali tiap 5–100 program yang tiba.
   - Jalur ekspres atau memindahkan hanya SRAM yang terpakai akan
     memendekkannya.
   - *Scrub* (1.024 siklus, semua sel serentak) bukan bagian yang mahal.

## Apa artinya

1. **Pemeriksa izin murah.** Tag wilayah dan anggaran makan ≈1% energi per
   MAC dan 1,7% luas mesin (ASAP7). Pertanyaan konsep "berapa luas pemeriksa
   izin" terjawab untuk versi wilayah. *Capability* per penunjuk akan lebih
   mahal dan belum diukur.
2. **Mekanismenya cukup untuk isolasi dasar.** Di papan, program yang menulis
   ke wilayah lain ditolak, program yang kehabisan anggaran berhenti tanpa
   menghentikan jaringan, dan bobot program lama tidak bocor ke program baru.
   Semua itu terjadi di sel, tanpa CPU yang mengawasi.
3. **Membagi ruang bisa padat.** Dengan pemadatan lokal, 81–87% sel terpakai
   pada beban tinggi. Ongkosnya di model ≈45 µs dan 3–5 µJ sekali pemadatan.
4. **Ongkos terbesar sel sekarang bukan izin, melainkan pengendali.** MAC dengan
   pengendali ≈4× MAC telanjang. Itu sasaran tahap berikutnya: satu pengendali
   untuk banyak MAC, dibandingkan dengan pembanding yang diukur dengan cara yang
   sama (larik sistolik, inti RV32 *in-order* dan *out-of-order*).

## Batas

- Kernel (kebijakan) masih di *host*, bukan di sel-sel cadangan mesh.
- Tag 4 bit: 15 wilayah sekaligus, dan tag tidak dipakai ulang dalam satu
  *script*. Kernel sungguhan perlu tag lebih lebar atau pembersihan token
  basi sebelum tag dipakai ulang.
- Belum ada pesan antar wilayah: capability yang dipinjamkan, seperti di
  konsep, belum dibuat. Token wilayah lain selalu ditolak.
- Pemindahan wilayah di papan berarti *scrub* lalu muat ulang dari *host*.
  Belum ada perintah COPY sel ke sel. Ongkos COPY di atas adalah model.
- Anggaran dihitung dalam MAC saja, belum siklus atau energi terukur.

## Cara mengulang

| Perintah | Hasil |
| --- | --- |
| `cd sim && cargo test --release` | uji pemuat, *first fit*, *script*, fragmentasi |
| `sim/target/release/lautan-sim kernel-frag` | tabel fragmentasi di atas (≈45 detik) |
| `tools/test-kernel.sh` | skenario kernel 8×8 di iverilog |
| `KERNEL=1 P=8 tools/fpga-board.sh build`, lalu `program`, lalu `read` | skenario kernel di papan |
