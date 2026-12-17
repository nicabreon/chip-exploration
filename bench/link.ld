/* SPDX-License-Identifier: Apache-2.0 */
/* One 64 KiB memory at 0: code, then data, stack at the top. The store
   address 0x10000 (outside it) ends the run. */
MEMORY { ram (rwx) : ORIGIN = 0, LENGTH = 64K }
ENTRY(_start)
SECTIONS {
    .text : { *(.text.start) *(.text .text.*) } > ram
    .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > ram
    .data : { *(.data .data.* .sdata .sdata.*) } > ram
    .bss : { *(.bss .bss.* .sbss .sbss.* COMMON) } > ram
    _stack_top = ORIGIN(ram) + LENGTH(ram);
}
