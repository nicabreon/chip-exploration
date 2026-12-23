#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Simulates the generated NaxRiscv with tb/tb_nax_dma.v (about half a minute).
# Run it after tools/rocket-soc.sh with CPU=naxriscv.
# Env: NETLIST (default: the one of $LITEX/rocket-$SOC), CC (a riscv64
# compiler; default Buildroot's), L2=1 (a core with an L2), SLOTS (reads the DMA port
# takes at once, 4, or 8 with nax-dma8.scala). iverilog must be in PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
LITEX=${LITEX:-$HOME/litex}
SOC=${SOC:-nax}
V=$LITEX/src/pythondata-cpu-naxriscv/pythondata_cpu_naxriscv/verilog
B=$LITEX/rocket-$SOC/build/digilent_nexys_video/gateware
NETLIST=${NETLIST:-$V/$(grep -oE 'NaxRiscvLitex_[0-9a-f]+' "$B/digilent_nexys_video.v" | head -1).v}
CC=${CC:-$LITEX/br-rocket/output/host/bin/riscv64-buildroot-linux-musl-gcc}
OUT=target/nax-dma-$(basename "$NETLIST" .v)
mkdir -p "$OUT"
echo "SECTIONS { . = 0; .text : { *(.start) *(.text*) *(.rodata*) } }" >"$OUT/naxdma.ld"
$CC -O2 -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -ffreestanding -nostdlib -static -no-pie \
    -fno-tree-loop-distribute-patterns \
    -Wl,-T,"$OUT/naxdma.ld",--build-id=none -o "$OUT/naxdma.elf" bench/naxdma.c
"${CC%gcc}objcopy" -O binary -j .text "$OUT/naxdma.elf" "$OUT/naxdma.bin"
python3 -I - "$OUT/naxdma.bin" "$OUT/naxdma.hex" <<'EOF'
import struct, sys
d = open(sys.argv[1], "rb").read(); d += b"\0" * (-len(d) % 4)
open(sys.argv[2], "w").write("".join("%08x\n" % w for w in struct.unpack("<%dI" % (len(d) // 4), d)))
EOF
python3 -I tools/nax-sim-init.py "$NETLIST" "$V/Ram_1w_1rs_Generic.v" "$V/Ram_1w_1ra_Generic.v" "$OUT/nax-sim.v"
iverilog -g2012 -DNAX="$(basename "$NETLIST" .v)" ${L2:+-DL2} -DSLOTS="${SLOTS:-4}" -s tb_nax_dma -o "$OUT/tb.vvp" \
    tb/tb_nax_dma.v "$OUT/nax-sim.v"
vvp -n "$OUT/tb.vvp" "+rom=$OUT/naxdma.hex" | grep -v "Not enough words" | tee "$OUT/log.txt"
grep -q '^PASS' "$OUT/log.txt" && ! grep -q '^FAIL' "$OUT/log.txt"
