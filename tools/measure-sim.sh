#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Hops per operation for the four workloads of stage 2
# (docs/cell-simulation.md). Runs the cell simulator over mesh sizes; every
# result is checked against its reference and every hop count against its
# formula, so a wrong number stops the run.
#
# WIRE_UM sets the wire length of one hop (default 100 um).
set -euo pipefail
cd "$(dirname "$0")/../sim"
cargo run --offline --release --quiet -- sweep
