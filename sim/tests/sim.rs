// SPDX-License-Identifier: Apache-2.0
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

#[test]
fn rtl_image_packs_tasks_and_flits_as_the_cell_reads_them() {
    use lautan_sim::rtl::{flit, layer_image, Task, K_MACV};
    let t = Task {
        kind: K_MACV,
        n: 4,
        lanes: 4,
        acc_base: 8,
        count: 4,
        next: Some(9),
        sram_base: 0x123,
        dx: 3,
        dy: 2,
        dtask: 15,
        mcast: true,
        clear: true,
    };
    let [w0, w1] = t.words();
    assert_eq!(w0 & 3, 1);
    assert_eq!(w0 >> 2 & 31, 4);
    assert_eq!(w0 >> 7 & 7, 4);
    assert_eq!(w0 >> 10 & 15, 8);
    assert_eq!(w0 >> 14 & 0xfff, 4);
    assert_eq!(w0 >> 26 & 15, 9);
    assert_eq!(w0 >> 30 & 1, 1);
    assert_eq!(w1, 0x123 | 3 << 14 | 2 << 19 | 15 << 24 | 1 << 28 | 1 << 29);
    assert_eq!(
        flit(0xdead_beef, 5, 3, 2, true, 9),
        0xdead_beef | 5 << 32 | 3 << 36 | 2 << 41 | 1 << 46 | 9 << 47
    );

    // 4 x 4 mesh, 4 x 16 blocks, batch 4: every cell holds 64 weight bytes
    // (16 words) and the tasks MACV x4, ADDV x4 (not in column 3), SEND x4,
    // after its region tag.
    let img = layer_image(4, 4, 16, 4, 12);
    let words = 16 * 16;
    let tasks = 16 * 8 + 4 * 3 * 4;
    assert_eq!(img.cfg.len(), 16 + words + 2 * tasks);
    assert_eq!(img.inject.len(), 4 * 4 * 4);
    assert_eq!(img.expect.len(), 16 * 4);
    assert_eq!(img.macs, 16 * 64 * 4);
    assert!(img.expect.iter().all(|&(cell, _, _, _)| cell % 4 == 0));
    assert_eq!(img.inject_per_column(), 16);
    let table = img.expect_table();
    assert_eq!(table.iter().filter(|&&v| v >> 32 == 1).count(), 64);
    for &(cell, task, index, value) in &img.expect {
        let at = (cell / 4) as usize * 64 + (task - 8) as usize * 16 + index as usize;
        assert_eq!(table[at], 1 << 32 | value as u64);
    }
}

#[test]
fn placing_a_program_moves_cells_destinations_and_injections() {
    use lautan_sim::rtl::{layer_program, unflit, CTRL_TAG, HOST_TASK};
    let prog = layer_program(3, 4, 16, 4, 7);
    let img = prog.place(8, 4, 2, 5);
    assert_eq!(img.p, 8);
    assert_eq!(img.cfg.len(), prog.cfg.len() + 9);
    // Tags first, on exactly the region's cells.
    let region: Vec<u32> = (2..5)
        .flat_map(|y| (4..7).map(move |x| y * 8 + x))
        .collect();
    let tagged: Vec<u32> = img.cfg[..9]
        .iter()
        .map(|&(c, a, d)| {
            assert_eq!((a, d), (CTRL_TAG, 5));
            c
        })
        .collect();
    assert_eq!(tagged, region);
    assert!(img.cfg.iter().all(|&(c, _, _)| region.contains(&c)));
    // A SEND to a neighbour stays inside the region; one to the host keeps
    // its host task.
    for &(c, a, d) in &img.cfg[9..] {
        if a < CTRL_TAG && a % 2 == 1 && (d >> 24) & 15 != HOST_TASK {
            assert!(
                region.contains(&((d >> 19 & 31) * 8 + (d >> 14 & 31))),
                "cell {c}"
            );
        }
    }
    for &(col, f) in &img.inject {
        let (_, _, dx, dy, mc, tag) = unflit(f);
        assert!((4..7).contains(&col) && dx == col && dy == 4 && mc && tag == 5);
    }
    assert!(img
        .expect
        .iter()
        .all(|&(c, _, _, _)| c % 8 == 4 && region.contains(&c)));
    // The injected flits pass two rows of other cells on their way.
    assert_eq!(
        img.link_flits,
        prog.link_flits + 2 * prog.inject.len() as u64
    );
}

#[test]
fn first_fit_and_release() {
    use lautan_sim::kernel::{Rect, Space};
    let mut s = Space::new(8, 8);
    let a = s.first_fit(4, 4).unwrap();
    assert_eq!(
        a,
        Rect {
            x: 0,
            y: 0,
            w: 4,
            h: 4
        }
    );
    s.take(a, 1);
    let b = s.first_fit(5, 2).unwrap();
    assert_eq!((b.x, b.y), (0, 4));
    s.take(b, 2);
    assert_eq!(s.first_fit(4, 4).map(|r| (r.x, r.y)), Some((4, 0)));
    assert_eq!(s.first_fit(8, 3), None);
    assert_eq!(s.release(1).len(), 16);
    assert_eq!(s.first_fit(8, 3).map(|r| (r.x, r.y)), Some((0, 0)));
    assert_eq!(s.first_fit(8, 5), None);
    assert_eq!(s.first_fit(3, 2).map(|r| (r.x, r.y)), Some((0, 0)));
    assert_eq!(s.first_fit(3, 8).map(|r| (r.x, r.y)), Some((5, 0)));
    assert_eq!(s.first_fit(4, 8), None);
    assert_eq!(s.free_cells(), 64 - 10);
}

#[test]
fn board_scenario_adds_up() {
    use lautan_sim::kernel::{board_scenario, Cmd};
    let s = board_scenario(8);
    let runs = s
        .cmds
        .iter()
        .filter(|c| matches!(c, Cmd::Run { .. }))
        .count();
    let waits = s
        .cmds
        .iter()
        .filter(|c| matches!(c, Cmd::WaitScrub))
        .count();
    assert_eq!((runs, waits), (3, 3));
    // A, B; E (zeros), F; A again: 64 results each.
    assert_eq!(s.expect.len(), 5 * 64);
    // E, in B's old cells, must give only zeros once they are scrubbed.
    let e: Vec<u32> = s
        .expect
        .iter()
        .filter(|e| e.0 == 1 && e.1 % 8 == 4 && e.1 / 8 < 4)
        .map(|e| e.4)
        .collect();
    assert_eq!(e, vec![0; 64]);
    assert_eq!(s.denied, 64);
    assert_eq!(s.stopped, 16);
    assert_eq!(s.macs, 6 * 4096 + 1600);
    // A's results at its second place equal those at its first.
    let values = |ph: u32, col: u32| -> Vec<u32> {
        s.expect
            .iter()
            .filter(|e| e.0 == ph && e.1 % 8 == col)
            .map(|e| e.4)
            .collect()
    };
    assert_eq!(values(0, 0).len(), 64);
    assert_eq!(values(0, 0), values(2, 0));
}

#[test]
fn compaction_lets_more_programs_in() {
    use lautan_sim::kernel::{frag, Compaction};
    let sizes = [2, 4, 8];
    let plain = frag(32, &sizes, 40.0, 3000, Compaction::None, 1);
    assert_eq!(plain.compactions, 0);
    for c in [Compaction::Full, Compaction::Local] {
        let packed = frag(32, &sizes, 40.0, 3000, c, 1);
        assert!(packed.compactions > 0, "{c:?}");
        assert!(packed.acceptance() > plain.acceptance(), "{c:?}");
    }
}
