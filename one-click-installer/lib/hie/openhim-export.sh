#!/usr/bin/env bash
# one-click-installer/lib/hie/openhim-export.sh [archive.gz] — dump a RUNNING docker-compose OpenHIM (its MongoDB) into one
# archive, to be restored into the k3s OpenHIM of the HIE add-on with openhim-import.sh.
#
# Run it on the SOURCE machine (it needs only docker and this one file). Read-only. The archive is mongodump --archive --gzip
# of the "openhim" database: users, clients, channels, mediators, keystore AND the transaction log — which holds the
# message bodies that went through OpenHIM (clinical data). Move it over SSH and delete it after the import.
# EXCLUDE_TRANSACTIONS=1 leaves the transaction log (transactions, autoRetry, events) out.
#
#   MONGO_CONTAINER=cce-mongo   the docker-compose name of OpenHIM's MongoDB (the dev layout)
set -euo pipefail
OUT="${1:-$PWD/openhim-export-$(date -u +%Y%m%dT%H%M%SZ).archive.gz}"
MONGO_CONTAINER="${MONGO_CONTAINER:-cce-mongo}"
command -v docker >/dev/null 2>&1 || { echo "ERROR: docker not found — this script exports a docker-compose OpenHIM"; exit 1; }
[ "$(docker inspect -f '{{.State.Running}}' "$MONGO_CONTAINER" 2>/dev/null)" = true ] || { echo "ERROR: container $MONGO_CONTAINER is not running"; exit 1; }
EXCL=()
[ -n "${EXCLUDE_TRANSACTIONS:-}" ] && EXCL=(--excludeCollection=transactions --excludeCollection=autoRetry --excludeCollection=events)
umask 077
docker exec "$MONGO_CONTAINER" mongodump --quiet --db=openhim ${EXCL[@]+"${EXCL[@]}"} --archive --gzip > "$OUT"
[ -s "$OUT" ] || { echo "ERROR: empty dump"; exit 1; }
echo "[openhim-export] wrote $OUT ($(du -h "$OUT" | cut -f1))$( [ -n "${EXCLUDE_TRANSACTIONS:-}" ] && echo ', without the transaction log')"
echo "    May hold clinical data (transaction bodies): copy it over SSH, import with openhim-import.sh, then delete it."
