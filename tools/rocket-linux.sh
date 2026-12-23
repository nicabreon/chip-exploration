#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Linux 6.12 for the Rocket + walker SoC (docs/walker-board.md), with the
# benchmarks of docs/structured-memory.md in /root/bench: Buildroot (musl,
# initramfs, OpenSBI) from the configuration in fpga/rocket/. The images go to
# the staging folder %TEMP%/litex-rocket/images, compared with the build.
# images-nax/ is the same for the SoC with NaxRiscv: the same kernel and
# programs, only OpenSBI with fpga/rocket/naxriscv.dts in it differs.
# images-nax2/ is that for two cores and an L2 (nax2.dts).
# NAX_ONLY=1: only OpenSBI for images-nax*/, from an earlier full run.
# Env: LITEX (default ~/litex, holds buildroot/), BR (default
# $LITEX/br-rocket: Buildroot's output), PROGS, STAGE.
# A first build takes long (cross compiler and kernel), a rebuild a minute or
# two.
set -euo pipefail
cd "$(dirname "$0")/.."
LITEX=${LITEX:-$HOME/litex}
BR=${BR:-$LITEX/br-rocket}
export BR
WIN_TEMP=$(wslpath "$(cmd.exe /c 'echo %TEMP%' 2>/dev/null | tr -d '\r')")
STAGE=${STAGE:-$WIN_TEMP/litex-rocket}
# Buildroot refuses a PATH with blanks, which WSL takes over from Windows
export PATH=/usr/local/bin:/usr/bin:/bin
unset LD_LIBRARY_PATH PERL_MM_OPT
PROGS=${PROGS:-chase hashget hashget-pf hashget-amac hashget-hp hashget-pf-hp hashget-amac-hp hashget-walk hashget-batch pmudiag mlp walkdiag batchdiag jitter cleandiag walkstress sweep walkfloor}
export PROGS
step() { echo "[rocket-linux $(date +%H:%M:%S)] $*"; }
br() { make -C "$LITEX/buildroot" O="$BR/output" "$@"; }

nax() {   # device tree, folder
    dtc -q -I dts -O dtb -o "$BR/$1.dtb" fpga/rocket/$1.dts
    make -C "$(ls -d "$BR"/output/build/opensbi-*/)" O="$BR/opensbi-$2" PLATFORM=generic PLATFORM_RISCV_XLEN=64 \
        CROSS_COMPILE="$BR/output/host/bin/riscv64-buildroot-linux-musl-" FW_FDT_PATH="$BR/$1.dtb" \
        FW_PIC=y -j8 >"$BR/opensbi-$2.log" 2>&1 || { tail -20 "$BR/opensbi-$2.log"; exit 1; }
    mkdir -p "$STAGE/images-$2"
    cp "$BR/opensbi-$2/platform/generic/firmware/fw_jump.bin" "$BR/output/images/Image" fpga/rocket/boot.json "$STAGE/images-$2/"
    cmp "$BR/output/images/Image" "$STAGE/images-$2/Image"
    ls -la --time-style=+%H:%M "$STAGE/images-$2"
}
[ -z "${NAX_ONLY:-}" ] || { step "OpenSBI for NaxRiscv"; nax naxriscv nax; nax nax2 nax2; exit 0; }

step "1/4 configuration"
mkdir -p "$BR/overlay/root/bench"
cp fpga/rocket/linux-litex.fragment fpga/rocket/rocket.dts "$BR/"
sed "s#@BR@#$BR#g" fpga/rocket/rocket_defconfig >"$BR/rocket_defconfig"
dtc -q -I dts -O dtb -o "$BR/rocket.dtb" "$BR/rocket.dts"
printf '#!/bin/sh\n# no modules: a shorter upload\nrm -rf "$1/lib/modules"\n' >"$BR/post-build.sh"
chmod +x "$BR/post-build.sh"
br BR2_DEFCONFIG="$BR/rocket_defconfig" defconfig >/dev/null
step "2/4 programs"
[ -x "$BR/output/host/bin/riscv64-buildroot-linux-musl-gcc" ] || br toolchain >"$BR/toolchain.log" 2>&1
tools/build-bench-linux.sh
for p in $PROGS; do cp "target/bench-linux/$p" "$BR/overlay/root/bench/"; done
cp target/bench-linux/*.expect fpga/rocket/run.sh "$BR/overlay/root/bench/"
chmod +x "$BR/overlay/root/bench/run.sh"
step "3/4 root file system, kernel, OpenSBI (log: $BR/build.log)"
br >"$BR/build.log" 2>&1 || { tail -20 "$BR/build.log"; exit 1; }
step "4/4 stage"
mkdir -p "$STAGE/images"
for f in Image fw_jump.bin; do
    cp "$BR/output/images/$f" "$STAGE/images/"
    cmp "$BR/output/images/$f" "$STAGE/images/$f"
done
cp fpga/rocket/boot.json "$STAGE/images/"
ls -la --time-style=+%H:%M "$STAGE/images"
nax naxriscv nax
nax nax2 nax2
step "done"
