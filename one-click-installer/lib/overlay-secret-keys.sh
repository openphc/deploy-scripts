#!/usr/bin/env bash
# one-click-installer/lib/overlay-secret-keys.sh <envcode> — give an existing overlay every cce-secrets key its template has.
# Runs on every install (phase 4, after the overlay exists).
#
# install.sh reuses an overlay once it exists; it never regenerates it. So a secret key added to the template later (for
# example GATEWAY_ROLE_SYNC_CLIENT_SECRET, 2.1.0) never reaches an older overlay, and the service that reads it runs
# without it. This adds each `- KEY=${KEY}` line of the template's cce-secrets literals that the overlay lacks, with the
# comment lines just above it, after the key that precedes it in the template (or at the end of the list).
# It only adds: it never changes or removes a line, so keys an environment set up differently stay as they are. The
# values come from Infisical at deploy time, like every other line; overlay-vars-check.sh (phase 5) fails if one is
# missing there. A no-op for an overlay that has every key, and for a fresh one.
set -euo pipefail
ENVCODE="${1:?usage: overlay-secret-keys.sh <envcode>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/../.." && pwd)"
OVERLAY="$REPO/k8s/overlays/${OVERLAY_NAME:-$ENVCODE}/kustomization.yaml"
TEMPLATE="$REPO/k8s/overlays/${OVERLAY_TEMPLATE:-prod}/kustomization.yaml"
[ -r "$OVERLAY" ] || { echo "ERROR: no overlay at $OVERLAY"; exit 1; }
[ -r "$TEMPLATE" ] || { echo "ERROR: no template at $TEMPLATE"; exit 1; }
[ "$OVERLAY" -ef "$TEMPLATE" ] && exit 0

python3 - "$TEMPLATE" "$OVERLAY" <<'PY'
import re, sys
tpath, opath = sys.argv[1:3]
KEY = re.compile(r"^\s+- ([A-Z0-9_]+)=")

def block(lines):
    """(start, end) of the cce-secrets literal lines: the lines after 'literals:' that are list items or comments."""
    for i, l in enumerate(lines):
        if re.match(r"^\s*- name: cce-secrets\s*$", l):
            for j in range(i + 1, len(lines)):
                if lines[j].strip() == "literals:":
                    ind = len(lines[j + 1]) - len(lines[j + 1].lstrip())
                    k = j + 1
                    while k < len(lines) and (lines[k].strip() == "" or
                            (len(lines[k]) - len(lines[k].lstrip()) >= ind and lines[k].lstrip()[:1] in ("-", "#"))):
                        k += 1
                    while k > j + 1 and lines[k - 1].strip() == "":
                        k -= 1
                    return j + 1, k
                if re.match(r"^\s*- name:", lines[j]):
                    break
    sys.exit(f"ERROR: no cce-secrets literals in {tpath if lines is T else opath}")

T = open(tpath).read().split("\n"); O = open(opath).read().split("\n")
ts, te = block(T); os_, oe = block(O)
have = {m.group(1) for l in O[os_:oe] if (m := KEY.match(l))}
added = []
prev = None   # the template key just before the current one
for i in range(ts, te):
    m = KEY.match(T[i])
    if not m:
        continue
    key = m.group(1)
    if key not in have:
        # the template line plus the comment lines directly above it
        c = i
        while c > ts and T[c - 1].lstrip().startswith("#"):
            c -= 1
        new = T[c:i + 1]
        os_, oe = block(O)
        at = oe
        if prev is not None:
            for j in range(os_, oe):
                if (mm := KEY.match(O[j])) and mm.group(1) == prev:
                    at = j + 1
                    break
        O[at:at] = new
        have.add(key); added.append(key)
    prev = key
if added:
    open(opath, "w").write("\n".join(O))
    print(f"  overlay cce-secrets: added {', '.join(added)} (from the template)")
else:
    print("  overlay cce-secrets: every template key present")
PY
