# SPDX-License-Identifier: Apache-2.0
# Vivado batch script for tools/fpga-cell.sh: out-of-context synthesis of
# the RTL cell for the Artix-7 on the Nexys Video (XC7A200T-1SBG484C).
#
#   cell: cell_top at (1, 1), synthesised, placed and routed with a clock
#         of PERIOD ns; utilization and timing (the WNS gives Fmax)
#   mesh: cell_mesh of W x W cells, synthesised only, for utilization
#
# Arguments: rtl directory, output directory, period in ns, mesh width.
set rtl    [lindex $argv 0]
set out    [lindex $argv 1]
set period [lindex $argv 2]
set width  [lindex $argv 3]
set part   xc7a200tsbg484-1
file mkdir $out

proc report {name} {
    global out
    report_utilization -file $out/$name.util.txt
    report_utilization -hierarchical -hierarchical_depth 2 -file $out/$name.util-hier.txt
}

read_verilog [glob $rtl/*.v]
synth_design -top cell_top -part $part -mode out_of_context -generic MY_X=1 -generic MY_Y=1
create_clock -name clk -period $period [get_ports clk]
opt_design
place_design
route_design
report cell
report_timing_summary -max_paths 5 -file $out/cell.timing.txt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set fmax [expr {1000.0 / ($period - $wns)}]
set fp [open $out/cell.summary.txt w]
puts $fp "period_ns $period wns_ns $wns fmax_mhz [format %.1f $fmax]"
close $fp
puts "CELL period $period ns, WNS $wns ns, Fmax [format %.1f $fmax] MHz"
close_design

if {$width > 0} {
    read_verilog [glob $rtl/*.v]
    synth_design -top cell_mesh -part $part -mode out_of_context -generic W=$width -generic H=$width
    report mesh$width
    close_design
}
