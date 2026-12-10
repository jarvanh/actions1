#!/usr/bin/env python3
# 2026-12-02: OmniRoute usage_evidence SSE leak hot patch, vendored from the
# 3.8.54 local hotfix image (patch/Dockerfile). Upstream fix in 3.8.55
# (cheaper-inference/OmniRoute#20728, PR #20396 / #20508).
"""Keep usage_evidence.source/method out of the OmniRoute SSE content buffer.

Usage: patch_omniroute_usage_evidence.py <infile> <outfile>
Prints an error and skips (no output file, exit 0) if the expected minified
shape is absent or ambiguous: an upstream refactor must not abort startup;
the caller logs the skip and keeps serving.
"""
import sys

ANCHOR = '"service_tier","usage","prompt_tokens"'
PATCHED = '"service_tier","usage","usage_evidence","source","method","prompt_tokens"'


def fail(msg):
    print('  ERROR: ' + msg + ' - skipping patch', file=sys.stderr)
    return False


def patch(src, dst):
    s = open(src, encoding='utf-8').read()
    if PATCHED in s:
        print('  already patched - skipping')
        return False
    n = s.count(ANCHOR)
    if n != 1:
        return fail('usage_evidence anchor count=%d (expected 1)' % n)
    out = s.replace(ANCHOR, PATCHED)
    open(dst, 'w', encoding='utf-8').write(out)
    print('  patched %s -> %s (+%d bytes)' % (src, dst, len(out) - len(s)))
    return True


if len(sys.argv) != 3:
    raise SystemExit(__doc__)
patch(sys.argv[1], sys.argv[2])
