#!/usr/bin/env python3
"""Joins two LICENSE.md files written by WebRTC's tools_webrtc/libs/generate_licenses.py.

The xcframework's slices need two runs of WebRTC's licence tool: the iOS device, simulator
and Mac Catalyst builds have the GN target //sdk:framework_objc, the macOS builds have
//sdk:mac_framework_objc instead. The tool writes, for each component,

    # <name>
    ```
    <licence texts>
    ```

with webrtc first and the other components sorted by name. This script reads both files,
checks that a component listed in both has the same text in both, and writes one file in
the same format and order. If the second file adds no component, the first file is written
unchanged.

Usage: merge-licenses.py <first LICENSE.md> <second LICENSE.md> <output>
"""

import re
import sys

SECTION = re.compile(r'# (\S+)\n```\n.*?```\n\n(?=# \S+\n```\n|\Z)', re.S)


def parse(path):
    with open(path, encoding='utf-8') as f:
        text = f.read()
    sections = {}
    pos = 0
    while pos < len(text):
        m = SECTION.match(text, pos)
        if not m:
            sys.exit('%s: unexpected content at offset %d' % (path, pos))
        name = m.group(1)
        if name in sections:
            sys.exit('%s: component %s listed twice' % (path, name))
        sections[name] = m.group(0)
        pos = m.end()
    if not sections:
        sys.exit('%s: no components' % path)
    return text, sections


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    first_text, first = parse(sys.argv[1])
    _, second = parse(sys.argv[2])
    for name in first.keys() & second.keys():
        if first[name] != second[name]:
            sys.exit('component %s has different licence text in the two files' % name)
    extra = sorted(second.keys() - first.keys())
    if extra:
        merged = dict(first)
        merged.update((name, second[name]) for name in extra)
        names = sorted(n for n in merged if n != 'webrtc')
        if 'webrtc' in merged:
            names.insert(0, 'webrtc')
        out = ''.join(merged[n] for n in names)
    else:
        out = first_text
    with open(sys.argv[3], 'w', encoding='utf-8') as f:
        f.write(out)
    print('components (%d): %s' % (len(first) + len(extra),
                                    ', '.join(list(first) + extra)))
    print('only in the second file: %s' % (', '.join(extra) or 'none'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
