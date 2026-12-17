// SPDX-License-Identifier: Apache-2.0
//! `lautan-sim [sweep]`: runs the four workloads over mesh sizes, checks every
//! result against its reference, and prints Markdown tables of hops per
//! operation and where the energy goes: operations, hops between cells, and
//! reads of each cell's own SRAM.
//!
//! `WIRE_UM` sets the wire length of one hop (default 100 um);
//! `SRAM_SCALE` the 22 nm to 7 nm factor for SRAM reads (default 0.35).

use lautan_sim::energy::{self, Energy, Model};
use lautan_sim::engine::{self, Config};
use lautan_sim::graph::Class;
use lautan_sim::mesh::Mesh;
use lautan_sim::workloads::{axpy, fft, layer, reduce, Workload};

fn env_f64(name: &str, default: f64) -> f64 {
    std::env::var(name)
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(default)
}

fn main() {
    let model = Model {
        wire_um: env_f64("WIRE_UM", 100.0),
        sram_scale: env_f64("SRAM_SCALE", energy::SRAM_SCALE),
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        None | Some("sweep") => sweep(&model),
        Some("rtl-layer") if args.len() == 7 => {
            let num = |i: usize| -> usize { args[i].parse().expect("a number") };
            let img =
                lautan_sim::rtl::layer_image(num(2) as u32, num(3), num(4), num(5), num(6) as u64);
            img.write(std::path::Path::new(&args[1]))
                .expect("cannot write the image");
            println!(
                "{} config writes, {} injected flits, {} outputs, {} link flits, {} MACs, {} simulator cycles",
                img.cfg.len(),
                img.inject.len(),
                img.expect.len(),
                img.link_flits,
                img.macs,
                img.sim_cycles
            );
        }
        Some("kernel-board") if args.len() == 3 => {
            let p = args[2].parse().expect("a number");
            let s = lautan_sim::kernel::board_scenario(p);
            s.write(std::path::Path::new(&args[1]))
                .expect("cannot write the script");
            println!(
                "{} commands, {} injected flits, {} outputs, {} MACs, {} denied, {} stopped",
                s.cmds.len(),
                s.inject.len(),
                s.expect.len(),
                s.macs,
                s.denied,
                s.stopped
            );
            for l in &s.log {
                println!("  {l}");
            }
        }
        Some("kernel-frag") => kernel_frag(&model),
        Some(_) => {
            eprintln!(
                "usage: lautan-sim [sweep]                              (env: WIRE_UM, SRAM_SCALE)\n       lautan-sim rtl-layer DIR P TM TK BATCH SEED   images for tb/tb_mesh.v\n       lautan-sim kernel-board DIR P                  stage 5 script for the board\n       lautan-sim kernel-frag                         fragmentation and compaction"
            );
            std::process::exit(2);
        }
    }
}

fn sweep(m: &Model) {
    println!(
        "Kabel per lompatan {} um; satu lompatan flit 32 bit = {:.0} fJ; baca SRAM lokal = {:.2} fJ/bit (faktor skala {}).\n",
        m.wire_um,
        energy::hop_fj(m.wire_um),
        m.sram_fj_per_bit(),
        m.sram_scale
    );

    header("axpy: y = a*x + b (mac32)");
    for p in [4, 8, 16, 32] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &axpy::build(&mesh, 1024, 1), m);
        assert_eq!(s.value_hops, axpy::value_hops(&mesh));
    }

    header("Reduksi: jumlah semua elemen (add32)");
    for p in [4, 8, 16, 32] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &reduce::build(&mesh, 1024, 2), m);
        assert_eq!(s.value_hops, reduce::value_hops(&mesh));
    }

    header("Lapisan AI: Y = W X, INT8, bobot diam (mac8, add32 untuk reduksi)");
    let (rows, cols, batch) = (512, 512, 4);
    for p in [2, 4, 8, 16, 32, 64] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &layer::build(&mesh, rows, cols, batch, 3), m);
        assert_eq!(s.bit_hops, layer::bit_hops(&mesh, rows, cols, batch));
    }

    header("FFT radix-2, titik kompleks 64 bit (setengah butterfly = 2 mac32 + 1 add32)");
    for p in [4, 8, 16, 32] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &fft::build(&mesh, 1 << 16, 4), m);
        assert_eq!(s.value_hops, fft::value_hops(&mesh, 1 << 16));
    }

    println!("\n### Lapisan AI menurut ukuran blok bobot (rumus, mesh 1024 x 1024)\n");
    println!("Rumus yang sama dengan hitungan simulator di atas (diperiksa sama persis).");
    println!("Setiap MAC membaca satu bobot 8 bit dari SRAM selnya.\n");
    println!("| Blok bobot per sel | Bobot per sel | h (flit/MAC) | Porsi komunikasi | Porsi baca SRAM |");
    println!("| --- | --- | --- | --- | --- |");
    let mac = energy::op_fj(Class::Mac8);
    let sram = 8.0 * m.sram_fj_per_bit();
    for t in [4u64, 8, 16, 32, 64, 128, 256] {
        let h = layer::hops_per_mac(1024, t);
        let comm = h * energy::hop_fj(m.wire_um);
        let total = mac + sram + comm;
        println!(
            "| {t} x {t} | {} | {h:.4} | {:.1}% | {:.1}% |",
            bytes(t * t),
            100.0 * comm / total,
            100.0 * sram / total
        );
    }

    println!("\n### Energi per MAC INT8, blok bobot 128 x 128 (16 KiB) per sel, menurut faktor skala SRAM\n");
    println!("| Faktor skala 22 nm ke 7 nm | MAC | Baca bobot | Lompatan | Jumlah |");
    println!("| --- | --- | --- | --- | --- |");
    let comm = layer::hops_per_mac(1024, 128) * energy::hop_fj(m.wire_um);
    for scale in [0.25, energy::SRAM_SCALE, 0.5] {
        let sram = 8.0 * energy::SRAM_FJ_PER_BIT_22NM * scale;
        println!(
            "| {scale} | {mac:.0} fJ | {sram:.0} fJ | {comm:.1} fJ | {:.0} fJ |",
            mac + sram + comm
        );
    }

    println!("\n### FFT menurut lebar mesh (rumus, 64 titik per sel)\n");
    println!("Rumus yang sama dengan hitungan simulator di atas (diperiksa sama persis).");
    println!("Jalur ekspres: hanya energi kabel per jarak sel, tanpa repeater dan router ujung (asumsi).");
    println!(
        "Baca SRAM tidak termasuk: FFT membaca masukannya sekali; nilai antara adalah token.\n"
    );
    println!("| Mesh | Titik | h (flit/op) | Porsi komunikasi, lompatan biasa | Porsi komunikasi, jalur ekspres |");
    println!("| --- | --- | --- | --- | --- |");
    let half = energy::op_fj(Class::HalfButterfly);
    for p in [32u64, 64, 128, 256, 1024] {
        let n = 64 * p * p;
        let h = fft::hops_per_op(p, n);
        let plain = h * energy::hop_fj(m.wire_um);
        let express = h * energy::express_fj(m.wire_um);
        println!(
            "| {p}x{p} | 2^{} | {h:.2} | {:.1}% | {:.1}% |",
            n.trailing_zeros(),
            100.0 * plain / (plain + half),
            100.0 * express / (express + half)
        );
    }
}

/// Fragmentation of a 64 x 64 lautan under a random stream of programs, with
/// and without compaction, at several offered loads.
fn kernel_frag(m: &Model) {
    use lautan_sim::kernel::{frag, Compaction, MOVE_FLITS_PER_CELL};
    let (s, steps) = (64u32, 20_000u64);
    let sizes = [2u32, 4, 8, 16];
    let mean_side = sizes.iter().sum::<u32>() as f64 / sizes.len() as f64;
    println!(
        "Lautan {s}x{s} sel; tiap langkah satu program tiba, lebar dan tinggi acak dari {sizes:?}; umur geometris; {steps} langkah; penempatan first fit."
    );
    println!(
        "Pemadatan, bila program baru tidak muat tetapi sel kosong cukup: penuh = menata ulang semua wilayah (terbesar dulu, first fit); lokal = memilih tempat yang paling sedikit menabrak wilayah lain dan memindahkan hanya wilayah yang tertabrak ke tempat kosong. Satu sel yang dipindah membawa {MOVE_FLITS_PER_CELL} flit (16 KiB SRAM + 32 kata tugas); semua sel berpindah serentak dengan rute XY.\n"
    );
    println!("| Beban ditawarkan | Pemadatan | Program diterima | Sel terpakai rata-rata | Pemadatan per 1000 program | Sel dipindah per pemadatan | Siklus per pemadatan (batas bawah) | Terlama | Energi per pemadatan |");
    println!("| --- | --- | --- | --- | --- | --- | --- | --- | --- |");
    for load in [0.5, 0.7, 0.9, 1.1] {
        let life = load * (s * s) as f64 / (mean_side * mean_side);
        for compact in [Compaction::None, Compaction::Full, Compaction::Local] {
            let st = frag(s, &sizes, life, steps, compact, 5);
            let per = |v: u64| {
                if st.compactions == 0 {
                    "-".to_string()
                } else {
                    format!("{:.0}", v as f64 / st.compactions as f64)
                }
            };
            let energy = if st.compactions == 0 {
                "-".to_string()
            } else {
                format!(
                    "{:.1} uJ",
                    st.compaction_energy_j(m) / st.compactions as f64 * 1e6
                )
            };
            println!(
                "| {:.0}% | {} | {:.1}% | {:.1}% | {:.1} | {} | {} | {} | {} |",
                100.0 * load,
                match compact {
                    Compaction::None => "tidak",
                    Compaction::Full => "penuh",
                    Compaction::Local => "lokal",
                },
                100.0 * st.acceptance(),
                100.0 * st.utilisation,
                1000.0 * st.compactions as f64 / st.arrivals as f64,
                per(st.moved_cells),
                per(st.busiest_link_flits),
                if st.compactions == 0 {
                    "-".to_string()
                } else {
                    st.max_busiest_link_flits.to_string()
                },
                energy
            );
        }
    }
}

fn header(title: &str) {
    println!("\n### {title}\n");
    println!(
        "| Mesh | Ukuran | Data awal per sel | Operasi | Lompatan flit | h (flit/op) | Baca SRAM (bit/op) | Porsi komunikasi | Porsi baca SRAM | Siklus | ALU sibuk | Tautan sibuk | Antrean maks |"
    );
    println!("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |");
}

fn row(mesh: &Mesh, w: &Workload, m: &Model) -> engine::Stats {
    let run = engine::run(mesh, &w.graph, &Config::default());
    if let Err(e) = w.check(&run.values) {
        eprintln!("{e}");
        std::process::exit(1);
    }
    let s = run.stats;
    let e = Energy::of(&s, m);
    println!(
        "| {}x{} | {} | {} | {} | {:.0} | {:.4} | {:.1} | {:.1}% | {:.1}% | {} | {:.0}% | {:.1}% | {} |",
        mesh.w,
        mesh.h,
        w.size,
        bytes(s.max_resident_bits / 8),
        s.op_count(),
        s.flit_hops(),
        s.hops_per_op(),
        s.resident_read_bits as f64 / s.op_count() as f64,
        100.0 * e.comm_share(),
        100.0 * e.sram_share(),
        s.cycles,
        100.0 * s.alu_busy(),
        100.0 * s.link_busy(),
        s.max_queue,
    );
    s
}

fn bytes(b: u64) -> String {
    if b >= 1024 && b.is_multiple_of(1024) {
        format!("{} KiB", b / 1024)
    } else {
        format!("{b} B")
    }
}
