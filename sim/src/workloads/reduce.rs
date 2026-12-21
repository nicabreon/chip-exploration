// SPDX-License-Identifier: Apache-2.0
//! Sum of a vector spread evenly across all cells. Each cell sums its own
//! part; the partial sums are then added along every row towards x = 0 and
//! up column 0 towards cell 0. The graph fixes the order of the additions,
//! so the result does not depend on timing.

use super::Workload;
use crate::graph::{Class, Graph, NodeId, Op, C64};
use crate::mesh::Mesh;
use crate::rng::Rng;

pub fn build(mesh: &Mesh, per_cell: usize, seed: u64) -> Workload {
    assert!(per_cell > 0);
    let mut g = Graph::default();
    let mut rng = Rng::new(seed);
    let mut total = 0.0;
    let mut local: Vec<NodeId> = Vec::with_capacity(mesh.cells());
    for c in 0..mesh.cells() as u32 {
        let mut s = None;
        for _ in 0..per_cell {
            let v = rng.int(-1000, 1000) as f64;
            total += v;
            let x = g.input(c, C64::real(v), 32);
            s = Some(match s {
                None => x,
                Some(acc) => g.op(c, Op::Add(acc, x), Class::Add32, 32),
            });
        }
        local.push(s.unwrap());
    }
    let mut row = Vec::with_capacity(mesh.h as usize);
    for y in 0..mesh.h {
        let mut acc = local[mesh.cell(mesh.w - 1, y) as usize];
        for x in (0..mesh.w - 1).rev() {
            let c = mesh.cell(x, y);
            acc = g.op(c, Op::Add(local[c as usize], acc), Class::Add32, 32);
        }
        row.push(acc);
    }
    let mut acc = row[mesh.h as usize - 1];
    for y in (0..mesh.h - 1).rev() {
        acc = g.op(
            mesh.cell(0, y),
            Op::Add(row[y as usize], acc),
            Class::Add32,
            32,
        );
    }
    Workload {
        name: "reduksi",
        size: format!("{per_cell} elements/cell"),
        graph: g,
        expect: vec![(acc, C64::real(total))],
        tol: 0.0,
    }
}

/// Link crossings: one partial sum per cell except cell 0, one hop each.
pub fn value_hops(mesh: &Mesh) -> u64 {
    mesh.cells() as u64 - 1
}
