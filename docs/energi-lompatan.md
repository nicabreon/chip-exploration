# Energi satu lompatan lawan satu operasi (tahap 1)

## Pertanyaan

Lautan sel memindahkan data antar sel tetangga, bukan lewat cache dan bus
bersama. Konsep ini hanya masuk akal kalau satu lompatan ke sel tetangga
tidak jauh lebih mahal daripada operasi yang dikerjakan pada data itu. Tahap
ini mengukur keduanya pada pustaka sel yang sama.

## Cara ukur

Jalankan `tools/measure-energy.sh`. Untuk setiap rangkaian, langkahnya sebagai
berikut.

1. yosys 0.71 memetakan RTL ke ASAP7. Pustaka yang dipakai adalah RVT dengan
   *corner* TT pada 0,7 V. Semua *flip-flop* memakai `DFFHQNx1`. Tanpa
   larangan, `dfflibmap` memilih varian x4, yang menaikkan energi lompatan
   sekitar 10%.
2. iverilog 12 menjalankan netlist level gerbang pada 1 GHz. Datanya acak dan
   tidak ada siklus diam. Model simulasi tiap sel dibuat dari grup `function`
   dan `ff` di Liberty oleh `tools/liberty.py`.
3. RTL dan netlist diberi stimulus yang sama. *Checksum* keluaran keduanya
   harus sama; kalau tidak, skrip berhenti. Keempat rangkaian lolos.
4. `tools/liberty.py` menghitung energi dari jumlah perubahan sinyal di VCD.
   Ada tiga komponen.
   - *Switching*: ½·C·V² untuk setiap perubahan, dengan C dari kapasitansi
     pin tujuan.
   - *Internal*: dari tabel `internal_power` Liberty, rata-rata naik dan
     turun, dijumlahkan untuk pin VDD dan VSS.
   - Bocoran: nilai dari Liberty dikali waktu siklus.
5. Energi kabel ke sel tetangga ditambahkan secara analitik: jumlah bit kabel
   yang berubah per lompatan × ½·C·V², dengan C = 0,2 fF/µm × panjang.

| Rangkaian | Isi | Satuan "satu operasi" |
| --- | --- | --- |
| `router5` | *Router* lima arah (utara, timur, selatan, barat, sel sendiri). Flit 36 bit (32 data + 4 kendali). Register masuk, mux 5:1 per keluaran, register keluar. | Satu flit maju satu lompatan. Kelima port penuh setiap siklus. |
| `add32` | Penjumlah 32 bit, operan dan hasil diregister | Satu penjumlahan |
| `mac8` | Kali-tambah INT8 ke akumulator 32 bit (operasi inferensi AI) | Satu MAC |
| `mac32` | Kali-tambah 32 bit (32 bit bawah hasil kali) | Satu MAC |

Semua rangkaian memiliki register di masukan dan keluaran. Dengan begitu
energi *clock* dihitung dengan cara yang sama di kedua sisi.

## Hasil (diukur, 10.000 siklus)

Energi per lompatan untuk satu flit 32+4 bit, dengan kabel 0,2 fF/µm
(asumsi):

| Panjang kabel per lompatan | Energi kabel | Energi lompatan total | Lompatan / `add32` | Lompatan / `mac8` | Lompatan / `mac32` |
| --- | --- | --- | --- | --- | --- |
| 50 µm | 44 fJ | 249 fJ | 0,97 | 1,13 | 0,27 |
| 100 µm | 88 fJ | 293 fJ | 1,15 | 1,33 | 0,31 |
| 200 µm | 176 fJ | 382 fJ | 1,49 | 1,73 | 0,41 |
| 1.000 µm (jalur ekspres) | 882 fJ | 1.087 fJ | 4,25 | 4,92 | 1,16 |

Rincian per rangkaian. Kolom "register" adalah pin *clock* ditambah energi D
dan Q *flip-flop*; sisanya adalah logika dan kabel lokalnya.

| Rangkaian | fJ per operasi | Register | Pin *clock* saja | Jumlah sel | Luas |
| --- | --- | --- | --- | --- | --- |
| `router5` (per lompatan, tanpa kabel antar sel) | 205 | 152 (74%) | 104 | 1.055 | 171 µm² |
| `add32` | 256 | 195 (76%) | 133 | 245 | 42 µm² |
| `mac8` | 221 | 86 (39%) | 67 | 555 | 58 µm² |
| `mac32` | 937 | 194 (21%) | 133 | 2.487 | 264 µm² |

Bocoran pada *corner* TT RVT berada di bawah 0,3 fJ per operasi untuk semua
rangkaian, sehingga dapat diabaikan pada 1 GHz.

Kepekaan (diukur):

- 2.000 lawan 10.000 siklus: hasil berbeda kurang dari 0,3%.
- *Slew* masukan 20 lawan 50 ps: kurang dari 0,5%.

Kedua asumsi ini tidak menggerakkan hasil. Asumsi kabel lain soal: hasilnya
sebanding lurus dengan kapasitansi per µm.

## Apa artinya

1. **Satu lompatan ke tetangga kira-kira semahal satu penjumlahan 32 bit**,
   atau 1,3× satu MAC INT8 pada jarak 100 µm. Lompatan tidak murah, tetapi
   juga tidak berlipat-lipat lebih mahal. Konsep lolos tahap ini, dengan
   satu syarat: setiap nilai yang dipindah harus dipakai beberapa kali
   sebelum pindah lagi.
   - Energi per operasi = E_op + h × E_lompatan, dengan h = lompatan per
     operasi.
   - Untuk MAC INT8 pada 100 µm, h = 0,25 memberi porsi komunikasi sekitar
     25%, sedangkan h = 1 memberi sekitar 57%.
   - **Usulan gerbang tahap 2:** simulator harus menunjukkan h ≤ 0,25 pada
     pekerjaan AI. Ini usulan, bukan keputusan.
2. **Pembanding yang sebenarnya adalah akses memori, bukan ALU.** Di prosesor
   biasa, satu operand dari cache L1 jauh lebih mahal daripada operasinya.
   Angka Horowitz untuk 45 nm, dari ingatan dan belum dicek ulang: baca 32
   bit dari SRAM 8 KB sekitar 10 pJ, sedangkan penjumlahan 32 bit sekitar
   0,1 pJ. Jika rasio semacam itu bertahan di 7 nm, satu lompatan
   (sekitar 1× penjumlahan) jauh lebih murah daripada satu akses cache.
   Tahap ini **tidak** mengukur SRAM, jadi klaim ini belum terbukti.
3. **Energi *router* didominasi register, bukan kabel.** Register menyumbang
   74% energi *router*, dan setengahnya pin *clock*. Kabel 100 µm hanya
   sekitar 30% energi satu lompatan. Tiga perbaikan yang perlu diukur di
   tahap 3:
   - satu tahap register per lompatan, bukan dua (masuk dan keluar);
   - *clock gating* per port saat tidak ada flit, karena lalu lintas nyata
     tidak 100%;
   - jalur ekspres yang melewati beberapa sel tanpa register di setiap sel.
4. **Jalur ekspres 1 mm berharga sekitar 4× penjumlahan** dan didominasi
   kabel. Itu masih lebih murah daripada sepuluh lompatan pendek (sekitar
   2,9 pJ), asalkan *repeater* tidak menambah banyak. *Repeater* belum
   dihitung.

## Asumsi dan batas

| Hal | Nilai | Status | Arah kesalahan |
| --- | --- | --- | --- |
| Kapasitansi kabel antar sel | 0,2 fF/µm | Asumsi, angka umum metal menengah; bukan dari berkas teknologi ASAP7 | Energi kabel sebanding lurus |
| Jarak antar sel | 50–1.000 µm | Asumsi; ukuran sel belum ditentukan | — |
| Kabel lokal dalam rangkaian | 0,2 fF per pin tujuan | Asumsi, tanpa *place-and-route* | Semua rangkaian diremehkan sedikit |
| *Glitch* | Tidak dihitung (simulasi tanpa tunda) | Batas alat | Pengali paling diremehkan; rasio lompatan/MAC terlalu tinggi, jadi hasil ini konservatif terhadap konsep |
| Pohon *clock* | Tidak dihitung; hanya pin *clock* | Batas alat | Semua rangkaian ber-register diremehkan |
| Data | Acak, sekitar 50% bit berubah per siklus | Asumsi | Data nyata berubah lebih jarang di kedua sisi |
| Utilisasi | Semua port *router* penuh setiap siklus | Asumsi | Energi per lompatan pada beban rendah tanpa *clock gating* lebih tinggi |
| *Router* | Satu flit per port, tanpa *buffer* antrean, tanpa alokasi atau kendali aliran | Penyederhanaan | *Router* nyata lebih mahal |
| Kondisi `when` di `internal_power` | Dirata-rata | Penyederhanaan | Kecil |
| Pustaka | ASAP7 adalah PDK prediktif akademik, bukan proses pabrik | Batas | Angka mutlak bisa meleset; rasio lebih dapat dipercaya |
| *Repeater* jalur ekspres | Tidak dihitung | Batas | Jalur 1 mm diremehkan |
| SRAM lokal sel | Tidak diukur; ASAP7 terbuka tidak menyertakan model daya SRAM | Celah | Poin 2 di atas belum terbukti |

## Langkah berikutnya

- **Tahap 2** (simulator sel): mengukur h, yaitu lompatan per operasi, untuk
  empat pekerjaan uji, lalu memakai angka energi di atas untuk menghitung
  porsi komunikasi.
- **Tahap 3** (RTL satu sel): mengukur ulang *router* dengan satu tahap
  register dan *clock gating*.
- Energi baca SRAM butuh model memori. Pilihannya: model analitik
  (misalnya CACTI) atau *compiler* SRAM terbuka. Keduanya perlu diunduh,
  jadi tanya pemilik dulu.
