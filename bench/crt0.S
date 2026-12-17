// SPDX-License-Identifier: Apache-2.0
// Start-up for the RV32 reference core: stack at the top of the 64 KiB
// memory, then main. .bss needs no clearing: the testbench's memory starts
// at zero.
    .section .text.start
    .globl _start
_start:
    la   sp, _stack_top
    call main
1:  j    1b
