#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# each program prints: checksum, cycles, instructions, nanoseconds of the measured region
echo 4 > /proc/sys/vm/nr_hugepages
cd /root/bench
for p in chase hashget hashget-pf hashget-amac hashget-hp hashget-pf-hp hashget-amac-hp hashget-walk hashget-batch; do
  for i in 1 2 3; do
    r=$(./$p)
    c=${r%% *}
    ok=BAD; [ "$c" = "$(cat $p.expect)" ] && ok=ok
    echo "BENCH $p $i $r $ok"
  done
done
echo BENCH-END
