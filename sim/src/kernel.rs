// SPDX-License-Identifier: Apache-2.0
//! The mini space-sharing kernel (stage 5, docs/kernel.md).
//!
//! The kernel gives programs regions of cells, not slices of time. Its
//! mechanisms are in the cell (cell v0.2, rtl/cell):
//! - a region tag per cell, which only the kernel writes: a cell takes a
//!   token only if the token carries its tag, and its own tokens carry it;
//! - a budget of multiply-accumulates per cell: when it is spent, the cell
//!   stops and drops what reaches it;
//! - a scrub command that zeroes the cell's SRAM and resets its engine.
//!
//! The policy runs here, on the host: `Space` places regions (first fit),
//! `Kernel` loads programs into them, frees them, and writes the command
//! script a board sequencer runs (rtl/board/board_kernel.v). `frag` studies
//! how fragmented a large lautan gets and what compacting it costs.

use crate::energy;
use crate::rng::Rng;
use crate::rtl::{self, Image, CTRL_BUDGET, CTRL_SCRUB, SRAM};

/// A rectangle of cells.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
}

impl Rect {
    pub fn area(&self) -> u32 {
        self.w * self.h
    }

    pub fn cells(&self, mesh_w: u32) -> impl Iterator<Item = u32> + '_ {
        (self.y..self.y + self.h)
            .flat_map(move |y| (self.x..self.x + self.w).map(move |x| y * mesh_w + x))
    }
}

/// Who owns each cell of a w x h lautan: 0 for a free cell, else the tag
/// of a region.
#[derive(Clone, Debug)]
pub struct Space {
    pub w: u32,
    pub h: u32,
    owner: Vec<u32>,
}

impl Space {
    pub fn new(w: u32, h: u32) -> Self {
        Space {
            w,
            h,
            owner: vec![0; (w * h) as usize],
        }
    }

    pub fn owner(&self, x: u32, y: u32) -> u32 {
        self.owner[(y * self.w + x) as usize]
    }

    pub fn fits(&self, r: Rect) -> bool {
        r.x + r.w <= self.w
            && r.y + r.h <= self.h
            && r.cells(self.w).all(|c| self.owner[c as usize] == 0)
    }

    pub fn take(&mut self, r: Rect, tag: u32) {
        assert!(tag != 0 && self.fits(r));
        for c in r.cells(self.w).collect::<Vec<_>>() {
            self.owner[c as usize] = tag;
        }
    }

    /// Frees the cells of region `tag`; returns them.
    pub fn release(&mut self, tag: u32) -> Vec<u32> {
        let mut freed = Vec::new();
        for (c, o) in self.owner.iter_mut().enumerate() {
            if *o == tag {
                *o = 0;
                freed.push(c as u32);
            }
        }
        freed
    }

    /// First fit: the free w x h rectangle with the smallest (y, x).
    pub fn first_fit(&self, w: u32, h: u32) -> Option<Rect> {
        if w == 0 || h == 0 || w > self.w || h > self.h {
            return None;
        }
        // Owned cells in [0, x) x [0, y), so any rectangle is O(1).
        let sw = (self.w + 1) as usize;
        let mut sum = vec![0u32; sw * (self.h + 1) as usize];
        for y in 0..self.h as usize {
            for x in 0..self.w as usize {
                let own = (self.owner[y * self.w as usize + x] != 0) as u32;
                sum[(y + 1) * sw + x + 1] =
                    own + sum[y * sw + x + 1] + sum[(y + 1) * sw + x] - sum[y * sw + x];
            }
        }
        let (w, h) = (w as usize, h as usize);
        for y in 0..=self.h as usize - h {
            for x in 0..=self.w as usize - w {
                let owned = sum[(y + h) * sw + x + w] + sum[y * sw + x]
                    - sum[y * sw + x + w]
                    - sum[(y + h) * sw + x];
                if owned == 0 {
                    return Some(Rect {
                        x: x as u32,
                        y: y as u32,
                        w: w as u32,
                        h: h as u32,
                    });
                }
            }
        }
        None
    }

    pub fn free_cells(&self) -> usize {
        self.owner.iter().filter(|&&o| o == 0).count()
    }
}

// ---- the board script ----------------------------------------------------

/// One command of the board sequencer (rtl/board/board_kernel.v).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Cmd {
    /// Configuration write: cell, address, data.
    Cfg(u32, u32, u32),
    /// Inject entries first .. first + count of the injection list, then
    /// wait until the mesh is quiet. Starts the next phase.
    Run { first: u32, count: u32 },
    /// Wait until no cell is scrubbing.
    WaitScrub,
}

/// What the kernel did, as the board runs it, and what the run must give.
#[derive(Clone, Debug, Default)]
pub struct Script {
    pub p: u32,
    pub cmds: Vec<Cmd>,
    /// (column, flit) injected at the top row.
    pub inject: Vec<(u32, u64)>,
    /// (phase, cell, task, index, value) expected on the host ports.
    pub expect: Vec<(u32, u32, u32, u32, u32)>,
    pub macs: u64,
    pub denied: u64,
    /// Most cells stopped by their budget at the end of a phase.
    pub stopped: u32,
    /// Plain-language log of the kernel's steps.
    pub log: Vec<String>,
}

/// A loaded program: its region and what it is expected to do.
#[derive(Clone, Debug)]
pub struct Region {
    pub tag: u32,
    pub rect: Rect,
    pub image: Image,
}

/// The kernel on a p x p mesh: places programs, frees regions, and writes
/// the script. Tags 1..15 are handed out in turn and never reused within a
/// script, so a stale token can never match a later region.
pub struct Kernel {
    pub space: Space,
    pub script: Script,
    next_tag: u32,
    phase: u32,
    /// Injection lists of the programs loaded since the last run.
    queued: Vec<Vec<(u32, u64)>>,
}

impl Kernel {
    pub fn new(p: u32) -> Self {
        Kernel {
            space: Space::new(p, p),
            script: Script {
                p,
                ..Script::default()
            },
            next_tag: 1,
            phase: 0,
            queued: Vec::new(),
        }
    }

    /// Loads `prog` (made for a region of its own) into the first free
    /// region of its size: tag, configuration, and optionally a budget of
    /// `budget` MACs per cell. Its injections run with the next `run`.
    pub fn load(&mut self, name: &str, prog: &Image, budget: Option<u32>) -> Region {
        let rect = self
            .space
            .first_fit(prog.p, prog.p)
            .unwrap_or_else(|| panic!("no free {0}x{0} region for {name}", prog.p));
        assert!(self.next_tag < 16, "out of tags");
        let tag = self.next_tag;
        self.next_tag += 1;
        self.space.take(rect, tag);
        let image = prog.place(self.space.w, rect.x, rect.y, tag);
        for &(c, a, d) in &image.cfg {
            self.script.cmds.push(Cmd::Cfg(c, a, d));
        }
        if let Some(b) = budget {
            for c in rect.cells(self.space.w) {
                self.script
                    .cmds
                    .push(Cmd::Cfg(c, CTRL_BUDGET, rtl::budget(b)));
            }
        }
        self.script.log.push(format!(
            "load {name}: region {tag}, {}x{} at ({}, {}){}",
            rect.w,
            rect.h,
            rect.x,
            rect.y,
            budget.map_or(String::new(), |b| format!(", budget {b} MACs per cell"))
        ));
        self.queued.push(image.inject.clone());
        Region { tag, rect, image }
    }

    /// Frees region `tag`: every cell is scrubbed (SRAM zeroed, engine and
    /// tag reset) before it can be given out again.
    pub fn free(&mut self, name: &str, tag: u32) {
        let cells = self.space.release(tag);
        assert!(!cells.is_empty(), "region {tag} does not exist");
        for &c in &cells {
            self.script.cmds.push(Cmd::Cfg(c, CTRL_SCRUB, 0));
        }
        self.script.cmds.push(Cmd::WaitScrub);
        self.script.log.push(format!(
            "free {name}: region {tag}, scrub {} cells",
            cells.len()
        ));
    }

    /// Expected outputs of a loaded region in the coming run.
    pub fn expect(&mut self, r: &Region) {
        for &(c, t, i, v) in &r.image.expect {
            self.script.expect.push((self.phase, c, t, i, v));
        }
    }

    /// Runs everything loaded since the last run: the injection lists are
    /// interleaved, so the regions work at the same time.
    pub fn run(&mut self) {
        let first = self.script.inject.len() as u32;
        let lists = std::mem::take(&mut self.queued);
        let longest = lists.iter().map(Vec::len).max().unwrap_or(0);
        for n in 0..longest {
            for l in &lists {
                if let Some(&e) = l.get(n) {
                    self.script.inject.push(e);
                }
            }
        }
        let count = self.script.inject.len() as u32 - first;
        self.script.cmds.push(Cmd::Run { first, count });
        self.script
            .log
            .push(format!("run phase {}: {count} injected flits", self.phase));
        self.phase += 1;
    }
}

/// The board scenario on a p x p mesh, in quadrants of q = p/2 (AI layer,
/// blocks of 4 x 16 weights per cell, batch 4):
///
/// phase 0  A (0,0), B (q,0): normal programs.
///          C (0,q): its column-0 cells send their results into A instead
///          of to the host, as a program whose loader check failed would.
///          Every such token must be denied, and A's results stay right.
///          D (q,q): budget of 100 MACs per cell, below the 256 it needs:
///          all of D stops, nothing comes out of it.
/// phase 1  free B and D (scrub). E into B's old cells: B's tasks but no
///          weights written, so it computes with whatever the SRAM holds;
///          scrubbed, every result is 0. F into D's old cells: normal.
/// phase 2  free C. A again, now at (0,q): the same compiled program at
///          another place gives the same results.
pub fn board_scenario(p: u32) -> Script {
    assert!(
        (4..=16).contains(&p),
        "2 x 2 quadrants of at least 2 x 2 cells"
    );
    let q = p / 2;
    let (tm, tk, batch) = (4, 16, 4);
    let prog = |seed| rtl::layer_program(q, tm, tk, batch, seed);
    let per_cell = (tm * tk * batch) as u64;
    let mut k = Kernel::new(p);

    let a_prog = prog(51);
    let a = k.load("A", &a_prog, None);
    k.expect(&a);
    let b = k.load("B", &prog(52), None);
    k.expect(&b);
    let c = k.load("C", &prog(53), None);
    // C's column-0 SENDs (tasks 8..11) go to A's ADDV tasks (4..7) in the
    // same row of A: word 1 of the task, rewritten after loading.
    let mut denied = 0;
    for cmd in k.script.cmds.iter_mut() {
        if let Cmd::Cfg(cell, addr, data) = cmd {
            let (x, y) = (*cell % p, *cell / p);
            let in_c = c.rect.x == x && (c.rect.y..c.rect.y + q).contains(&y);
            if in_c && (2 * 8 + 1..2 * 12).contains(addr) && *addr % 2 == 1 {
                let b = (*addr - 1) / 2 - 8;
                let target_y = y - c.rect.y + a.rect.y;
                *data = *data & !(0x3fff << 14) | a.rect.x << 14 | target_y << 19 | (4 + b) << 24;
                denied += tm as u64;
            }
        }
    }
    assert_eq!(denied, (q as usize * batch * tm) as u64);
    k.script.log.push(format!(
        "C's column-0 results now go to A's ADDV tasks: {denied} tokens to deny"
    ));
    let d = k.load("D", &prog(54), Some(100));
    k.run();

    k.free("B", b.tag);
    k.free("D", d.tag);
    let mut e_prog = prog(55);
    e_prog.cfg.retain(|&(_, addr, _)| addr & SRAM == 0);
    for v in e_prog.expect.iter_mut() {
        v.3 = 0;
    }
    let e = k.load("E (no weights written)", &e_prog, None);
    k.expect(&e);
    let f = k.load("F", &prog(56), None);
    k.expect(&f);
    k.run();

    k.free("C", c.tag);
    let a2 = k.load("A again", &a_prog, None);
    k.expect(&a2);
    k.run();

    let s = &mut k.script;
    let cells = (q * q) as u64;
    s.macs = cells * per_cell * 6 + cells * 100;
    s.denied = denied;
    s.stopped = q * q;
    k.script
}

impl Script {
    /// Writes script.hex, inject.hex, expect_rom.vh, params.vh and
    /// script.txt into `dir`.
    pub fn write(&self, dir: &std::path::Path) -> std::io::Result<()> {
        use std::fmt::Write as _;
        std::fs::create_dir_all(dir)?;
        let mut s = String::new();
        for c in &self.cmds {
            let w: u64 = match *c {
                Cmd::Cfg(cell, a, d) => {
                    assert!(cell < 256 && a < 1 << 13);
                    (cell as u64) << 48 | (a as u64) << 32 | d as u64
                }
                Cmd::Run { first, count } => {
                    assert!(first < 1 << 16 && count < 1 << 16);
                    1 << 60 | (count as u64) << 16 | first as u64
                }
                Cmd::WaitScrub => 2 << 60,
            };
            writeln!(s, "{w:016x}").unwrap();
        }
        std::fs::write(dir.join("script.hex"), &s)?;
        s.clear();
        for &(col, f) in &self.inject {
            assert!(col < 256 && f < 1 << rtl::FW);
            writeln!(s, "{col:02x}{f:014x}").unwrap();
        }
        std::fs::write(dir.join("inject.hex"), &s)?;

        // The expected results as a function the runner calls once per
        // cell with a constant cell number, so synthesis keeps one small
        // ROM for each cell that has outputs.
        s.clear();
        writeln!(
            s,
            "// Expected results, by {{phase[1:0], cell[7:0], task[1:0], index[3:0]}}:"
        )
        .unwrap();
        writeln!(s, "// 1 << 32 | value, 0 where no result is expected.").unwrap();
        writeln!(s, "function [32:0] expect_rom(input [15:0] key);").unwrap();
        writeln!(s, "    case (key)").unwrap();
        let mut seen = std::collections::HashSet::new();
        for &(ph, c, t, i, v) in &self.expect {
            assert!(ph < 4 && c < 256 && (8..12).contains(&t) && i < 16);
            let key = ph << 14 | c << 6 | (t - 8) << 4 | i;
            assert!(seen.insert(key), "two results for one key");
            writeln!(s, "        16'h{key:04x}: expect_rom = 33'h1{v:08x};").unwrap();
        }
        writeln!(s, "        default: expect_rom = 33'h0;").unwrap();
        writeln!(s, "    endcase").unwrap();
        writeln!(s, "endfunction").unwrap();
        std::fs::write(dir.join("expect_rom.vh"), &s)?;

        let phases = self
            .cmds
            .iter()
            .filter(|c| matches!(c, Cmd::Run { .. }))
            .count();
        let params = format!(
            "`define P {}\n`define NCMD {}\n`define NINJ {}\n`define NEXP {}\n`define MACS {}\n`define DENIED {}\n`define STOPPED {}\n`define PHASES {}\n",
            self.p,
            self.cmds.len(),
            self.inject.len(),
            self.expect.len(),
            self.macs,
            self.denied,
            self.stopped,
            phases
        );
        std::fs::write(dir.join("params.vh"), params)?;
        std::fs::write(dir.join("script.txt"), self.log.join("\n") + "\n")
    }
}

// ---- fragmentation and compaction ---------------------------------------

/// Cost of moving one cell's contents to another cell over the mesh:
/// its 16 KiB SRAM as 32-bit flits, plus its 32 task words.
pub const MOVE_FLITS_PER_CELL: u64 = 16 * 1024 / 4 + 32;

#[derive(Clone, Copy, Debug, Default)]
pub struct FragStats {
    pub arrivals: u64,
    pub accepted: u64,
    /// Accepted only thanks to a compaction.
    pub accepted_after_compaction: u64,
    /// Mean share of the cells owned, sampled every step.
    pub utilisation: f64,
    pub compactions: u64,
    pub moved_cells: u64,
    pub flit_hops: u64,
    /// Sum over compactions of the busiest link's flits: a lower bound of
    /// the compaction time in cycles (one flit per link per cycle).
    pub busiest_link_flits: u64,
    pub max_busiest_link_flits: u64,
}

impl FragStats {
    pub fn acceptance(&self) -> f64 {
        self.accepted as f64 / self.arrivals as f64
    }

    /// Energy of all compactions, J: flit hops plus one SRAM read and one
    /// write of 128 bits per four flits moved (the write assumed equal to
    /// the read).
    pub fn compaction_energy_j(&self, m: &energy::Model) -> f64 {
        let hop = self.flit_hops as f64 * energy::hop_fj(m.wire_um);
        let lines = (self.moved_cells * MOVE_FLITS_PER_CELL) as f64 / 4.0;
        let sram = 2.0 * lines * 128.0 * m.sram_fj_per_bit();
        (hop + sram) * 1e-15
    }
}

/// What the kernel does when a program does not fit although enough cells
/// are free.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Compaction {
    /// Turn the program away.
    None,
    /// Repack every region, largest first, by first fit.
    Full,
    /// Pick the place for the new program that overlaps the fewest cells of
    /// other regions, and move only those regions, each to a free place.
    Local,
}

/// A random stream of programs on an s x s lautan: every step one program
/// arrives, with width and height drawn from `sizes`, and lives a
/// geometric number of steps with mean `life`. First fit places it; when it
/// does not fit, `compact` says what happens.
pub fn frag(
    s: u32,
    sizes: &[u32],
    life: f64,
    steps: u64,
    compact: Compaction,
    seed: u64,
) -> FragStats {
    let mut rng = Rng::new(seed);
    let mut space = Space::new(s, s);
    // (tag, rect, departure step); tags are reused, they only name regions.
    let mut live: Vec<(u32, Rect, u64)> = Vec::new();
    let mut next_tag = 1u32;
    let mut st = FragStats::default();
    let mut util = 0.0;
    for step in 0..steps {
        live.retain(|&(tag, _, until)| {
            if until <= step {
                space.release(tag);
                false
            } else {
                true
            }
        });
        let w = sizes[rng.int(0, sizes.len() as i64 - 1) as usize];
        let h = sizes[rng.int(0, sizes.len() as i64 - 1) as usize];
        // Geometric lifetime with mean `life`.
        let u = (rng.next_u64() >> 11) as f64 / (1u64 << 53) as f64;
        let until = step + 1 + ((1.0 - u).ln() / (1.0 - 1.0 / life).ln()).floor() as u64;
        st.arrivals += 1;
        let mut placed = space.first_fit(w, h);
        if placed.is_none() && compact != Compaction::None && space.free_cells() >= (w * h) as usize
        {
            let plan = match compact {
                Compaction::Full => repack(&space, &live, w, h),
                _ => local_move(&space, &live, w, h),
            };
            if let Some((new_space, moves)) = plan {
                st.compactions += 1;
                let cost = move_cost(s, &moves);
                st.moved_cells += cost.0;
                st.flit_hops += cost.1;
                st.busiest_link_flits += cost.2;
                st.max_busiest_link_flits = st.max_busiest_link_flits.max(cost.2);
                for (l, m) in live.iter_mut().zip(&moves) {
                    l.1 = m.1;
                }
                space = new_space;
                placed = space.first_fit(w, h);
                assert!(placed.is_some());
                st.accepted_after_compaction += 1;
            }
        }
        if let Some(r) = placed {
            let tag = next_tag;
            next_tag = next_tag % 1_000_000 + 1;
            space.take(r, tag);
            live.push((tag, r, until));
            st.accepted += 1;
        }
        util += 1.0 - space.free_cells() as f64 / (s * s) as f64;
    }
    st.utilisation = util / steps as f64;
    st
}

/// Repacks the live regions, largest first, by first fit into an empty
/// lautan, and checks that a w x h region then fits. Returns the new space
/// and, for every live region in order, (old rect, new rect).
fn repack(
    space: &Space,
    live: &[(u32, Rect, u64)],
    w: u32,
    h: u32,
) -> Option<(Space, Vec<(Rect, Rect)>)> {
    let mut order: Vec<usize> = (0..live.len()).collect();
    order.sort_by_key(|&i| {
        (
            std::cmp::Reverse(live[i].1.area()),
            live[i].1.y,
            live[i].1.x,
        )
    });
    let mut fresh = Space::new(space.w, space.h);
    let mut new_rect = vec![None; live.len()];
    for i in order {
        let (tag, r, _) = live[i];
        let n = fresh.first_fit(r.w, r.h)?;
        fresh.take(n, tag);
        new_rect[i] = Some(n);
    }
    fresh.first_fit(w, h)?;
    let moves = live
        .iter()
        .zip(new_rect)
        .map(|(l, n)| (l.1, n.unwrap()))
        .collect();
    Some((fresh, moves))
}

/// Finds a w x h window whose overlapped regions can all move to free
/// places, choosing the window that moves the fewest cells (then the
/// smallest (y, x)). Returns the new space, with the window still free, and
/// (old rect, new rect) for every live region in order.
fn local_move(
    space: &Space,
    live: &[(u32, Rect, u64)],
    w: u32,
    h: u32,
) -> Option<(Space, Vec<(Rect, Rect)>)> {
    let index: std::collections::HashMap<u32, usize> =
        live.iter().enumerate().map(|(i, l)| (l.0, i)).collect();
    // Every window, with the regions it overlaps and their total area.
    let mut candidates: Vec<(u32, u32, u32, Vec<usize>)> = Vec::new();
    for y in 0..=space.h - h {
        for x in 0..=space.w - w {
            let mut hit: Vec<usize> = Vec::new();
            for c in (Rect { x, y, w, h }).cells(space.w) {
                let o = space.owner[c as usize];
                if o != 0 && !hit.contains(&index[&o]) {
                    hit.push(index[&o]);
                }
            }
            let cost = hit.iter().map(|&i| live[i].1.area()).sum();
            candidates.push((cost, y, x, hit));
        }
    }
    candidates.sort_by_key(|c| (c.0, c.1, c.2));
    const RESERVED: u32 = u32::MAX;
    for (_, y, x, mut hit) in candidates.into_iter().take(256) {
        let mut tmp = space.clone();
        for &i in &hit {
            tmp.release(live[i].0);
        }
        let window = Rect { x, y, w, h };
        tmp.take(window, RESERVED);
        hit.sort_by_key(|&i| std::cmp::Reverse(live[i].1.area()));
        let mut moved = Vec::new();
        for &i in &hit {
            let r = live[i].1;
            match tmp.first_fit(r.w, r.h) {
                Some(n) => {
                    tmp.take(n, live[i].0);
                    moved.push((i, n));
                }
                None => break,
            }
        }
        if moved.len() == hit.len() {
            tmp.release(RESERVED);
            let mut moves: Vec<(Rect, Rect)> = live.iter().map(|l| (l.1, l.1)).collect();
            for (i, n) in moved {
                moves[i].1 = n;
            }
            return Some((tmp, moves));
        }
    }
    None
}

/// (cells moved, flit hops, flits on the busiest link) when every moved
/// region's cells send their contents to their new cells at once, XY
/// routed.
fn move_cost(s: u32, moves: &[(Rect, Rect)]) -> (u64, u64, u64) {
    let mut load = vec![0u64; (4 * s * s) as usize];
    let (mut cells, mut hops) = (0, 0);
    for &(from, to) in moves {
        if from == to {
            continue;
        }
        for dy in 0..from.h {
            for dx in 0..from.w {
                let (mut x, mut y) = (from.x + dx, from.y + dy);
                let (tx, ty) = (to.x + dx, to.y + dy);
                cells += 1;
                while (x, y) != (tx, ty) {
                    let dir = if tx > x {
                        0
                    } else if tx < x {
                        1
                    } else if ty > y {
                        2
                    } else {
                        3
                    };
                    load[(4 * (y * s + x) + dir) as usize] += MOVE_FLITS_PER_CELL;
                    hops += MOVE_FLITS_PER_CELL;
                    match dir {
                        0 => x += 1,
                        1 => x -= 1,
                        2 => y += 1,
                        _ => y -= 1,
                    }
                }
            }
        }
    }
    (cells, hops, load.into_iter().max().unwrap_or(0))
}
