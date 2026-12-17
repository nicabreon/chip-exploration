// SPDX-License-Identifier: Apache-2.0
// Parse a CSV text of unsigned decimal fields: sum every line, count lines
// and fields, report a checksum. A byte-by-byte state machine: the most
// sequential of the three. The text is built first, from random numbers,
// with the same code on every machine.
#include "common.h"

#define LINES 160
#define FIELDS 4
static char text[LINES * FIELDS * 8 + 1];

// Decimal digits of x into p, most significant first; returns the length.
// Repeated subtraction of powers of ten: no divide on RV32I.
static int utoa(uint32_t x, char *p) {
    static const uint32_t pw[6] = {100000, 10000, 1000, 100, 10, 1};
    int n = 0, started = 0;
    for (int i = 0; i < 6; i++) {
        char d = '0';
        while (x >= pw[i]) {
            x -= pw[i];
            d++;
        }
        if (d != '0' || started || i == 5) {
            p[n++] = d;
            started = 1;
        }
    }
    return n;
}

int main(void) {
    int n = 0;
    for (int l = 0; l < LINES; l++) {
        for (int f = 0; f < FIELDS; f++) {
            uint32_t x = xs() & 0x3ffff;  // 0 .. 262143
            n += utoa(x, text + n);
            text[n++] = (f == FIELDS - 1) ? '\n' : ',';
        }
    }
    text[n] = 0;

    uint32_t c = 0, line_sum = 0, cur = 0, lines = 0, fields = 0;
    for (const char *p = text; *p; p++) {
        char ch = *p;
        if (ch >= '0' && ch <= '9') {
            cur = (cur << 3) + (cur << 1) + (uint32_t)(ch - '0');
        } else if (ch == ',' || ch == '\n') {
            line_sum += cur;
            cur = 0;
            fields++;
            if (ch == '\n') {
                c = rotl(c, 7) ^ line_sum;
                line_sum = 0;
                lines++;
            }
        }
    }
    done(c ^ (lines << 24) ^ (fields << 12));
    return 0;
}
