// SPDX-License-Identifier: Apache-2.0
//! The four kinds of work named in the concept document: per element,
//! reduction, matrix (an AI layer), and data that must cross far (FFT).
//! Each builder places its graph on a mesh and records the expected value of
//! every output, computed separately from the graph.

pub mod axpy;
pub mod fft;
pub mod layer;
pub mod reduce;

use crate::graph::{Graph, NodeId, C64};

pub struct Workload {
    pub name: &'static str,
    /// Problem size, for reports.
    pub size: String,
    pub graph: Graph,
    pub expect: Vec<(NodeId, C64)>,
    /// Allowed error, relative to the larger of 1 and the expected value.
    pub tol: f64,
}

impl Workload {
    pub fn check(&self, values: &[C64]) -> Result<(), String> {
        for &(id, want) in &self.expect {
            let got = values[id as usize];
            if (got - want).abs() > self.tol * want.abs().max(1.0) {
                return Err(format!(
                    "{} ({}): node {id} is {got:?}, expected {want:?}",
                    self.name, self.size
                ));
            }
        }
        Ok(())
    }
}
