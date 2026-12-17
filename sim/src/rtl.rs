// SPDX-License-Identifier: Apache-2.0
//! Images for the RTL cell (rtl/cell, cell v0.2): the AI layer of
//! `workloads::layer`, mapped onto the cell's tasks, with the outputs and
//! link crossings the simulator expects.
//!
//! A program is made for its own p x p region with origin (0, 0)
//! (`layer_program`); `Image::place` moves it to any region of a mesh and
//! gives it a region tag, as the kernel does when it loads a program.
//!
//! Mapping on a p x p mesh, blocks of tm x tk weights per cell, batch b:
//! - MACV task `j` (j < batch): one token per 4 activations of batch column
//!   j, n = tm accumulators from j*tm, 4 lanes; its weight stream is the
//!   cell's block in the order (token, lane, row).
//! - ADDV task 4+j (all but the east column): adds the tm partial sums
//!   arriving from the east.
//! - SEND task 8+j: after MACV (and ADDV) finish, sends the tm sums west, or
//!   to the host from column 0.
//!
//! Activations are injected at the top row as column multicasts.

use crate::engine::{self, Config};
use crate::graph::Op;
use crate::mesh::Mesh;
use crate::workloads::layer;

pub const K_MACV: u32 = 1;
pub const K_ADDV: u32 = 2;
pub const K_SEND: u32 = 3;
pub const HOST_TASK: u32 = 15;

/// Flit width of cell v0.2.
pub const FW: u32 = 51;
/// Configuration addresses (cell_top.v): SRAM words, and the control
/// registers only the kernel writes.
pub const SRAM: u32 = 0x1000;
pub const CTRL_TAG: u32 = 0x20;
pub const CTRL_BUDGET: u32 = 0x21;
pub const CTRL_SCRUB: u32 = 0x22;
/// Budget word: limit the cell to `macs` multiply-accumulates.
pub fn budget(macs: u32) -> u32 {
    assert!(macs < 1 << 24);
    1 << 31 | macs
}

/// One task of the cell's task table, as cell_engine.v reads it.
#[derive(Clone, Copy, Debug, Default)]
pub struct Task {
    pub kind: u32,
    pub n: u32,
    pub lanes: u32,
    pub acc_base: u32,
    pub count: u32,
    pub next: Option<u32>,
    pub sram_base: u32,
    pub dx: u32,
    pub dy: u32,
    pub dtask: u32,
    pub mcast: bool,
    pub clear: bool,
}

impl Task {
    pub fn words(&self) -> [u32; 2] {
        assert!(self.n >= 1 && self.n <= 16 && self.lanes <= 4 && self.acc_base < 16);
        assert!(self.count < 4096 && self.sram_base < 16384 && self.dtask < 16);
        let (next, next_en) = match self.next {
            Some(t) => (t, 1),
            None => (0, 0),
        };
        let w0 = self.kind
            | self.n << 2
            | self.lanes << 7
            | self.acc_base << 10
            | self.count << 14
            | next << 26
            | next_en << 30;
        let w1 = self.sram_base
            | self.dx << 14
            | self.dy << 19
            | self.dtask << 24
            | (self.mcast as u32) << 28
            | (self.clear as u32) << 29;
        [w0, w1]
    }
}

/// A flit as cell_router.v reads it; `tag` is the region it belongs to.
pub fn flit(data: u32, task: u32, dx: u32, dy: u32, mcast: bool, tag: u32) -> u64 {
    assert!(task < 16 && dx < 32 && dy < 32 && tag < 16);
    data as u64
        | (task as u64) << 32
        | (dx as u64) << 36
        | (dy as u64) << 41
        | (mcast as u64) << 46
        | (tag as u64) << 47
}

/// The fields of a flit: (data, task, dx, dy, mcast, tag).
pub fn unflit(f: u64) -> (u32, u32, u32, u32, bool, u32) {
    (
        f as u32,
        (f >> 32) as u32 & 15,
        (f >> 36) as u32 & 31,
        (f >> 41) as u32 & 31,
        f >> 46 & 1 == 1,
        (f >> 47) as u32 & 15,
    )
}

#[derive(Clone, Debug)]
pub struct Image {
    /// Width and height of the mesh (of the region, for a program).
    pub p: u32,
    /// (cell, address, data) configuration writes.
    pub cfg: Vec<(u32, u32, u32)>,
    /// (cell, flit) injected by the host, in order per cell.
    pub inject: Vec<(u32, u64)>,
    /// (cell, task, index, value) expected on the host ports.
    pub expect: Vec<(u32, u32, u32, u32)>,
    /// Link crossings the simulator counts (32-bit flits).
    pub link_flits: u64,
    pub sim_cycles: u64,
    pub macs: u64,
}

/// The AI layer on a p x p mesh of its own, tag 1 on every cell (stage 3
/// and 4 images).
pub fn layer_image(p: u32, tm: usize, tk: usize, batch: usize, seed: u64) -> Image {
    layer_program(p, tm, tk, batch, seed).place(p, 0, 0, 1)
}

/// The AI layer as a program for a p x p region at (0, 0): no tag writes,
/// flits with tag 0. `Image::place` makes it runnable.
pub fn layer_program(p: u32, tm: usize, tk: usize, batch: usize, seed: u64) -> Image {
    assert!(batch <= 4 && tm * batch <= 16 && tk.is_multiple_of(4) && tm <= 16);
    assert!(p <= 31, "coordinates are 5 bits");
    let mesh = Mesh::square(p);
    let (m, k) = (p as usize * tm, p as usize * tk);
    let w = layer::build(&mesh, m, k, batch, seed);
    let run = engine::run(&mesh, &w.graph, &Config::default());
    w.check(&run.values)
        .expect("simulator disagrees with its reference");

    // The builder creates W (row-major) and then X (k x batch) first.
    let val = |id: usize| match w.graph.nodes[id].op {
        Op::Input(v) => v.re as i64,
        _ => panic!("node {id} is not an input"),
    };
    let wv = |i: usize, j: usize| val(i * k + j);
    let xv = |j: usize, b: usize| val(m * k + j * batch + b);

    let mut cfg = Vec::new();
    for y in 0..p {
        for x in 0..p {
            let c = y * p + x;
            // Weight stream: token q, lane l, row i.
            let mut bytes = Vec::with_capacity(tm * tk);
            for q in 0..tk / 4 {
                for l in 0..4 {
                    for i in 0..tm {
                        let row = y as usize * tm + i;
                        let col = x as usize * tk + 4 * q + l;
                        bytes.push(wv(row, col) as i8 as u8);
                    }
                }
            }
            for (wi, chunk) in bytes.chunks(4).enumerate() {
                let mut word = [0u8; 4];
                word[..chunk.len()].copy_from_slice(chunk);
                cfg.push((c, SRAM | wi as u32, u32::from_le_bytes(word)));
            }
            for b in 0..batch as u32 {
                let send = 8 + b;
                let mut tasks = vec![(
                    b,
                    Task {
                        kind: K_MACV,
                        n: tm as u32,
                        lanes: 4,
                        acc_base: b * tm as u32,
                        count: (tk / 4) as u32,
                        next: Some(send),
                        ..Task::default()
                    },
                )];
                if x < p - 1 {
                    tasks.push((
                        4 + b,
                        Task {
                            kind: K_ADDV,
                            n: tm as u32,
                            lanes: 1,
                            acc_base: b * tm as u32,
                            count: tm as u32,
                            next: Some(send),
                            ..Task::default()
                        },
                    ));
                }
                let (dx, dy, dtask) = if x > 0 {
                    (x - 1, y, 4 + b)
                } else {
                    (0, y, HOST_TASK)
                };
                tasks.push((
                    send,
                    Task {
                        kind: K_SEND,
                        n: tm as u32,
                        lanes: 1,
                        acc_base: b * tm as u32,
                        count: if x < p - 1 { 2 } else { 1 },
                        dx,
                        dy,
                        dtask,
                        ..Task::default()
                    },
                ));
                for (id, t) in tasks {
                    let [w0, w1] = t.words();
                    cfg.push((c, 2 * id, w0));
                    cfg.push((c, 2 * id + 1, w1));
                }
            }
        }
    }

    let mut inject = Vec::new();
    for x in 0..p {
        for b in 0..batch {
            for q in 0..tk / 4 {
                let mut word = [0u8; 4];
                for (l, byte) in word.iter_mut().enumerate() {
                    *byte = xv(x as usize * tk + 4 * q + l, b) as i8 as u8;
                }
                let data = u32::from_le_bytes(word);
                inject.push((x, flit(data, b as u32, x, p - 1, true, 0)));
            }
        }
    }

    let mut expect = Vec::new();
    for (n, &(_, v)) in w.expect.iter().enumerate() {
        let (row, b) = (n / batch, n % batch);
        let (y, i) = (row / tm, row % tm);
        expect.push((
            y as u32 * p,
            8 + b as u32,
            i as u32,
            v.re as i64 as i32 as u32,
        ));
    }

    let bits = layer::bit_hops(&mesh, m, k, batch);
    assert_eq!(bits % 32, 0);
    assert_eq!(bits, run.stats.bit_hops);
    Image {
        p,
        cfg,
        inject,
        expect,
        link_flits: bits / 32,
        sim_cycles: run.stats.cycles,
        macs: (m * k * batch) as u64,
    }
}

impl Image {
    /// This program, made for a p x p region at (0, 0), placed at (ox, oy)
    /// of a `mesh` x `mesh` mesh as region `tag`: the kernel's loader.
    /// - every cell of the region first gets its tag (CTRL_TAG);
    /// - cells move by (ox, oy), and so do the destinations of the tasks
    ///   that send to another cell;
    /// - the host injects column x at the top of mesh column ox + x; the
    ///   multicast runs down to the region's last row, and only the cells
    ///   with the flit's tag take a copy, so a region below another one
    ///   is fed through it. That costs oy more link crossings per flit.
    pub fn place(&self, mesh: u32, ox: u32, oy: u32, tag: u32) -> Image {
        let p = self.p;
        assert!(ox + p <= mesh && oy + p <= mesh && mesh <= 31);
        assert!((1..16).contains(&tag), "tag 0 is a free cell");
        let at = |c: u32| (oy + c / p) * mesh + ox + c % p;
        let mut cfg: Vec<(u32, u32, u32)> = (0..p * p).map(|c| (at(c), CTRL_TAG, tag)).collect();
        for &(c, a, d) in &self.cfg {
            let mut d = d;
            // Word 1 of a task that sends to another cell.
            if a < CTRL_TAG && a % 2 == 1 && (d >> 24) & 15 != HOST_TASK {
                let (dx, dy) = ((d >> 14) & 31, (d >> 19) & 31);
                assert!(dx < p && dy < p, "destination outside the region");
                d = d & !(0x3ff << 14) | (dx + ox) << 14 | (dy + oy) << 19;
            }
            cfg.push((at(c), a, d));
        }
        let inject = self
            .inject
            .iter()
            .map(|&(col, f)| {
                let (data, task, dx, dy, mc, _) = unflit(f);
                (ox + col, flit(data, task, dx + ox, dy + oy, mc, tag))
            })
            .collect::<Vec<_>>();
        let expect = self
            .expect
            .iter()
            .map(|&(c, t, i, v)| (at(c), t, i, v))
            .collect();
        Image {
            p: mesh,
            cfg,
            link_flits: self.link_flits + oy as u64 * inject.len() as u64,
            inject,
            expect,
            sim_cycles: self.sim_cycles,
            macs: self.macs,
        }
    }

    /// Flits injected per column; the injections are grouped by column, in
    /// column order, with the same number for every column.
    pub fn inject_per_column(&self) -> usize {
        let per = self.inject.len() / self.p as usize;
        assert!(self
            .inject
            .iter()
            .enumerate()
            .all(|(n, &(col, _))| col as usize == n / per));
        per
    }

    /// The expected results as a table the board runner indexes directly:
    /// entry y*64 + (task-8)*16 + index holds 1 << 32 | value for the output
    /// of cell (0, y), and 0 where no output is expected.
    pub fn expect_table(&self) -> Vec<u64> {
        let mut table = vec![0u64; self.p as usize * 64];
        for &(c, t, i, v) in &self.expect {
            assert!(c % self.p == 0 && (8..12).contains(&t) && i < 16);
            let at = (c / self.p) as usize * 64 + (t - 8) as usize * 16 + i as usize;
            assert_eq!(table[at], 0);
            table[at] = 1 << 32 | v as u64;
        }
        table
    }

    /// Writes cfg.hex, inject.hex, expect.hex, expect_table.hex and
    /// params.vh into `dir`.
    pub fn write(&self, dir: &std::path::Path) -> std::io::Result<()> {
        use std::fmt::Write as _;
        std::fs::create_dir_all(dir)?;
        let mut s = String::new();
        for &(c, a, d) in &self.cfg {
            writeln!(s, "{c:04x}{a:04x}{d:08x}").unwrap();
        }
        std::fs::write(dir.join("cfg.hex"), &s)?;
        s.clear();
        for &(c, f) in &self.inject {
            // column in bits 63..52, the 51-bit flit below
            writeln!(s, "{c:03x}{f:013x}").unwrap();
        }
        std::fs::write(dir.join("inject.hex"), &s)?;
        s.clear();
        for &(c, t, i, v) in &self.expect {
            writeln!(s, "{c:04x}{t:02x}{i:02x}{v:08x}").unwrap();
        }
        std::fs::write(dir.join("expect.hex"), &s)?;
        s.clear();
        for v in self.expect_table() {
            writeln!(s, "{v:09x}").unwrap();
        }
        std::fs::write(dir.join("expect_table.hex"), &s)?;
        let params = format!(
            "`define P {}\n`define NCFG {}\n`define NINJ {}\n`define INJ_PER_COL {}\n`define NEXP {}\n`define LINK_FLITS {}\n`define SIM_CYCLES {}\n`define MACS {}\n",
            self.p,
            self.cfg.len(),
            self.inject.len(),
            self.inject_per_column(),
            self.expect.len(),
            self.link_flits,
            self.sim_cycles,
            self.macs
        );
        std::fs::write(dir.join("params.vh"), params)
    }
}
