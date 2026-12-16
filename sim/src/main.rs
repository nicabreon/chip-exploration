//! `lautan-sim [sweep]`: runs the four workloads over mesh sizes, checks every
//! result against its reference, and prints Markdown tables of hops per
//! operation and the share of energy spent moving values.
//! `WIRE_UM` sets the wire length of one hop (default 100 um).

use lautan_sim::energy::{self, Energy};
use lautan_sim::engine::{self, Config};
use lautan_sim::graph::Class;
use lautan_sim::mesh::Mesh;
use lautan_sim::workloads::{axpy, fft, layer, reduce, Workload};

fn main() {
    let wire_um: f64 = std::env::var("WIRE_UM")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(100.0);
    match std::env::args().nth(1).as_deref() {
        None | Some("sweep") => sweep(wire_um),
        Some(_) => {
            eprintln!("usage: lautan-sim [sweep]   (WIRE_UM: wire per hop, um; default 100)");
            std::process::exit(2);
        }
    }
}

fn sweep(wire_um: f64) {
    println!(
        "Kabel per lompatan {wire_um} um; satu lompatan flit 32 bit = {:.0} fJ.\n",
        energy::hop_fj(wire_um)
    );

    header("axpy: y = a*x + b (mac32)");
    for p in [4, 8, 16, 32] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &axpy::build(&mesh, 1024, 1), wire_um);
        assert_eq!(s.value_hops, axpy::value_hops(&mesh));
    }

    header("Reduksi: jumlah semua elemen (add32)");
    for p in [4, 8, 16, 32] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &reduce::build(&mesh, 1024, 2), wire_um);
        assert_eq!(s.value_hops, reduce::value_hops(&mesh));
    }

    header("Lapisan AI: Y = W X, INT8, bobot diam (mac8, add32 untuk reduksi)");
    let (m, k, b) = (512, 512, 4);
    for p in [2, 4, 8, 16, 32, 64] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &layer::build(&mesh, m, k, b, 3), wire_um);
        assert_eq!(s.bit_hops, layer::bit_hops(&mesh, m, k, b));
    }

    header("FFT radix-2, titik kompleks 64 bit (setengah butterfly = 2 mac32 + 1 add32)");
    for p in [4, 8, 16, 32] {
        let mesh = Mesh::square(p);
        let s = row(&mesh, &fft::build(&mesh, 1 << 16, 4), wire_um);
        assert_eq!(s.value_hops, fft::value_hops(&mesh, 1 << 16));
    }

    println!("\n### Lapisan AI menurut ukuran blok bobot (rumus, mesh 1024 x 1024)\n");
    println!("Rumus yang sama dengan hitungan simulator di atas (diperiksa sama persis).\n");
    println!("| Blok bobot per sel | Bobot per sel | h (flit/MAC) | Porsi komunikasi |");
    println!("| --- | --- | --- | --- |");
    let mac = energy::op_fj(Class::Mac8);
    for t in [4u64, 8, 16, 32, 64, 128, 256] {
        let h = layer::hops_per_mac(1024, t);
        let comm = h * energy::hop_fj(wire_um);
        println!(
            "| {t} x {t} | {} | {h:.4} | {:.1}% |",
            bytes(t * t),
            100.0 * comm / (comm + mac)
        );
    }

    println!("\n### FFT menurut lebar mesh (rumus, 64 titik per sel)\n");
    println!("Rumus yang sama dengan hitungan simulator di atas (diperiksa sama persis).");
    println!("Jalur ekspres: hanya energi kabel per jarak sel, tanpa repeater dan router ujung (asumsi).\n");
    println!("| Mesh | Titik | h (flit/op) | Porsi komunikasi, lompatan biasa | Porsi komunikasi, jalur ekspres |");
    println!("| --- | --- | --- | --- | --- |");
    let half = energy::op_fj(Class::HalfButterfly);
    for p in [32u64, 64, 128, 256, 1024] {
        let n = 64 * p * p;
        let h = fft::hops_per_op(p, n);
        let plain = h * energy::hop_fj(wire_um);
        let express = h * energy::express_fj(wire_um);
        println!(
            "| {p}x{p} | 2^{} | {h:.2} | {:.1}% | {:.1}% |",
            n.trailing_zeros(),
            100.0 * plain / (plain + half),
            100.0 * express / (express + half)
        );
    }
}

fn header(title: &str) {
    println!("\n### {title}\n");
    println!(
        "| Mesh | Ukuran | Data awal per sel | Operasi | Lompatan flit | h (flit/op) | Porsi komunikasi | Siklus | ALU sibuk | Tautan sibuk | Antrean maks |"
    );
    println!("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |");
}

fn row(mesh: &Mesh, w: &Workload, wire_um: f64) -> engine::Stats {
    let run = engine::run(mesh, &w.graph, &Config::default());
    if let Err(e) = w.check(&run.values) {
        eprintln!("{e}");
        std::process::exit(1);
    }
    let s = run.stats;
    let e = Energy::of(&s, wire_um);
    println!(
        "| {}x{} | {} | {} | {} | {:.0} | {:.4} | {:.1}% | {} | {:.0}% | {:.1}% | {} |",
        mesh.w,
        mesh.h,
        w.size,
        bytes(s.max_resident_bits / 8),
        s.op_count(),
        s.flit_hops(),
        s.hops_per_op(),
        100.0 * e.comm_share(),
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
