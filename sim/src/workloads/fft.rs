// SPDX-License-Identifier: Apache-2.0
//! Radix-2 decimation-in-time FFT of n complex points (64 bits each: two
//! 32-bit halves).
//!
//! Point i lives in cell `i / (n / cells)`, cells numbered row by row. The
//! first `log2(n / cells)` stages stay inside a cell. Every later stage pairs
//! each cell with the cell whose number differs in one bit: 1, 2, 4 ... cells
//! away along x, then along y. Each point crosses to its partner once per
//! such stage.

use std::f64::consts::PI;

use super::Workload;
use crate::graph::{Class, Graph, NodeId, Op, C64};
use crate::mesh::Mesh;
use crate::rng::Rng;

pub fn build(mesh: &Mesh, n: usize, seed: u64) -> Workload {
    let cells = mesh.cells();
    assert!(
        n.is_power_of_two() && mesh.w.is_power_of_two() && mesh.h.is_power_of_two(),
        "n and the mesh sides must be powers of two"
    );
    assert!(n >= cells, "fewer points than cells");
    let per = n / cells;
    let owner = |i: usize| (i / per) as u32;
    let bits = n.trailing_zeros();
    let rev = |i: usize| i.reverse_bits() >> (usize::BITS - bits);

    let mut rng = Rng::new(seed);
    let input: Vec<C64> = (0..n).map(|_| C64::new(rng.unit(), rng.unit())).collect();

    let mut g = Graph::default();
    let mut cur: Vec<NodeId> = (0..n)
        .map(|i| g.input(owner(i), input[rev(i)], 64))
        .collect();
    let mut len = 2;
    while len <= n {
        let half = len / 2;
        let mut next = cur.clone();
        for start in (0..n).step_by(len) {
            for j in 0..half {
                let ang = -2.0 * PI * j as f64 / len as f64;
                let w = C64::new(ang.cos(), ang.sin());
                let (u, v) = (cur[start + j], cur[start + j + half]);
                next[start + j] = g.op(
                    owner(start + j),
                    Op::ButterflyTop(u, v, w),
                    Class::HalfButterfly,
                    64,
                );
                next[start + j + half] = g.op(
                    owner(start + j + half),
                    Op::ButterflyBottom(u, v, w),
                    Class::HalfButterfly,
                    64,
                );
            }
        }
        cur = next;
        len *= 2;
    }

    // Expected values by the direct DFT sum: every bin for small n, 64
    // sampled bins otherwise.
    let bins: Vec<usize> = if n <= 1024 {
        (0..n).collect()
    } else {
        (0..64).map(|_| rng.int(0, n as i64 - 1) as usize).collect()
    };
    let expect = bins
        .into_iter()
        .map(|f| {
            let mut s = C64::default();
            for (t, &x) in input.iter().enumerate() {
                let ang = -2.0 * PI * ((f * t) % n) as f64 / n as f64;
                s = s + x * C64::new(ang.cos(), ang.sin());
            }
            (cur[f], s)
        })
        .collect();
    Workload {
        name: "FFT",
        size: format!("{n} points, {per} points/cell"),
        graph: g,
        expect,
        tol: 1e-9,
    }
}

/// Link crossings: each point crosses (w - 1) + (h - 1) links over all the
/// stages that leave the cell.
pub fn value_hops(mesh: &Mesh, n: usize) -> u64 {
    n as u64 * ((mesh.w - 1) + (mesh.h - 1)) as u64
}

/// Flit hops per half butterfly on a `p` x `p` mesh: every 64-bit point (two
/// flits) crosses 2(p - 1) links, and there are n half butterflies in each of
/// the log2(n) stages. It grows with the side of the mesh, not with the data
/// per cell.
pub fn hops_per_op(p: u64, n: u64) -> f64 {
    4.0 * (p - 1) as f64 / n.trailing_zeros() as f64
}
