# Working rules

- **Language:** identifiers, file names and code comments in English;
  document prose in Indonesian with English technical terms; address the
  owner in Indonesian.
- **Numbers:** label every number as measured (and how) or assumed (and from
  where). Numbers from memory say so.
- **Order:** answer the question that could kill the concept first (see the
  stages in `README.md`); do not build features ahead of the gate they wait on.
- **Checks run locally**; their results go in the commit message. No CI.
- **Commits:** commit after each finished step. There is no remote yet; do not
  create one or push anywhere without the owner's word.
- **Licence:** not decided. No SPDX headers until the owner decides.
- **`target/` is never committed.**
- **Separate from AZK silicon:** do not copy files from `~/azk-silicon`; write
  fresh ones here.

## Tools

| Tool | Where |
| --- | --- |
| yosys (yowasp), yosys-abc, iverilog 12 | `~/.local/opt/eda` (shared with AZK silicon) |
| ASAP7 RVT TT Liberty | `~/.local/share/pdk/asap7` |
| Rust (cargo, clippy, rustfmt) | `~/.cargo/bin`; the simulator has no external crates |
| CACTI 7 (commit `1ffd8df`) | `~/.local/src/cacti`, built with `make`; not in the repository (its licence forbids selling it) |
| Vivado 2026.2 | Windows, `C:\AMDDesignTools\2026.2` (stage 4) |

## Commands

| Command | What it does |
| --- | --- |
| `tools/measure-energy.sh` | synthesise the router and the arithmetic units onto ASAP7, simulate the gate-level netlist with random data, and report energy per hop and per operation |
| `tools/measure-sram.sh` | read energy, access time, area and leakage of a cell's local SRAM from CACTI 7 over sizes, read widths, nodes and transistor types |
| `tools/measure-sim.sh` | run the cell simulator over the four workloads and mesh sizes; report hops per operation and the share of energy spent on communication |
| in `sim/`: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --release` | checks before every commit that touches `sim/` |
