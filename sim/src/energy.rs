// SPDX-License-Identifier: Apache-2.0
//! Energy from operation, hop and memory-read counts.
//!
//! Operations and hops use the stage 1 numbers (docs/energi-lompatan.md:
//! ASAP7 RVT TT, 0.7 V, random data, 10000 cycles). Local SRAM reads use
//! CACTI 7 at 22 nm scaled to 7 nm (docs/energi-sram.md).

use crate::engine::Stats;
use crate::graph::Class;

/// Router logic per hop of one 36-bit flit (32 data bits), fJ. Measured.
pub const ROUTER_FJ: f64 = 205.29;

/// Wire to the neighbour per um, per flit hop, fJ. The bit activity is
/// measured; the 0.2 fF/um behind it is assumed.
pub const WIRE_FJ_PER_UM: f64 = 0.882;

/// Local SRAM read per bit at 22 nm, fJ: CACTI 7, 16 KiB, 128-bit reads,
/// itrs-lstp bit cells, itrs-lop periphery, 1542.36 fJ per read. Modelled.
pub const SRAM_FJ_PER_BIT_22NM: f64 = 1542.36 / 128.0;

/// Factor from 22 nm (CACTI, 0.8 V) to 7 nm (ASAP7, 0.7 V) for SRAM read
/// energy. Assumed: (0.7/0.8)^2 for the voltage times 0.45 for the
/// capacitance; plausible range 0.25 to 0.5.
pub const SRAM_SCALE: f64 = 0.35;

/// Energy of one operation, fJ.
pub fn op_fj(c: Class) -> f64 {
    match c {
        // Measured.
        Class::Add32 => 255.92,
        Class::Mac8 => 220.90,
        Class::Mac32 => 937.12,
        // Derived, not measured. A radix-2 butterfly is one complex multiply
        // (4 multiplies, 2 adds) and two complex adds (4 adds); half of it is
        // 2 multiplies and 3 adds, counted as 2 mac32 + 1 add32.
        Class::HalfButterfly => 2.0 * 937.12 + 255.92,
    }
}

/// Energy of one flit hop over a wire of `wire_um`, fJ.
pub fn hop_fj(wire_um: f64) -> f64 {
    ROUTER_FJ + WIRE_FJ_PER_UM * wire_um
}

/// One flit crossing one cell pitch on an express lane, fJ: the wire only,
/// with no router in the cells passed over. Assumed, not measured: it leaves
/// out the repeaters and the routers at the two ends of the lane.
pub fn express_fj(wire_um: f64) -> f64 {
    WIRE_FJ_PER_UM * wire_um
}

#[derive(Clone, Copy, Debug)]
pub struct Model {
    /// Wire length of one hop, um.
    pub wire_um: f64,
    /// 22 nm to 7 nm factor for SRAM reads.
    pub sram_scale: f64,
}

impl Default for Model {
    fn default() -> Self {
        Model {
            wire_um: 100.0,
            sram_scale: SRAM_SCALE,
        }
    }
}

impl Model {
    pub fn sram_fj_per_bit(&self) -> f64 {
        SRAM_FJ_PER_BIT_22NM * self.sram_scale
    }
}

pub struct Energy {
    pub ops_fj: f64,
    pub comm_fj: f64,
    pub sram_fj: f64,
}

impl Energy {
    /// Values narrower than 32 bits are assumed to share flits perfectly, so
    /// a hop costs in proportion to the bits it carries; likewise a narrow
    /// SRAM read is assumed to share a 128-bit read with its neighbours.
    pub fn of(stats: &Stats, m: &Model) -> Self {
        let ops_fj = stats.ops.iter().map(|(&c, &n)| op_fj(c) * n as f64).sum();
        let comm_fj = stats.flit_hops() * hop_fj(m.wire_um);
        let sram_fj = stats.resident_read_bits as f64 * m.sram_fj_per_bit();
        Energy {
            ops_fj,
            comm_fj,
            sram_fj,
        }
    }

    pub fn total(&self) -> f64 {
        self.ops_fj + self.comm_fj + self.sram_fj
    }

    /// Share of the energy spent moving values between cells.
    pub fn comm_share(&self) -> f64 {
        self.comm_fj / self.total()
    }

    /// Share of the energy spent reading the cells' own memory.
    pub fn sram_share(&self) -> f64 {
        self.sram_fj / self.total()
    }
}
