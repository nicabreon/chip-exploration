// SPDX-License-Identifier: Apache-2.0
//! Cycle-level run of a placed dataflow graph on a mesh.
//!
//! Timing rules:
//! - Inputs are in their cells at cycle 0 and cost no operation.
//! - Each cycle every cell fires at most `ops_per_cycle` ready nodes, in the
//!   order they became ready.
//! - A node fired in cycle t is ready for a consumer on the same cell in
//!   cycle t + 1.
//! - A value sent to another cell crosses one link per cycle from cycle
//!   t + 1, so a neighbour can fire on it in cycle t + 2.
//! - A directed link moves at most `link_bits` bits per cycle. Narrow values
//!   share a cycle; a 64-bit value takes two.
//! - A value consumed in several cells travels as one XY multicast tree and
//!   crosses each link of the tree once.
//! - Router queues are unbounded; the run reports the deepest one.

use std::collections::{BTreeMap, VecDeque};

use crate::graph::{Class, Graph, NodeId, Op, C64};
use crate::mesh::{Mesh, DIRS};

#[derive(Clone, Copy, Debug)]
pub struct Config {
    pub link_bits: u32,
    pub ops_per_cycle: u32,
    pub max_cycles: u64,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            link_bits: 32,
            ops_per_cycle: 1,
            max_cycles: 100_000_000,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Stats {
    pub cycles: u64,
    pub ops: BTreeMap<Class, u64>,
    /// Link crossings, one per value per link.
    pub value_hops: u64,
    /// Link crossings weighted by the width of the value.
    pub bit_hops: u64,
    /// Deepest queue at a router output, in values.
    pub max_queue: usize,
    /// Most input data any one cell holds at the start, in bits.
    pub max_resident_bits: u64,
    /// Bits of resident data (inputs held by the firing cell itself) read
    /// by operations, one read per use. Values arriving as tokens from
    /// other nodes are not counted here: they belong to the dataflow
    /// trigger, which is not modelled yet.
    pub resident_read_bits: u64,
    /// Cells that hold or compute at least one node.
    pub busy_cells: u64,
    pub links: u64,
    pub link_bits: u32,
}

impl Stats {
    pub fn op_count(&self) -> u64 {
        self.ops.values().sum()
    }

    /// 32-bit flit hops, counting narrow values as fractions of a flit.
    pub fn flit_hops(&self) -> f64 {
        self.bit_hops as f64 / 32.0
    }

    /// 32-bit flit hops per operation.
    pub fn hops_per_op(&self) -> f64 {
        self.flit_hops() / self.op_count() as f64
    }

    /// Fraction of cycles the ALUs of the busy cells fired.
    pub fn alu_busy(&self) -> f64 {
        self.op_count() as f64 / (self.busy_cells * self.cycles) as f64
    }

    /// Fraction of link capacity used, over all links and cycles.
    pub fn link_busy(&self) -> f64 {
        self.bit_hops as f64 / (self.links as f64 * self.link_bits as f64 * self.cycles as f64)
    }
}

pub struct Run {
    pub stats: Stats,
    pub values: Vec<C64>,
}

struct Packet {
    value: NodeId,
    dests: Vec<u32>,
    /// Bits of this value still to cross the current link.
    left: u32,
}

struct Sim<'a> {
    mesh: &'a Mesh,
    g: &'a Graph,
    cfg: Config,
    /// Consumers of each node, sorted by cell (CSR).
    start: Vec<u32>,
    list: Vec<NodeId>,
    pending: Vec<u8>,
    values: Vec<C64>,
    ready: Vec<VecDeque<NodeId>>,
    cell_active: Vec<bool>,
    active_cells: Vec<u32>,
    links: Vec<VecDeque<Packet>>,
    link_active: Vec<bool>,
    active_links: Vec<u32>,
    next_ready: Vec<NodeId>,
    stats: Stats,
    fired: u64,
}

pub fn run(mesh: &Mesh, g: &Graph, cfg: &Config) -> Run {
    let n = g.nodes.len();
    let cells = mesh.cells();
    assert!(
        g.nodes.iter().all(|nd| (nd.cell as usize) < cells),
        "node placed outside the mesh"
    );

    let mut start = vec![0u32; n + 1];
    let mut pending = vec![0u8; n];
    for (id, node) in g.nodes.iter().enumerate() {
        let (ins, k) = node.op.inputs();
        pending[id] = k as u8;
        for &p in &ins[..k] {
            start[p as usize + 1] += 1;
        }
    }
    for i in 0..n {
        start[i + 1] += start[i];
    }
    let mut cursor = start.clone();
    let mut list = vec![0 as NodeId; start[n] as usize];
    for (id, node) in g.nodes.iter().enumerate() {
        let (ins, k) = node.op.inputs();
        for &p in &ins[..k] {
            list[cursor[p as usize] as usize] = id as NodeId;
            cursor[p as usize] += 1;
        }
    }
    for p in 0..n {
        list[start[p] as usize..start[p + 1] as usize]
            .sort_unstable_by_key(|&c| (g.nodes[c as usize].cell, c));
    }

    let mut sim = Sim {
        mesh,
        g,
        cfg: *cfg,
        start,
        list,
        pending,
        values: vec![C64::default(); n],
        ready: vec![VecDeque::new(); cells],
        cell_active: vec![false; cells],
        active_cells: Vec::new(),
        links: (0..cells * 4).map(|_| VecDeque::new()).collect(),
        link_active: vec![false; cells * 4],
        active_links: Vec::new(),
        next_ready: Vec::new(),
        stats: Stats {
            links: mesh.links(),
            link_bits: cfg.link_bits,
            ..Stats::default()
        },
        fired: 0,
    };
    sim.go();
    Run {
        stats: sim.stats,
        values: sim.values,
    }
}

impl Sim<'_> {
    fn go(&mut self) {
        let g = self.g;
        let mut resident = vec![0u64; self.mesh.cells()];
        let mut busy = vec![false; self.mesh.cells()];
        let mut to_fire = 0u64;
        for (id, node) in g.nodes.iter().enumerate() {
            busy[node.cell as usize] = true;
            match node.op {
                Op::Input(v) => {
                    self.values[id] = v;
                    resident[node.cell as usize] += node.bits as u64;
                }
                _ => to_fire += 1,
            }
        }
        self.stats.max_resident_bits = resident.iter().copied().max().unwrap_or(0);
        self.stats.busy_cells = busy.iter().filter(|&&b| b).count() as u64;

        // Cycle 0: the inputs are sent.
        for (id, node) in g.nodes.iter().enumerate() {
            if let Op::Input(_) = node.op {
                if let Some(dests) = self.emit(id as NodeId, node.cell) {
                    self.send(id as NodeId, node.cell, &dests);
                }
            }
        }
        self.flush_ready();

        let mut cycle = 0u64;
        let mut sends: Vec<(NodeId, u32, Vec<u32>)> = Vec::new();
        let mut arrivals: Vec<(u32, Packet)> = Vec::new();
        while !self.active_cells.is_empty() || !self.active_links.is_empty() {
            cycle += 1;
            assert!(
                cycle <= self.cfg.max_cycles,
                "no progress after {cycle} cycles"
            );

            // ALUs.
            for c in std::mem::take(&mut self.active_cells) {
                for _ in 0..self.cfg.ops_per_cycle {
                    let Some(id) = self.ready[c as usize].pop_front() else {
                        break;
                    };
                    if let Some(dests) = self.fire(id) {
                        sends.push((id, c, dests));
                    }
                }
                if self.ready[c as usize].is_empty() {
                    self.cell_active[c as usize] = false;
                } else {
                    self.active_cells.push(c);
                }
            }

            // Links.
            for l in std::mem::take(&mut self.active_links) {
                let q = &mut self.links[l as usize];
                let mut budget = self.cfg.link_bits;
                while budget > 0 {
                    let Some(head) = q.front_mut() else { break };
                    if head.left <= budget {
                        budget -= head.left;
                        let pkt = q.pop_front().unwrap();
                        let bits = g.nodes[pkt.value as usize].bits as u64;
                        self.stats.value_hops += 1;
                        self.stats.bit_hops += bits;
                        let to = self.mesh.neighbour(l / 4, DIRS[(l % 4) as usize]);
                        arrivals.push((to, pkt));
                    } else {
                        head.left -= budget;
                        budget = 0;
                    }
                }
                if q.is_empty() {
                    self.link_active[l as usize] = false;
                } else {
                    self.active_links.push(l);
                }
            }

            // Values that crossed a link this cycle: use or pass on.
            for (at, pkt) in arrivals.drain(..) {
                let (here, out) = self.mesh.split(at, &pkt.dests);
                if here {
                    self.deliver(pkt.value, at);
                }
                self.enqueue(pkt.value, at, out);
            }
            // Values fired this cycle start moving next cycle.
            for (id, at, dests) in sends.drain(..) {
                self.send(id, at, &dests);
            }
            self.flush_ready();
        }

        assert_eq!(
            self.fired,
            to_fire,
            "{} nodes never fired: their inputs never arrived",
            to_fire - self.fired
        );
        self.stats.cycles = cycle;
    }

    fn fire(&mut self, id: NodeId) -> Option<Vec<u32>> {
        let node = self.g.nodes[id as usize];
        let v = |x: NodeId| self.values[x as usize];
        let out = match node.op {
            Op::Input(_) => unreachable!("inputs never fire"),
            Op::Add(a, b) => v(a) + v(b),
            Op::Mul(a, b) => v(a) * v(b),
            Op::Mac(c, a, b) => v(c) + v(a) * v(b),
            Op::ButterflyTop(a, b, w) => v(a) + w * v(b),
            Op::ButterflyBottom(a, b, w) => v(a) - w * v(b),
        };
        self.values[id as usize] = out;
        *self
            .stats
            .ops
            .entry(node.class.expect("operations have a class"))
            .or_default() += 1;
        self.fired += 1;
        let (ins, k) = node.op.inputs();
        for &x in &ins[..k] {
            let src = &self.g.nodes[x as usize];
            if matches!(src.op, Op::Input(_)) && src.cell == node.cell {
                self.stats.resident_read_bits += src.bits as u64;
            }
        }
        self.emit(id, node.cell)
    }

    /// Hands a new value to its consumers on cell `at` and returns the other
    /// cells that need it, if any.
    fn emit(&mut self, p: NodeId, at: u32) -> Option<Vec<u32>> {
        let g = self.g;
        let (s, e) = (
            self.start[p as usize] as usize,
            self.start[p as usize + 1] as usize,
        );
        let mut dests: Vec<u32> = Vec::new();
        for i in s..e {
            let c = self.list[i];
            let cell = g.nodes[c as usize].cell;
            if cell == at {
                self.consume(c);
            } else if dests.last() != Some(&cell) {
                dests.push(cell);
            }
        }
        (!dests.is_empty()).then_some(dests)
    }

    /// A value of `p` arrived at cell `at`: hand it to the consumers there.
    fn deliver(&mut self, p: NodeId, at: u32) {
        let g = self.g;
        let (s, e) = (
            self.start[p as usize] as usize,
            self.start[p as usize + 1] as usize,
        );
        let lo = s + self.list[s..e].partition_point(|&c| g.nodes[c as usize].cell < at);
        let hi = s + self.list[s..e].partition_point(|&c| g.nodes[c as usize].cell <= at);
        assert!(lo < hi, "value delivered to a cell that does not use it");
        for i in lo..hi {
            let c = self.list[i];
            self.consume(c);
        }
    }

    fn consume(&mut self, c: NodeId) {
        self.pending[c as usize] -= 1;
        if self.pending[c as usize] == 0 {
            self.next_ready.push(c);
        }
    }

    fn send(&mut self, p: NodeId, at: u32, dests: &[u32]) {
        let (here, out) = self.mesh.split(at, dests);
        debug_assert!(!here);
        self.enqueue(p, at, out);
    }

    fn enqueue(&mut self, p: NodeId, at: u32, out: [Vec<u32>; 4]) {
        let bits = self.g.nodes[p as usize].bits;
        for (i, dests) in out.into_iter().enumerate() {
            if dests.is_empty() {
                continue;
            }
            let l = at * 4 + i as u32;
            let q = &mut self.links[l as usize];
            q.push_back(Packet {
                value: p,
                dests,
                left: bits,
            });
            self.stats.max_queue = self.stats.max_queue.max(q.len());
            if !self.link_active[l as usize] {
                self.link_active[l as usize] = true;
                self.active_links.push(l);
            }
        }
    }

    fn flush_ready(&mut self) {
        for id in std::mem::take(&mut self.next_ready) {
            let c = self.g.nodes[id as usize].cell;
            self.ready[c as usize].push_back(id);
            if !self.cell_active[c as usize] {
                self.cell_active[c as usize] = true;
                self.active_cells.push(c);
            }
        }
    }
}
