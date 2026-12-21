// SPDX-License-Identifier: Apache-2.0
//! `y = a * x + b` over a vector spread evenly across all cells. `x` never
//! moves; `a` and `b` start in cell 0 and are multicast once to every cell.

use super::Workload;
use crate::graph::{Class, Graph, Op, C64};
use crate::mesh::Mesh;
use crate::rng::Rng;

pub fn build(mesh: &Mesh, per_cell: usize, seed: u64) -> Workload {
    let mut g = Graph::default();
    let mut rng = Rng::new(seed);
    let (av, bv) = (rng.int(-100, 100) as f64, rng.int(-100, 100) as f64);
    let a = g.input(0, C64::real(av), 32);
    let b = g.input(0, C64::real(bv), 32);
    let mut expect = Vec::new();
    for c in 0..mesh.cells() as u32 {
        for _ in 0..per_cell {
            let xv = rng.int(-1000, 1000) as f64;
            let x = g.input(c, C64::real(xv), 32);
            let y = g.op(c, Op::Mac(b, a, x), Class::Mac32, 32);
            expect.push((y, C64::real(av * xv + bv)));
        }
    }
    Workload {
        name: "axpy",
        size: format!("{per_cell} elements/cell"),
        graph: g,
        expect,
        tol: 0.0,
    }
}

/// Link crossings: `a` and `b` each cross every link of a tree spanning
/// all cells once.
pub fn value_hops(mesh: &Mesh) -> u64 {
    2 * (mesh.cells() as u64 - 1)
}
