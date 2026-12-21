# SPDX-License-Identifier: Apache-2.0
# Read and write the bus of a LiteX SoC from the PC over the programming
# cable (LiteX JTAGBone on USER1), with Vivado's raw JTAG scans; no openocd.
# Source it in Vivado batch mode, then:
#   jb_open            opens the cable; fails unless one device answers
#   jb_write ADDR WORDS   writes a list of 32-bit numbers from byte address ADDR
#   jb_read ADDR N        returns N 32-bit numbers
#   jb_close
# On the wire (litex/soc/cores/jtag.py, uart.py): frames of 11 bits, LSB
# first {ready, 8 data bits, valid, padding} each way; a command is
# {1 write | 2 read, word count, word address (4 bytes, MSB first)}, then the
# data, MSB first. Bursts hold at most 255 words; addresses count up.

set jb_burst 255   ;# words in a command, at most 255
set jb_batch 16    ;# write commands in one scan

proc jb_open {} {
    open_hw_manager -quiet
    connect_hw_server -quiet
    open_hw_target -quiet -jtag_mode on
    run_state_hw_jtag RESET
    run_state_hw_jtag IDLE
    # IDCODE of the XC7A200T: 0x?3636093
    scan_ir_hw_jtag 6 -tdi 09
    set id [scan_dr_hw_jtag 32 -tdi 00000000]
    if {![string match -nocase "?3636093" $id]} { error "IDCODE $id, expected ?3636093" }
    scan_ir_hw_jtag 6 -tdi 02
    jb_scan {} 260
}

proc jb_close {} {
    run_state_hw_jtag RESET
    close_hw_target -quiet
    disconnect_hw_server -quiet
}

# frames of the 256 byte values, as bits in the order they are sent
for {set b 0} {$b < 256} {incr b} {
    binary scan [binary format c $b] b8 d
    set jb_frame($b) 1${d}10
}

# send the bytes of the list, then IDLE empty frames (more, to make whole hex
# digits: Vivado wants exactly as many as the bits); return the bytes received
proc jb_scan {bytes idle} {
    global jb_frame
    set l {}
    foreach b $bytes { lappend l $jb_frame($b) }
    while {([llength $bytes] + $idle) % 4} {incr idle}
    set bits [join $l ""][string repeat 10000000000 $idle]
    set n [string length $bits]
    binary scan [string reverse [binary format b* $bits]] H* hex
    set hex [string range $hex end-[expr {$n / 4 - 1}] end]
    set tdo [string trim [scan_dr_hw_jtag $n -tdi $hex]]
    # to whole bytes; leading zeros may be missing
    set nh [expr {2 * (($n + 7) / 8)}]
    set tdo [string repeat 0 [expr {$nh - [string length $tdo]}]]$tdo
    binary scan [string reverse [binary format H* $tdo]] b* got
    # the frames with the valid bit: keep their 8 data bits, convert at once
    set keep {}
    foreach f [regexp -all -inline {.{11}} $got] {
        if {[string index $f 9]} { lappend keep [string range $f 1 8] }
    }
    binary scan [binary format b* [join $keep ""]] cu* out
    if {![info exists out]} { return {} }
    return $out
}

proc jb_head {cmd n addr} {
    set a [expr {$addr >> 2}]
    return [list $cmd $n [expr {($a >> 24) & 255}] [expr {($a >> 16) & 255}] \
        [expr {($a >> 8) & 255}] [expr {$a & 255}]]
}

proc jb_write {addr words} {
    global jb_burst jb_batch
    set m {}
    set k 0
    set n [llength $words]
    for {set i 0} {$i < $n} {incr i $jb_burst} {
        set part [lrange $words $i [expr {$i + $jb_burst - 1}]]
        binary scan [binary format I* $part] cu* b
        lappend m {*}[jb_head 1 [llength $part] [expr {$addr + 4 * $i}]] {*}$b
        if {[incr k] == $jb_batch} { jb_scan $m 4; set m {}; set k 0 }
    }
    if {$k} { jb_scan $m 4 }
}

proc jb_read {addr n} {
    global jb_burst
    set out {}
    for {set i 0} {$i < $n} {incr i $jb_burst} {
        set k [expr {min($jb_burst, $n - $i)}]
        set got [jb_scan [jb_head 2 $k [expr {$addr + 4 * $i}]] [expr {4 * $k + 32}]]
        for {set t 0} {[llength $got] < 4 * $k && $t < 20} {incr t} {
            set got [concat $got [jb_scan {} 32]]
        }
        if {[llength $got] != 4 * $k} {
            error [format "read at 0x%08x: %d bytes, expected %d" [expr {$addr + 4 * $i}] [llength $got] [expr {4 * $k}]]
        }
        binary scan [binary format c* $got] Iu* w
        lappend out {*}$w
    }
    return $out
}
