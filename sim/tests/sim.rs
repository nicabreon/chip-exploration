use lautan_sim::engine::{self, Config};
use lautan_sim::graph::{Class, Graph, Op, C64};
use lautan_sim::mesh::Mesh;
use lautan_sim::workloads::{axpy, fft, layer, reduce};

#[test]
fn tree_links() {
    let mesh = Mesh::new(5, 3);
    let all: Vec<u32> = (1..15).collect();
    assert_eq!(
        mesh.tree_links(0, &all),
        14,
        "a broadcast spans every cell once"
    );
    let all_but_7: Vec<u32> = (0..15).filter(|&c| c != 7).collect();
    assert_eq!(mesh.tree_links(7, &all_but_7), 14);
    assert_eq!(mesh.tree_links(0, &[14]), mesh.distance(0, 14) as u64);
    // Two destinations behind each other share the first links.
    assert_eq!(mesh.tree_links(0, &[2, 4]), 4);
    assert_eq!(mesh.links(), 2 * (4 * 3 + 2 * 5));
}

#[test]
fn unicast_takes_one_cycle_per_hop() {
    let mesh = Mesh::new(6, 4);
    let (src, dst) = (mesh.cell(0, 0), mesh.cell(5, 3));
    let mut g = Graph::default();
    let a = g.input(src, C64::real(2.0), 32);
    let b = g.input(dst, C64::real(3.0), 32);
    let s = g.op(dst, Op::Add(a, b), Class::Add32, 32);
    let run = engine::run(&mesh, &g, &Config::default());
    assert_eq!(run.values[s as usize], C64::real(5.0));
    assert_eq!(run.stats.value_hops, 8);
    assert_eq!(run.stats.cycles, 9, "8 hops, then fire");
}

#[test]
fn link_carries_32_bits_per_cycle() {
    let mesh = Mesh::new(2, 1);
    for (bits, ops_per_cycle, cycles) in [(32, 1, 9), (8, 8, 3), (64, 8, 17)] {
        let mut g = Graph::default();
        let zero = g.input(1, C64::real(0.0), bits);
        for i in 0..8 {
            let x = g.input(0, C64::real(i as f64), bits);
            g.op(1, Op::Add(x, zero), Class::Add32, bits);
        }
        let cfg = Config {
            ops_per_cycle,
            ..Config::default()
        };
        let run = engine::run(&mesh, &g, &cfg);
        assert_eq!(run.stats.value_hops, 8);
        assert_eq!(run.stats.bit_hops, 8 * bits as u64);
        assert_eq!(run.stats.cycles, cycles, "{bits}-bit values");
    }
}

#[test]
fn axpy_is_correct_and_moves_only_the_constants() {
    for mesh in [Mesh::square(4), Mesh::new(5, 3)] {
        let w = axpy::build(&mesh, 16, 7);
        let run = engine::run(&mesh, &w.graph, &Config::default());
        w.check(&run.values).unwrap();
        assert_eq!(run.stats.value_hops, axpy::value_hops(&mesh));
        assert_eq!(run.stats.op_count(), 16 * mesh.cells() as u64);
        // Each op reads its x; cell 0 also reads a and b, which it holds.
        assert_eq!(
            run.stats.resident_read_bits,
            32 * (16 * mesh.cells() as u64 + 2 * 16)
        );
    }
}

#[test]
fn reduce_is_correct_and_sends_one_partial_per_cell() {
    for mesh in [Mesh::square(4), Mesh::new(7, 2)] {
        let w = reduce::build(&mesh, 10, 7);
        let run = engine::run(&mesh, &w.graph, &Config::default());
        w.check(&run.values).unwrap();
        assert_eq!(run.stats.value_hops, reduce::value_hops(&mesh));
        assert_eq!(run.stats.op_count(), 10 * mesh.cells() as u64 - 1);
    }
}

#[test]
fn layer_is_correct_and_matches_its_hop_count() {
    for (mesh, m, k, b) in [(Mesh::square(4), 16, 16, 3), (Mesh::new(2, 4), 8, 12, 2)] {
        let w = layer::build(&mesh, m, k, b, 7);
        let run = engine::run(&mesh, &w.graph, &Config::default());
        w.check(&run.values).unwrap();
        assert_eq!(run.stats.bit_hops, layer::bit_hops(&mesh, m, k, b));
        let macs = run.stats.ops[&Class::Mac8];
        assert_eq!(macs, (m * k * b) as u64);
        // Every MAC reads its weight; the top row also reads the
        // activations it holds, once per row of its weight block.
        let top_row_reads = (k * b * (m / mesh.h as usize)) as u64;
        assert_eq!(run.stats.resident_read_bits, 8 * (macs + top_row_reads));
    }
    // The formula used for large blocks agrees with the counts on a square mesh.
    let (p, t) = (4u64, 8u64);
    let mesh = Mesh::square(p as u32);
    let flits = layer::bit_hops(&mesh, (p * t) as usize, (p * t) as usize, 1) as f64 / 32.0;
    let per_mac = flits / ((p * t) * (p * t)) as f64;
    assert!((per_mac - layer::hops_per_mac(p, t)).abs() < 1e-12);
}

#[test]
fn fft_matches_the_direct_dft() {
    for (mesh, n) in [
        (Mesh::square(4), 256),
        (Mesh::new(8, 2), 256),
        (Mesh::square(2), 64),
    ] {
        let w = fft::build(&mesh, n, 7);
        let run = engine::run(&mesh, &w.graph, &Config::default());
        w.check(&run.values).unwrap();
        assert_eq!(run.stats.value_hops, fft::value_hops(&mesh, n));
        if mesh.w == mesh.h {
            let per_op = fft::hops_per_op(mesh.w as u64, n as u64);
            assert!((run.stats.hops_per_op() - per_op).abs() < 1e-12);
        }
    }
}

#[test]
fn runs_are_deterministic() {
    let mesh = Mesh::square(4);
    let w = fft::build(&mesh, 256, 9);
    let a = engine::run(&mesh, &w.graph, &Config::default());
    let b = engine::run(&mesh, &w.graph, &Config::default());
    assert_eq!(a.stats, b.stats);
    assert_eq!(a.values, b.values);
}
