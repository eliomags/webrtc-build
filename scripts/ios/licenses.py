#!/usr/bin/env vpython3
"""Writes one LICENSE.md for an xcframework whose slices need different GN targets.

WebRTC's own tools_webrtc/libs/generate_licenses.py takes one list of build directories
and one list of GN targets, and asks GN about every target in every directory. The iOS,
simulator and Mac Catalyst builds have //sdk:framework_objc; the macOS builds have
//sdk:mac_framework_objc instead, so one call cannot cover all slices. This wrapper uses
the same LicenseBuilder from the WebRTC checkout, unchanged, and only skips the
directory/target pairs that were not built, so the result is one deduplicated licence
file for every library in the zip.

Run from the WebRTC src directory (vpython3 from depot_tools on PATH):
  licenses.py <output_dir> <build_dir>=<gn_target> [<build_dir>=<gn_target> ...]
"""

import logging
import os
import sys

sys.path.insert(0, os.path.join(os.getcwd(), 'tools_webrtc', 'libs'))
import generate_licenses  # noqa: E402  (from the WebRTC checkout)


class PerDirectoryTargets(generate_licenses.LicenseBuilder):

    def __init__(self, pairs):
        super().__init__(sorted({d for d, _ in pairs}),
                         sorted({t for _, t in pairs}))
        self._pairs = set(pairs)

    def _get_third_party_libraries(self, buildfile_dir, target):
        if (buildfile_dir, target) not in self._pairs:
            return set()
        return super()._get_third_party_libraries(buildfile_dir, target)


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    output_dir = sys.argv[1]
    pairs = []
    for arg in sys.argv[2:]:
        build_dir, sep, target = arg.partition('=')
        if not sep or not build_dir or not target:
            sys.exit('expected <build_dir>=<gn_target>, got %r' % arg)
        if not os.path.isdir(build_dir):
            sys.exit('build directory not found: %s' % build_dir)
        pairs.append((build_dir, target))
    logging.basicConfig(level=logging.INFO)
    PerDirectoryTargets(pairs).generate_license_text(output_dir)
    return 0


if __name__ == '__main__':
    sys.exit(main())
