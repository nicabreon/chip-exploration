# SPDX-License-Identifier: Apache-2.0
# Play the JTAG scans of jtag-load.py: NAME.scan in, NAME.tdo out.
# vivado -mode batch -source jtag-load.tcl -tclargs NAME (jtagbone.tcl beside it)
source [file join [file dirname [file normalize [info script]]] jtagbone.tcl]
set name [lindex $argv 0]
jb_open
set in [open $name.scan r]
set out [open $name.tdo w]
set total [file size $name.scan]
set t0 [clock milliseconds]
set next 10
while {[gets $in line] >= 0} {
    lassign $line n hex
    puts $out "$n [string trim [scan_dr_hw_jtag $n -tdi $hex]]"
    set pct [expr {[tell $in] * 100 / $total}]
    if {$pct >= $next} {
        set dt [expr {([clock milliseconds] - $t0) / 1000.0}]
        puts [format "LOAD %3d%% %.0f s, about %.0f s left" $pct $dt [expr {$dt * (100 - $pct) / $pct}]]
        flush stdout
        set next [expr {$pct / 10 * 10 + 10}]
    }
}
close $in
close $out
jb_close
puts "LOAD done"
exit
