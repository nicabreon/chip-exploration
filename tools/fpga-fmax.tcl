# SPDX-License-Identifier: Apache-2.0
# Vivado batch script for tools/fpga-fmax.sh: synthesis, placement and
# routing of rtl/board/mem_sys_fmax.v out of context on the Nexys Video's
# Artix-7, with a clock of PERIOD ns; reports utilisation and timing.
# Args: PERIOD OUTDIR
set period [lindex $argv 0]
set out [lindex $argv 1]
set part xc7a200tsbg484-1
file mkdir $out
read_verilog [glob rtl/*.v]
synth_design -top mem_sys_fmax -part $part -mode out_of_context -verilog_define SYNTHESIS
create_clock -period $period -name clk [get_ports clk]
opt_design
place_design
phys_opt_design
route_design
report_utilization -file $out/util.txt
report_utilization -hierarchical -hierarchical_depth 1 -file $out/util-hier.txt
report_timing_summary -max_paths 5 -file $out/timing.txt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
puts "FMAX period $period wns $wns"
# worst path inside each block, and between blocks
proc seq {b} { get_cells -hierarchical -filter "NAME =~ $b/* && IS_SEQUENTIAL" }
foreach {name from to} {core core core dcache dc dc walker wk wk walker-to-dcache wk dc dcache-to-walker dc wk core-to-dcache core dc dcache-to-core dc core} {
    set p [get_timing_paths -setup -max_paths 1 -from [seq $from] -to [seq $to]]
    if {[llength $p]} {
        puts "FMAX block $name slack [get_property SLACK $p] levels [get_property LOGIC_LEVELS $p]"
        report_timing -of_objects $p -file $out/path-$name.txt
    }
}
