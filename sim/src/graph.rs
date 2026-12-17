// SPDX-License-Identifier: Apache-2.0
//! Dataflow graphs whose nodes are placed on cells.

use std::ops::{Add, Mul, Sub};

/// The value a node produces. Real workloads leave `im` at zero.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct C64 {
    pub re: f64,
    pub im: f64,
}

impl C64 {
    pub fn new(re: f64, im: f64) -> Self {
        C64 { re, im }
    }

    pub fn real(re: f64) -> Self {
        C64 { re, im: 0.0 }
    }

    pub fn abs(self) -> f64 {
        self.re.hypot(self.im)
    }
}

impl Add for C64 {
    type Output = C64;
    fn add(self, o: C64) -> C64 {
        C64::new(self.re + o.re, self.im + o.im)
    }
}

impl Sub for C64 {
    type Output = C64;
    fn sub(self, o: C64) -> C64 {
        C64::new(self.re - o.re, self.im - o.im)
    }
}

impl Mul for C64 {
    type Output = C64;
    fn mul(self, o: C64) -> C64 {
        C64::new(
            self.re * o.re - self.im * o.im,
            self.re * o.im + self.im * o.re,
        )
    }
}

/// Energy class of an operation; `energy::op_fj` gives its cost.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Class {
    Add32,
    Mac8,
    Mac32,
    HalfButterfly,
}

pub type NodeId = u32;

#[derive(Clone, Copy, Debug)]
pub enum Op {
    /// A value already in the cell's memory when the run starts.
    Input(C64),
    Add(NodeId, NodeId),
    Mul(NodeId, NodeId),
    /// `acc + a * b`
    Mac(NodeId, NodeId, NodeId),
    /// `a + w * b`: one output of a radix-2 butterfly with twiddle `w`.
    ButterflyTop(NodeId, NodeId, C64),
    /// `a - w * b`: the other output.
    ButterflyBottom(NodeId, NodeId, C64),
}

impl Op {
    /// The nodes this one consumes, and how many there are.
    pub fn inputs(&self) -> ([NodeId; 3], usize) {
        match *self {
            Op::Input(_) => ([0; 3], 0),
            Op::Add(a, b)
            | Op::Mul(a, b)
            | Op::ButterflyTop(a, b, _)
            | Op::ButterflyBottom(a, b, _) => ([a, b, 0], 2),
            Op::Mac(c, a, b) => ([c, a, b], 3),
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Node {
    /// The cell that holds or computes the value.
    pub cell: u32,
    pub op: Op,
    /// `None` for inputs, which cost no operation.
    pub class: Option<Class>,
    /// Width of the value when it travels between cells.
    pub bits: u32,
}

#[derive(Default)]
pub struct Graph {
    pub nodes: Vec<Node>,
}

impl Graph {
    pub fn input(&mut self, cell: u32, value: C64, bits: u32) -> NodeId {
        self.push(Node {
            cell,
            op: Op::Input(value),
            class: None,
            bits,
        })
    }

    pub fn op(&mut self, cell: u32, op: Op, class: Class, bits: u32) -> NodeId {
        let (ins, k) = op.inputs();
        assert!(k > 0, "use input() for values without inputs");
        assert!(
            ins[..k].iter().all(|&i| (i as usize) < self.nodes.len()),
            "a node may only consume nodes created before it"
        );
        self.push(Node {
            cell,
            op,
            class: Some(class),
            bits,
        })
    }

    fn push(&mut self, n: Node) -> NodeId {
        let id = NodeId::try_from(self.nodes.len()).expect("graph too large");
        self.nodes.push(n);
        id
    }
}
