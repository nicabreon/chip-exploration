//! Energy from operation and hop counts, with the stage 1 numbers
//! (docs/energi-lompatan.md: ASAP7 RVT TT, 0.7 V, random data, 10000 cycles).

use crate::engine::Stats;
use crate::graph::Class;

/// Router logic per hop of one 36-bit flit (32 data bits), fJ. Measured.
pub const ROUTER_FJ: f64 = 205.29;

/// Wire to the neighbour per um, per flit hop, fJ. The bit activity is
/// measured; the 0.2 fF/um behind it is assumed.
pub const WIRE_FJ_PER_UM: f64 = 0.882;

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

pub struct Energy {
    pub ops_fj: f64,
    pub comm_fj: f64,
}

impl Energy {
    /// Values narrower than 32 bits are assumed to share flits perfectly,
    /// so a hop costs in proportion to the bits it carries.
    pub fn of(stats: &Stats, wire_um: f64) -> Self {
        let ops_fj = stats.ops.iter().map(|(&c, &n)| op_fj(c) * n as f64).sum();
        let comm_fj = stats.flit_hops() * hop_fj(wire_um);
        Energy { ops_fj, comm_fj }
    }

    /// Share of the energy spent moving values.
    pub fn comm_share(&self) -> f64 {
        self.comm_fj / (self.ops_fj + self.comm_fj)
    }
}
