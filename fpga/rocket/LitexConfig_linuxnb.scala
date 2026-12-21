// SPDX-License-Identifier: Apache-2.0
// Added to src/main/scala/system/Configs.scala of rocket-chip, after LiteX's
// own configurations.
// lautan-sel: the same core with a non-blocking L1 data cache (8 MSHRs),
// so misses can overlap (prefetches, AMAC)
class LitexConfig_linuxnb_1_2 extends Config(
  new WithNonblockingL1(8) ++
  new WithNBigCores(1) ++
  new WithMemoryDataBits(128) ++
  new BaseLitexConfig
)
