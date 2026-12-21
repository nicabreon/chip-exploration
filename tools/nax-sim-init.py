#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copy of a Verilog netlist of SpinalHDL for simulation in which registers and
# memories start at 0, as in the FPGA. Without it the branch predictor's
# tables start as X in iverilog and the core never gets going.
# The values are set 1 ps after the start, so that they count as a change for
# the combinational blocks.
# Usage: nax-sim-init.py IN.v... OUT.v
import re, sys

out = []
for path in sys.argv[1:-1]:
    text = open(path).read()
    for part in re.split(r"(?m)^(?=module )", text):
        clocked = set(re.findall(r"(?m)^\s*(?:end else |else )?(\w+)(?:\[[^=;]*\])* *<= ", part))
        clocked |= set(re.findall(r"\b(\w+)(?:\[[^=;]*\])* <= ", part))
        init, loops = [], []
        for m in re.finditer(r"(?m)^\s*(?:\(\*[^\n]*\*\)\s*)?(?:output\s+)?reg\s+(?:\[[^\]]+\]\s*)?(\w+)\s*(\[[^\]]+\])?\s*(?:/\*[^\n]*\*/)?\s*[;,]", part):
            name, dim = m.groups()
            if name not in clocked:
                continue
            if dim:
                a, b = dim[1:-1].split(":")
                loops.append("for (sim_i = 0; sim_i <= (%s) + (%s); sim_i = sim_i + 1) %s[sim_i] = 0;" % (a, b, name))
            else:
                init.append("%s = 0;" % name)
        if init or loops:
            block = "  integer sim_i;\n  initial begin #0.001;\n    " + "\n    ".join(init + loops) + "\n  end\n"
            i = part.rindex("endmodule")
            part = part[:i] + block + part[i:]
        out.append(part)
open(sys.argv[-1], "w").write("`timescale 1ns/1ps\n" + "".join(out))
