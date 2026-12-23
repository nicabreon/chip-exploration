# SPDX-License-Identifier: Apache-2.0
# Vivado batch script for tools/fpga-kv.sh: synthesis, placement and routing of
# rtl/board/kv_litedram.v (S2) out of context on the Nexys Video's Artix-7, once for
# each configuration OPERATIONS/LINES. Args: PERIOD OUTDIR OPERATIONS/LINES ...
set period [lindex $argv 0]
set out [lindex $argv 1]
set jobs [lrange $argv 2 end]
file mkdir $out
set_param general.maxThreads 8
set n 0
set start [clock seconds]
foreach job $jobs {
    lassign [split $job /] c l
    set cw [expr {int(ceil(log($c) / log(2) - 1e-9))}]
    set lw [expr {int(ceil(log($l) / log(2) - 1e-9))}]
    create_project -in_memory -part xc7a200tsbg484-1
    read_verilog [glob rtl/*.v]
    synth_design -top kv_litedram -part xc7a200tsbg484-1 -mode out_of_context -verilog_define SYNTHESIS \
        -generic C=$c -generic CW=$cw -generic NLW=$lw
    create_clock -period $period -name clk [get_ports clk]
    opt_design
    place_design
    phys_opt_design
    route_design
    report_utilization -hierarchical -hierarchical_depth 2 -file $out/util-$c-$l.txt
    set p [get_timing_paths -setup -max_paths 1 -from [all_registers] -to [all_registers]]
    report_timing -of_objects $p -file $out/path-$c-$l.txt
    set lut [llength [get_cells -hierarchical -filter {REF_NAME =~ LUT* || REF_NAME =~ RAM*}]]
    set ff [llength [get_cells -hierarchical -filter {REF_NAME =~ FD*}]]
    puts "KV $c $l slack [get_property SLACK $p] levels [get_property LOGIC_LEVELS $p] cells $lut ff $ff from [get_property STARTPOINT_PIN $p] to [get_property ENDPOINT_PIN $p]"
    close_project
    incr n
    set t [expr {[clock seconds] - $start}]
    puts "KV progress: $n of [llength $jobs], $t s, about [expr {$t * ([llength $jobs] - $n) / $n}] s left"
}
