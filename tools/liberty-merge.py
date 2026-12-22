#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Merge Liberty files into one library: liberty-merge.py OUT.lib IN.lib...

The header and settings come from the first file; every template and cell is
taken once. For tools that map with one library file only (abc keeps the last
one it reads; ASAP7 comes as one file per cell family).
"""
import re
import sys


def groups(t):
    """The header of a library and its top-level groups and statements."""
    i = t.index("{", t.index("library")) + 1
    items, start, depth, quoted = [], i, 0, False
    for j in range(i, len(t)):
        c = t[j]
        if c == '"':
            quoted = not quoted
        elif quoted:
            continue
        elif c == "{":
            depth += 1
        elif c == "}":
            if depth == 0:
                break
            depth -= 1
            if depth == 0:
                items.append(t[start:j + 1])
                start = j + 1
        elif c == ";" and depth == 0:
            items.append(t[start:j + 1])
            start = j + 1
    return t[:i], items


out, files = sys.argv[1], sys.argv[2:]
res, seen, cells = [], set(), 0
for k, f in enumerate(files):
    with open(f) as h:
        head, items = groups(re.sub(r"/\*.*?\*/", "", h.read(), flags=re.S))
    if k == 0:
        res.append(head)
    for it in items:
        m = re.match(r"(\w+)\s*\(([^)]*)\)\s*\{", it.strip())
        if m:
            key = (m.group(1), m.group(2).strip())
            if key in seen:
                continue
            seen.add(key)
            cells += m.group(1) == "cell"
            res.append(it)
        elif k == 0:
            res.append(it)
with open(out, "w") as h:
    h.write("".join(res) + "\n}\n")
print(f"{cells} cells from {len(files)} files")
