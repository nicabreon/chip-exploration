// SPDX-License-Identifier: Apache-2.0
// Added to LiteX's gen.scala (--scala-file): NaxRiscv's coherent DMA port takes 8
// reads and 8 writes at once in place of 4. Needs fpga/rocket/nax.patch.
System.setProperty("nax.dma.slots", "8")
