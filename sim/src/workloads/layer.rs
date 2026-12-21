// SPDX-License-Identifier: Apache-2.0
//! One fully connected layer of INT8 inference, `Y = W X`, with the weights
//! stationary. `W` is m x k, `X` is k x batch.
//!
//! Cell (x, y) holds the block of `W` with rows `y*m/h ..` and columns
//! `x*k/w ..`; it never moves. Each activation `X[j][b]` enters at the top
//! row, in the column that owns `j`, and is multicast down that column. Every
//! cell multiply-accumulates its block into 32-bit partial sums, which are
//! added along the row towards x = 0, where `Y` comes out.

use super::Workload;
use crate::graph::{Class, Graph, NodeId, Op, C64};
use crate::mesh::Mesh;
use crate::rng::Rng;

pub fn build(mesh: &Mesh, m: usize, k: usize, batch: usize, seed: u64) -> Workload {
    let (w, h) = (mesh.w as usize, mesh.h as usize);
    assert!(
        m.is_multiple_of(h) && k.is_multiple_of(w),
        "m must divide by the mesh height, k by its width"
    );
    let (tm, tk) = (m / h, k / w);
    let mut g = Graph::default();
    let mut rng = Rng::new(seed);

    let mut wv = vec![0i64; m * k];
    let mut wn: Vec<NodeId> = vec![0; m * k];
    for i in 0..m {
        for j in 0..k {
            wv[i * k + j] = rng.int(-8, 7);
            let c = mesh.cell((j / tk) as u32, (i / tm) as u32);
            wn[i * k + j] = g.input(c, C64::real(wv[i * k + j] as f64), 8);
        }
    }
    let mut xv = vec![0i64; k * batch];
    let mut xn: Vec<NodeId> = vec![0; k * batch];
    for j in 0..k {
        for b in 0..batch {
            xv[j * batch + b] = rng.int(-8, 7);
            let c = mesh.cell((j / tk) as u32, 0);
            xn[j * batch + b] = g.input(c, C64::real(xv[j * batch + b] as f64), 8);
        }
    }

    let mut expect = Vec::with_capacity(m * batch);
    for i in 0..m {
        let y = (i / tm) as u32;
        for b in 0..batch {
            let mut part = Vec::with_capacity(w);
            for x in 0..w {
                let c = mesh.cell(x as u32, y);
                let mut acc = None;
                for j in x * tk..(x + 1) * tk {
                    let (wj, xj) = (wn[i * k + j], xn[j * batch + b]);
                    acc = Some(match acc {
                        None => g.op(c, Op::Mul(wj, xj), Class::Mac8, 32),
                        Some(a) => g.op(c, Op::Mac(a, wj, xj), Class::Mac8, 32),
                    });
                }
                part.push(acc.unwrap());
            }
            let mut acc = part[w - 1];
            for x in (0..w - 1).rev() {
                let c = mesh.cell(x as u32, y);
                acc = g.op(c, Op::Add(part[x], acc), Class::Add32, 32);
            }
            let want: i64 = (0..k).map(|j| wv[i * k + j] * xv[j * batch + b]).sum();
            expect.push((acc, C64::real(want as f64)));
        }
    }
    Workload {
        name: "lapisan AI",
        size: format!("{m}x{k}, batch {batch}, weight block {tm}x{tk}"),
        graph: g,
        expect,
        tol: 0.0,
    }
}

/// Link crossings weighted by bits: activations (8 bit) down each column,
/// partial sums (32 bit) along each row.
pub fn bit_hops(mesh: &Mesh, m: usize, k: usize, batch: usize) -> u64 {
    let (w, h) = (mesh.w as u64, mesh.h as u64);
    let (m, k, b) = (m as u64, k as u64, batch as u64);
    8 * k * b * (h - 1) + 32 * m * b * (w - 1)
}

/// Flit hops per MAC for square blocks of side `t` on a `p` x `p` mesh, from
/// the same counts as `bit_hops` (the reduction adds are left out of the
/// operations here, which makes the result slightly pessimistic).
pub fn hops_per_mac(p: u64, t: u64) -> f64 {
    let (m, k) = (p * t, p * t);
    let flits = (8 * k * (p - 1) + 32 * m * (p - 1)) as f64 / 32.0;
    flits / (m * k) as f64
}
