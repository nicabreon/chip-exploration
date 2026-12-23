#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Downloads Valkey 9.2.2 (BSD 3-clause; stays outside this repository) into $VALKEY,
# default ~/downloads/valkey-9.2.2, and builds it twice: unchanged, and with the counters
# of tools/valkey-instrument.py in timed/. Also builds the load generator and the sampler.
# Under a minute on 16 cores. Then: tools/valkey-share.py, tools/valkey-sample.py.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
dir=${VALKEY:-$HOME/downloads/valkey-9.2.2}
sum=3f9c5968701a17f16497f77396e2d1ea658c65533a455a0584d7d93fb6c072c8
opt=(BUILD_TLS=no MALLOC=jemalloc OPTIMIZATION=-O3)
mkdir -p "$dir" "$here/target/valkey"
cd "$dir"
[ -e valkey.tar.gz ] || curl -sSL --fail -o valkey.tar.gz https://github.com/valkey-io/valkey/archive/refs/tags/9.2.2.tar.gz
echo "$sum  valkey.tar.gz" | sha256sum -c -
for d in valkey-9.2.2 timed; do
    [ -x $d/src/valkey-server ] && { echo "$d: already built"; continue; }
    [ ! -e $d ] || { echo "$dir/$d exists but is not built; look at it and remove it" >&2; exit 1; }
    mkdir $d && tar xzf valkey.tar.gz -C $d --strip-components=1
    [ $d = timed ] && python3 "$here/tools/valkey-instrument.py" timed/src
    make -C $d -j"$(nproc)" "${opt[@]}" > $d.log 2>&1 || { grep -m5 error $d.log; exit 1; }
    echo "$d: built"
done
gcc -O2 -Wall -Wextra -o "$here/target/valkey/valkeyload" "$here/bench/valkeyload.c" -lm -lpthread
gcc -O2 -Wall -Wextra -o "$here/target/valkey/sample-ip" "$here/tools/sample-ip.c"
