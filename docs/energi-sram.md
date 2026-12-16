# Energi baca SRAM lokal sel

## Pertanyaan

Tahap 2 menunjukkan komunikasi antar sel hanya sekitar 1% energi lapisan AI,
tetapi baca SRAM lokal belum dihitung. Setiap MAC membaca satu bobot dari
memori selnya. Kalau baca itu mahal, keunggulan "data besar diam" bisa habis
di dalam sel sendiri.

## Cara ukur

- **Alat:** CACTI 7, model analitik memori dari HP Labs.
  - Versi: commit `1ffd8df` dari github.com/HewlettPackard/cacti.
  - Dikompilasi lokal di `~/.local/src/cacti`. Tidak masuk repositori,
    karena lisensinya melarang CACTI dijual.
  - `tools/measure-sram.sh` mengambil contoh `cache.cfg` milik CACTI dan
    hanya mengganti kunci yang perlu. Templat yang ditulis dari nol membuat
    CACTI berhenti dengan *floating point exception*.
- **Rangkaian yang dimodelkan:** SRAM *scratchpad* (`ram`), satu port, tanpa
  *tag* dan tanpa ECC, dioptimalkan untuk energi dinamis.
- **Ukuran:** 1, 4, 16, dan 64 KiB, dengan lebar baca 32, 64, dan 128 bit.
- **Node:** 22, 32, dan 45 nm. Node 16 nm ada di CACTI, tetapi jalurnya
  dimatikan di kode versi ini, jadi 22 nm adalah yang terkecil.
- **Jenis transistor:**
  - `itrs-hp` untuk sel bit dan periferi;
  - `itrs-lop` untuk keduanya;
  - `itrs-lstp` untuk sel bit dengan periferi `itrs-lop`. Ini yang dipakai:
    sel bit berbocoran rendah dan periferi berdaya rendah, pilihan yang
    lazim untuk SRAM.
- **Suhu:** 360 K (nilai bawaan contoh CACTI) dan 300 K.

## Skala ke 7 nm (asumsi)

Angka tahap 1 dan 2 berasal dari ASAP7 (7 nm, 0,7 V); CACTI paling kecil
22 nm (0,8 V). Energi baca dikali **0,35**:

- (0,7/0,8)² = 0,77 untuk tegangan;
- 0,45 untuk kapasitansi.

Rentang yang masuk akal 0,25–0,5. Tren CACTI sendiri dari 45 ke 32 ke
22 nm menunjukkan kapasitansi menyusut sekitar 0,67× per node, tetapi
penyusutan setelah 22 nm lebih lambat. Hasil di bawah dihitung pada ketiga
faktor.

## Hasil

### Energi baca dinamis, 22 nm, sel `itrs-lstp`, periferi `itrs-lop` (dimodelkan CACTI)

| Ukuran | Baca 32 bit | Baca 128 bit | Waktu akses (128 bit) | Luas (128 bit) |
| --- | --- | --- | --- | --- |
| 1 KiB | 136 fJ | 489 fJ | 0,23 ns | 1.269 µm² |
| 4 KiB | 294 fJ | 711 fJ | 0,52 ns | 4.272 µm² |
| 16 KiB | 658 fJ | 1.542 fJ | 0,85 ns | 15.992 µm² |
| 64 KiB | 1.438 fJ | 3.071 fJ | 2,31 ns | 60.532 µm² |

### Sel 16 KiB dibandingkan dengan angka tahap 1 (skala 0,35, rentang 0,25–0,5)

| Kejadian | Energi |
| --- | --- |
| Baca 32 bit lewat port 32 bit | 230 fJ (165–329) |
| Baca 128 bit | 540 fJ (386–771) |
| Satu bobot INT8 bila dibaca 128 bit sekaligus (16 bobot) | 34 fJ (24–48) |
| Satu bobot INT8 bila setiap bobot dibaca sendiri lewat port 32 bit | 230 fJ (165–329) |
| Satu MAC INT8 (tahap 1, diukur) | 221 fJ |
| Satu lompatan flit 32 bit ke tetangga, kabel 100 µm (tahap 1) | 293 fJ |

### Porsi energi dengan baca SRAM ikut dihitung (simulator, skala 0,35)

Setiap operasi membayar baca data tetap milik selnya sendiri: bobot, `x`,
dan elemen yang dijumlah. Nilai yang datang sebagai token dari simpul lain
belum dihitung, karena itu bagian pemicu *dataflow* (tahap 3).

| Pekerjaan | Operasi | Baca SRAM | Komunikasi |
| --- | --- | --- | --- |
| Lapisan AI, blok bobot 128×128 (16 KiB) | 86% | 13% | 1,1% |
| Lapisan AI, blok bobot 8×8 (64 B) | 74% | 11% | 15% |
| axpy (`mac32`) | 87% | 13% | 0,1% |
| Reduksi (`add32`) | 65% | 35% | 0,1% |
| FFT 32×32 sel | 48% | 0,8% | 51% |

Energi per MAC INT8 pada blok 16 KiB: 248 / 258 / 272 fJ untuk faktor
0,25 / 0,35 / 0,5. Baca bobot menyumbang 24–48 fJ dan lompatan 2,9 fJ.

### Bocoran, 16 KiB, 22 nm, tanpa skala (dimodelkan CACTI)

| Suhu | Bocoran per sel | Per siklus pada 1 GHz | 4 juta sel |
| --- | --- | --- | --- |
| 300 K | 0,02–0,05 mW | 20–48 fJ | 80–190 W |
| 360 K | 1,2–2,9 mW | 1,2–2,9 pJ | 4,8–11,5 kW |

Rentang di tabel ini adalah susunan baca 128 bit lawan 32 bit.

## Apa artinya

1. **Baca bobot lokal menambah sekitar 13% energi lapisan AI.** Kontribusi
   ini jauh lebih besar daripada komunikasi antar sel, yang hanya 1%.
   Kesimpulan tahap 2 tetap berlaku: lapisan AI di lautan sel didominasi
   energi MAC itu sendiri, bukan perpindahan data.
2. **Syaratnya: baca harus lebar.**
   - Kalau bobot dibaca satu-satu lewat port sempit, satu baca (230 fJ)
     semahal MAC-nya, dan energi per MAC hampir dua kali lipat.
   - Aturan rancangan untuk RTL sel di tahap 3: SRAM dibaca 128 bit
     sekaligus ke register kecil, lalu dipakai 16 MAC berikutnya.
3. **Satu lompatan ke tetangga kira-kira 1,3–2,2 kali baca 32 bit dari SRAM
   16 KiB milik sendiri.** Jadi mengambil data dari sel tetangga hampir
   semurah membaca memori sendiri. Inilah dasar konsep ini, dan sekarang
   ada angkanya.
   - Pembanding di CPU: baca DRAM sekitar 640 pJ, menurut angka Horowitz
     yang saya ingat dan belum dicek. Itu ribuan kali lipat.
4. **Bocoran adalah risiko baru yang terbesar.**
   - Pada 360 K, SRAM 16 KiB bocor 1,2–2,9 pJ per siklus. Itu 5–13 kali
     energi satu MAC, di setiap sel yang menyala.
   - Pada 300 K bocorannya 60 kali lebih kecil.
   - Saklar daya di konsep hanya menolong sel yang diam, bukan sel yang
     bekerja.
   - Pendinginan *wafer* dan pilihan sel bit (Vt tinggi, tegangan retensi
     rendah) ikut menentukan apakah konsep ini hemat.
   - Angka bocoran ini paling tidak pasti: transistor ITRS 22 nm, belum
     FinFET 7 nm, tanpa skala.
5. **Luas: 16 KiB di 22 nm sekitar 16.000 µm².** Dengan skala luas sekitar
   0,27× ke 7 nm (asumsi), hasilnya sekitar 4.300 µm², persegi kira-kira
   66 µm. *Router* (171 µm²) dan MAC INT8 (58 µm²) kecil di sebelahnya.
   Jarak antar sel sekitar 70–100 µm masuk akal, jadi asumsi kabel 100 µm
   di tahap 1 dan 2 tidak optimistis.

## Pemeriksaan silang dan batas

| Hal | Status |
| --- | --- |
| CACTI lawan angka Horowitz 45 nm | CACTI 45 nm, 8 KiB, baca 64 bit sekitar 2,8 pJ (interpolasi 4 dan 16 KiB). Angka Horowitz yang saya ingat, belum dicek: sekitar 10 pJ. CACTI mungkin meremehkan sampai sekitar 3,5×. Bila begitu, baca bobot menjadi sekitar 120 fJ per MAC; energi per MAC sekitar 345 fJ, dan komunikasi tetap sekitar 1% |
| Skala 22 → 7 nm | Asumsi 0,35, rentang 0,25–0,5; semua hasil utama dihitung pada ketiganya |
| Bocoran | Tidak diskala; sangat peka suhu; transistor ITRS, bukan FinFET |
| Baca sempit berbagi baca lebar | Dianggap sempurna di simulator (16 bobot per baca 128 bit) |
| Token *dataflow* | Penyimpanan dan pencocokan token belum dihitung; diukur di RTL tahap 3 |
| Tulis SRAM | Tidak dihitung; pekerjaan uji hanya membaca data tetap |

## Langkah berikutnya

Tahap 3 adalah RTL satu sel. Isinya:

- ALU;
- register penyangga baca SRAM 128 bit;
- tabel pemicu *dataflow*;
- *router* dengan satu tahap register dan *clock gating*.

Energinya diukur dengan alat tahap 1, dan SRAM diwakili angka CACTI di
dokumen ini.
