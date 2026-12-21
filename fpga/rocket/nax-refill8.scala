// SPDX-License-Identifier: Apache-2.0
// Added to LiteX's gen.scala (--scala-file gen.scala --scala-file this): a data
// cache that waits for 8 lines at once, as Rocket's 8 MSHRs in our linuxnb
// variant. NaxRiscv's default is 2.
plugins.foreach {
  case p : DataCachePlugin => p.refillCount = 8
  case _ =>
}
