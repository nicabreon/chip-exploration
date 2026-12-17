# SPDX-License-Identifier: Apache-2.0
# Vivado batch script for tools/fpga-board.sh: builds the bitstream of
# rtl/board/board_top.v for the Nexys Video, and (with "program") loads it
# into the FPGA over JTAG. Loading goes to the FPGA's configuration memory
# only (lost at power-off); the board's flash is not touched.
#
# Arguments: build OUT CLK_DIV [DEFINE] | program BIT
# DEFINE: an extra Verilog define, KERNEL for stage 5 (board_kernel.v).
set mode [lindex $argv 0]
set part xc7a200tsbg484-1

if {$mode eq "build"} {
    set out    [lindex $argv 1]
    set clkdiv [lindex $argv 2]
    set defines [list SYNTHESIS]
    if {[llength $argv] > 3 && [lindex $argv 3] ne ""} {
        lappend defines [lindex $argv 3]
    }
    file mkdir $out
    read_verilog [concat [glob rtl/*.v] [glob board/*.v]]
    read_xdc nexys-video.xdc
    synth_design -top board_top -part $part -include_dirs [pwd] \
        -verilog_define $defines -generic CLK_DIV=$clkdiv
    opt_design
    place_design
    phys_opt_design
    route_design
    report_utilization -file $out/util.txt
    report_utilization -hierarchical -hierarchical_depth 1 -file $out/util-hier.txt
    report_timing_summary -max_paths 5 -file $out/timing.txt
    report_drc -file $out/drc.txt
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
    set whs [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
    puts "BOARD WNS $wns ns, WHS $whs ns"
    if {$wns < 0 || $whs < 0} {
        puts "BOARD timing not met; no bitstream"
        exit 1
    }
    write_bitstream -force $out/board.bit
    puts "BOARD bitstream written"
} elseif {$mode eq "program"} {
    set bit [lindex $argv 1]
    open_hw_manager
    connect_hw_server
    open_hw_target
    set dev [lindex [get_hw_devices xc7a200t*] 0]
    current_hw_device $dev
    refresh_hw_device -update_hw_probes false $dev
    set_property PROGRAM.FILE $bit $dev
    program_hw_devices $dev
    refresh_hw_device $dev
    puts "BOARD programmed: [get_property REGISTER.IR.BIT5_DONE $dev]"
    close_hw_target
    disconnect_hw_server
    close_hw_manager
}
