# SPDX-License-Identifier: Apache-2.0
# Test the walker on the board without the CPU: the PC writes a small hash
# table into DDR3 over JTAGBone, gives the walker its shape and GETs, and
# checks every value; it also measures JTAG speed.
# vivado -mode batch -source jtag-walker-test.tcl (jtagbone.tcl beside it),
# after programming tools/soc_nexys_walker.py's bitstream. The BIOS must have
# trained the DDR3 (about 5 s after programming). Overwrites DDR3 from
# 0x9e000000: do not run it under Linux.
source [file join [file dirname [file normalize [info script]]] jtagbone.tcl]
set fails 0
proc check {name got want} {
    global fails
    if {$got eq $want} { puts "JTAG $name: ok" } else { puts "JTAG $name: FAIL got $got want $want"; incr fails }
}
set s 0x12345678
proc xs {} {
    global s
    set s [expr {($s ^ ($s << 13)) & 0xffffffff}]
    set s [expr {$s ^ ($s >> 17)}]
    set s [expr {($s ^ ($s << 5)) & 0xffffffff}]
    return $s
}
jb_open
set W 0x13000000
set D 0x9e000000
check "scratch register" [format %08x [jb_read 0x12000004 1]] 12345678

# DDR3: random words written and read back, with the speed
set N 4096
set data {}
for {set i 0} {$i < $N} {incr i} { lappend data [xs] }
set t0 [clock milliseconds]
jb_write $D $data
set t1 [clock milliseconds]
set back [jb_read $D $N]
set t2 [clock milliseconds]
check "ddr3 $N words" [expr {$back eq $data}] 1
puts [format "JTAG speed: write %.1f KiB/s, read %.1f KiB/s" \
    [expr {$N * 4 / 1.024 / max(1, $t1 - $t0)}] [expr {$N * 4 / 1.024 / max(1, $t2 - $t1)}]]

# table: B buckets, K nodes of 32 bytes {key, value, next}, load factor 4
set B 32
set K 128
set nodes [expr {$D + 0x10000}]
for {set b 0} {$b < $B} {incr b} { set bucket($b) 0 }
set words {}
for {set k 0} {$k < $K} {incr k} {
    set key($k) [xs]
    set val($k) [xs]
    set b [expr {$key($k) & ($B - 1)}]
    lappend words $key($k) $val($k) $bucket($b) 0 0 0 0 0
    set bucket($b) [expr {$k + 1}]
}
set bw {}
for {set b 0} {$b < $B} {incr b} { lappend bw $bucket($b) }
jb_write $D $bw
jb_write $nodes $words
jb_write $W [list $D $nodes [expr {5 | (0 << 8) | (1 << 12) | (2 << 16)}]]
set p0 [jb_read [expr {$W + 0x28}] 1]
# all keys, then keys that are not in the table (value 0), 16 GETs at a time
set want {}
set got {}
set nq [expr {$K + 32}]
for {set q 0} {$q < $nq} {incr q 16} {
    for {set i $q} {$i < $q + 16} {incr i} {
        if {$i < $K} { set k $key($i); lappend want $val($i) } else { set k [xs]; lappend want 0 }
        jb_write [expr {$W + 0x10}] [list $k [expr {$k & ($B - 1)}]]
    }
    # results may come in any order: file each value under its tag
    for {set i 0} {$i < 16} {incr i} {
        lassign [jb_read [expr {$W + 0x20}] 2] tag v
        set res($tag) $v
    }
}
foreach t [lsort -integer [array names res]] { lappend got $res($t) }
check "walker $nq GETs" [expr {$got eq $want}] 1
puts "JTAG walker nodes compared: [expr {[jb_read [expr {$W + 0x28}] 1] - $p0}]"
lassign [jb_read [expr {$W + 0x40}] 2] iw ic
puts "JTAG meter: walker in flight $iw, CPU in flight $ic"
jb_close
puts [expr {$fails ? "JTAG RESULT FAIL" : "JTAG RESULT PASS"}]
exit $fails
