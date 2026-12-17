// SPDX-License-Identifier: Apache-2.0
// Sort 512 random 32-bit integers with quicksort (recursive, Lomuto
// partition, middle pivot), then check the order. Branch-heavy, data-
// dependent comparisons.
#include "common.h"

#define N 512
static int32_t a[N];

static void qs(int lo, int hi) {
    while (lo < hi) {
        int mid = lo + ((hi - lo) >> 1);
        int32_t t = a[mid];
        a[mid] = a[hi];
        a[hi] = t;
        int32_t p = a[hi];
        int i = lo;
        for (int j = lo; j < hi; j++) {
            if (a[j] < p) {
                t = a[i];
                a[i] = a[j];
                a[j] = t;
                i++;
            }
        }
        a[hi] = a[i];
        a[i] = p;
        // recurse into the smaller side, loop on the larger
        if (i - lo < hi - i) {
            qs(lo, i - 1);
            lo = i + 1;
        } else {
            qs(i + 1, hi);
            hi = i - 1;
        }
    }
}

int main(void) {
    for (int i = 0; i < N; i++) a[i] = (int32_t)xs();
    qs(0, N - 1);
    uint32_t c = 0;
    int ok = 1;
    for (int i = 0; i < N; i++) {
        if (i > 0 && a[i - 1] > a[i]) ok = 0;
        c = rotl(c, 5) ^ (uint32_t)a[i];
    }
    done(ok ? c : ~c);
    return 0;
}
