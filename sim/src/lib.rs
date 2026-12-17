// SPDX-License-Identifier: Apache-2.0
//! Cell-level simulator of lautan sel.
//!
//! A program is a dataflow graph whose nodes are already placed on the cells
//! of a 2D mesh. Every cycle each cell fires ready nodes on its ALU and each
//! router moves values one hop towards the cells that consume them. The run
//! counts operations and hops, and `energy` turns them into energy with the
//! numbers measured in stage 1 (docs/energi-lompatan.md).

pub mod energy;
pub mod engine;
pub mod graph;
pub mod kernel;
pub mod mesh;
pub mod rng;
pub mod rtl;
pub mod workloads;
