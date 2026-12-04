#!/usr/bin/env bash
# one-click-installer/lib/apply-calendar-zone.sh <envcode> — set the matcher's calendar time zone in the env's overlay from the
# config key CCE_CALENDAR_ZONE (default UTC). Runs on every install (phase 4, after the overlay exists).
#
# The matcher counts the days of a calendar-day step group in this zone (cce.step-groups.calendar-zone). In UTC, a Kenyan
# check-in at 01:30 (22:30 UTC) belongs to the day before. The zone is an IANA name, e.g. Africa/Nairobi or Africa/Kigali.
#
# It writes one literal line in the overlay's cce-config, `- CCE_CALENDAR_ZONE=<zone>`: it changes the value of the line, or
# adds the line (with a comment) at the end of the cce-config literals when an older overlay does not have it. The value is
# written as text, not as ${CCE_CALENDAR_ZONE}: day-2 scripts (redeploy.sh) render the overlay without the config file, and
# the git-tracked overlay records the zone. The matcher reads it from cce-config (k8s/base/services/cce-matcher-service.yaml).
# Like apply-image-pins.sh, the config file decides: a key left out means UTC again.
set -euo pipefail
ENVCODE="${1:?usage: apply-calendar-zone.sh <envcode>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/../.." && pwd)"
K="$REPO/k8s/overlays/${OVERLAY_NAME:-$ENVCODE}/kustomization.yaml"
[ -r "$K" ] || { echo "ERROR: no overlay at $K"; exit 1; }
. "$HERE/load-config.sh"
ZONE="${CCE_CALENDAR_ZONE:-UTC}"
cce_check_calendar_zone "$ZONE" || exit 1

python3 - "$K" "$ZONE" "$([ -n "${CCE_CALENDAR_ZONE:-}" ] && echo CCE_CALENDAR_ZONE || echo 'default, CCE_CALENDAR_ZONE not set')" <<'PY'
import re, sys
path, zone, src = sys.argv[1:4]
lines = open(path).read().split("\n")
LINE = re.compile(r"^(\s+- )CCE_CALENDAR_ZONE=(.*)$")

# the cce-config literal lines: after "- name: cce-config" and its "literals:", the list items and comments
start = end = None
for i, l in enumerate(lines):
    if re.match(r"^\s*- name: cce-config\s*$", l):
        for j in range(i + 1, len(lines)):
            if lines[j].strip() == "literals:":
                ind = len(lines[j + 1]) - len(lines[j + 1].lstrip())
                k = j + 1
                while k < len(lines) and (lines[k].strip() == "" or
                        (len(lines[k]) - len(lines[k].lstrip()) >= ind and lines[k].lstrip()[:1] in ("-", "#"))):
                    k += 1
                while k > j + 1 and lines[k - 1].strip() == "":
                    k -= 1
                start, end = j + 1, k
                break
            if re.match(r"^\s*- name:", lines[j]):
                break
        break
if start is None:
    sys.exit(f"ERROR: no cce-config literals in {path}")

found = [i for i in range(start, end) if LINE.match(lines[i])]
if found:
    old = LINE.match(lines[found[0]]).group(2)
    for i in found:
        lines[i] = LINE.match(lines[i]).group(1) + "CCE_CALENDAR_ZONE=" + zone
    what = "unchanged" if old == zone and len(found) == 1 else f"was {old}"
else:
    pad = " " * (len(lines[start]) - len(lines[start].lstrip()))
    lines[end:end] = [
        pad + "# cce-matcher-service: the time zone in which a calendar-day step group counts its days",
        pad + "# (IANA name, e.g. Africa/Nairobi). One-click installer: set by CCE_CALENDAR_ZONE in the",
        pad + "# config (lib/apply-calendar-zone.sh rewrites this line on every install; default UTC).",
        pad + "- CCE_CALENDAR_ZONE=" + zone,
    ]
    what = "line added to cce-config"
open(path, "w").write("\n".join(lines))
print(f"  matcher calendar zone: {zone}  ({src}; {what})")
PY
