# Cerita repo ini: dari lautan sel sampai walker

Repo ini adalah catatan mencari konsep chip. **Konsep akhirnya belum ketemu.** Di
dalamnya ada ide yang sudah ditinggalkan dan ide yang masih dikejar, dan keduanya
sengaja disimpan. Halaman ini versi panjang dari pengantar di
[README](../README.md): mengapa tiap bagian ada, dan bagaimana yang satu melahirkan
yang berikutnya.

Aturannya sama sejak awal: buat idenya, ukur, bandingkan dengan lawan yang kuat,
lalu teruskan atau tinggalkan. Lawan yang lemah membuat ide apa pun terlihat bagus.

## Ringkasnya

| Bab | Pertanyaan | Jawaban | Akibatnya |
| --- | --- | --- | --- |
| 1 | Mahalkah memindahkan data ke tetangga? | Tidak, kira-kira seharga satu penjumlahan | Lautan sel layak dicoba |
| 2 | Bisakah lautan sel benar-benar dibuat? | Bisa, berjalan di FPGA tanpa kesalahan | Tinggal dibandingkan dengan yang lain |
| 3 | Lebih hemat dari yang sudah ada? | **Tidak** | Sel ditinggalkan |
| 4 | Lalu energinya habis di mana? | Memutuskan, untuk setiap operasi; dan DRAM | Lahir prinsip "putuskan sekali untuk banyak operasi" |
| 5 | Berlakukah prinsip itu untuk memori? | Ya, di simulasi 2,9× lebih cepat | Lahir walker |
| 6 | Bertahankah di perangkat keras sungguhan? | Ya, 7,2–8,1× untuk tabel hash 544 KiB | Walker jadi kandidat, belum jadi jawaban |

## Bab 1. Berangkat dari kepercayaan umum

Di dunia chip ada pegangan yang sangat umum: menghitung itu murah, memindahkan data
itu mahal. Kalau itu benar, chip terbaik adalah yang datanya tidak ke mana-mana.
Dari situ muncul **lautan sel**: banyak sel kecil tanpa CPU pusat. Tiap sel punya
memori dan penghitung sendiri, dan hanya berbicara dengan tetangganya.

Sebelum membuat apa pun, syaratnya diukur dulu. Kalau satu lompatan ke tetangga jauh
lebih mahal daripada hitungannya, idenya mati di tempat.

- **Satu lompatan ternyata murah:** 293 fJ dengan kabel 100 µm, atau 1,15× satu
  penjumlahan 32 bit ([tahap 1](energi-lompatan.md)).
- **Untuk AI, lompatannya jarang:** sekitar 1% energi kalau tiap sel memegang 16 KiB
  bobot. Untuk FFT berukuran besar sebaliknya, komunikasi mendominasi
  ([tahap 2](simulasi-sel.md)).
- **Membaca memori sel sendiri juga terjangkau,** asalkan dibaca lebar sekaligus
  ([energi SRAM](energi-sram.md)).

Ketiganya lolos, jadi selnya dibuat.

## Bab 2. Selnya jadi, dan berjalan

Satu sel ditulis dalam Verilog dan dicocokkan dengan simulator sampai ke jumlah
lompatannya ([tahap 3](sel-rtl.md)). Lalu 49 sel dipasang di papan FPGA Nexys Video
dan menjalankan lapisan AI 2,7 juta kali tanpa satu kesalahan pun
([tahap 4](papan.md)). Sesudah itu dibuat kernel mini yang membagi wilayah sel ke
beberapa program, sehingga program yang satu tidak bisa mengganggu yang lain.
Ongkosnya sekitar 1% energi per MAC ([tahap 5](kernel.md)).

Secara teknik ini berhasil. Tetapi ada satu angka yang mengganggu: satu perkalian di
dalam sel memakan 878 fJ, padahal perkaliannya sendiri hanya 221 fJ. Sisanya hampir
semua untuk **pengendalinya**, bukan untuk memindahkan data.

## Bab 3. Diadu, dan kalah

"Berjalan" belum berarti "lebih baik". Karena itu dibuat dua lawan, diukur dengan cara
yang persis sama ([tahap 6](pembanding.md)):

- **Untuk AI, lawannya larik sistolik.** Sel yang sudah diperbaiki (satu pengendali
  untuk 16 perkalian) turun dari 875 menjadi 323 fJ. Ia menang di batch kecil dan seri
  di batch sedang, tetapi kalah di batch besar: 259 fJ untuk larik sistolik, yang juga
  2,9× lebih padat.
- **Untuk program biasa, lawannya inti CPU RV32I sederhana.** Sel memakai **2,8–3,7×
  energinya** dan sekitar 15× luasnya. Sisi sel di sini adalah model yang ongkosnya
  diukur dari RTL, bukan mesh utuh.

Pengembangan sel dihentikan di sini. Kode, uji, dan angkanya tetap disimpan, supaya
orang lain tidak perlu mengulang jalan yang sama, dan supaya kesimpulannya bisa
diperiksa atau dibantah.

## Bab 4. Mengapa kalah, dan apa yang ditemukan

Kekalahan itu dibongkar gerbang demi gerbang. Hasilnya menjadi temuan utama repo ini,
[*What costs energy is deciding, not moving data*](report.md):

- **Yang mahal adalah memutuskan.** Di inti CPU itu, sekitar 76% energi satu instruksi
  habis untuk mengambil instruksi, membacanya, dan memilih datanya. Memilih dua operan
  dari 31 register saja memakan 36%, tiga kali ALU-nya.
- **Sel membayar ongkos yang sama dalam bentuk lain.** Tanpa CPU pusat pun, tiap sel
  tetap harus memilih tugas dan operannya: 42% energi setiap kali ia bekerja.
- **Larik sistolik hemat karena tidak memilih apa-apa.** Jalurnya sudah ditetapkan di
  kabelnya.

Jadi kepercayaan di Bab 1 perlu dipertajam: jarak dekat itu murah. Yang mahal adalah
memutuskan untuk setiap operasi, ditambah perjalanan jauh ke DRAM. Gagasan ini sudah
pernah disampaikan orang lain; yang ditambahkan di sini adalah pengukurannya. Dari situ
lahir prinsip yang dipakai seterusnya: **putuskan sekali untuk banyak operasi.**

## Bab 5. Prinsip yang sama, dibawa ke memori

Masih tersisa ongkos besar yang kedua, yaitu DRAM. Gagasan bahwa memori bisa memahami
struktur datanya sendiri dipopulerkan Blueshift Memory. Rancangan mereka tidak
dipublikasikan, jadi yang dibuat di sini versi sendiri
([memori yang tahu struktur data](memori-struktur.md)).

Pertama diukur CPU biasa. Saat menelusuri rantai acak, 89% waktunya habis menunggu
DRAM. Teknik perangkat lunak terbaik (AMAC) bisa menyembunyikan penantian itu, tetapi
dengan 125 instruksi per pencarian, tadinya 42. **Menunggu berubah menjadi
memutuskan**, persis ongkos yang ditemukan di Bab 4.

Maka dibuat **walker**: unit kecil di samping pengendali DRAM. Ia diberi tahu bentuk
tabelnya sekali, lalu mencari sendiri untuk ribuan permintaan. Di simulasi ia 2,9×
lebih cepat dari AMAC dengan 31 instruksi per pencarian. Kelemahannya juga tercatat:
ia membaca DRAM hampir dua kali lebih sering, karena tidak punya cache.

## Bab 6. Diuji di perangkat keras sungguhan

Simulasi memakai CPU dan DRAM buatan sendiri, jadi hasilnya belum cukup meyakinkan.
Walker lalu dipasang di FPGA, di samping inti 64-bit buatan orang lain (Rocket), DDR3
sungguhan, dan Linux ([walker di papan](papan-rocket.md)). Jalannya tidak mulus, dan
tiap hambatan mengajarkan sesuatu:

1. **Menyuruh satu per satu terlalu mahal:** hanya 2,1×. Satu perintah untuk seluruh
   daftar menaikkannya ke 5,0×. Prinsip "putuskan sekali" ternyata berlaku juga untuk
   cara menyuruh walkernya.
2. **Menyerahkan tabel dari cache CPU makan 17,7 ms.** Dengan mencatat baris mana yang
   dipegang CPU, tinggal sekitar 0,5 ms.
3. **Ada 64 jawaban salah dari 88,8 juta.** Penyebabnya satu peringatan Vivado yang
   terlewat. Setelah diperbaiki, tidak ada lagi yang salah dari 154,9 juta.
4. **Mungkin CPU yang lebih pintar tidak butuh walker?** Dicoba dengan inti
   *out-of-order* (NaxRiscv): keunggulannya tetap, 5,4–5,7×.
5. **Di tabel besar walker sempat kalah telak,** sampai 0,17×, karena pencatatannya
   hanya mencakup 2 MiB. Setelah diperluas ke 16 MiB, ia menang di semua ukuran yang
   diuji, dengan 2.048 pencarian per perubahan tabel.
6. **CPU terlalu lambat membaca jawabannya.** Cukup dengan memperbaiki programnya,
   hasilnya naik menjadi **7,2–8,1×** untuk tabel 544 KiB.

Walker masih kalah kalau tabelnya berubah lebih sering dari sekitar sekali per 64–128
pencarian.

## Di mana kita sekarang

Walker adalah kandidat terkuat sejauh ini, tetapi **belum menjadi jawaban**. Yang
masih terbuka:

- **Energinya belum diukur.** Ini yang paling menentukan. Tujuan awalnya kinerja per
  watt, sedangkan yang terbukti baru kecepatannya.
- **Baru diuji pada 50 MHz** dengan dua inti kecil. Di clock tinggi perbandingannya
  bisa berubah, terutama untuk tabel kecil yang muat di cache.
- **Walker baru satu bagian.** Ia mengurangi ongkos di sisi memori. Ongkos memilih di
  dalam inti CPU, temuan Bab 4, belum disentuh.

Poin terakhir itulah alasan pencariannya belum selesai: chip yang dicari barangkali
bukan walkernya, melainkan CPU yang memakai prinsip yang sama di semua bagiannya. Itu
arah, belum hasil.

## Peta isi repo

| Bab | Catatan | Kode | Status |
| --- | --- | --- | --- |
| 1 | `docs/energi-lompatan.md`, `docs/simulasi-sel.md`, `docs/energi-sram.md` | `rtl/router5.v`, `rtl/ops.v`, `sim/` | Selesai, angkanya masih dipakai |
| 2 | `docs/sel-rtl.md`, `docs/papan.md`, `docs/kernel.md` | `rtl/cell/`, `rtl/board/board_*.v`, `fpga/nexys-video.xdc` | Ditinggalkan, disimpan sebagai bukti |
| 3 | `docs/pembanding.md` | `rtl/ref/sys_array.v`, `rtl/ref/rv32_core.v`, `rtl/cell/df_pe.v` | Selesai; inti RV32I dipakai lagi di Bab 5 |
| 4 | `docs/report.md` | `tools/breakdown.py`, `rtl/ref/alu_stage.v` | Temuan utama |
| 5 | `docs/memori-struktur.md` | `rtl/ref/walker.v`, `rtl/ref/dcache.v`, `tb/dram_model.v` | Kandidat; energi belum diukur |
| 6 | `docs/papan-rocket.md` | `rtl/board/walk*.v`, `fpga/rocket/`, `bench/sweep.c` | Kandidat; energi belum diukur |

Untuk memeriksa sendiri angkanya, mulai dari [VERIFY.md](../VERIFY.md). Keluaran alat
yang asli ada di `results/`.
