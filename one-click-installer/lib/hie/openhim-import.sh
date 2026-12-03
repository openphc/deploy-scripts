#!/usr/bin/env bash
# one-click-installer/lib/hie/openhim-import.sh <envcode> <archive.gz> [--yes] — restore an openhim-export.sh archive (mongodump
# --archive --gzip of the "openhim" database) into the k3s OpenHIM of the HIE add-on, REPLACING its database. Run under
# infisical-run.sh, with the installer config loaded:
#
#   sudo bash one-click-installer/lib/hie/run.sh --config <file> openhim-import.sh <archive.gz> [--yes]
#
# What comes WITH the data: the OpenHIM users (so the root password of the source), the clients and their passwords, the
# channels (with their routes), the mediators, the keystore and — unless it was exported without — the transaction log.
# Afterwards:
#   - OPENHIM_ROOT_PASSWORD (Infisical /hie) must be the SOURCE's root password: the emitter adaptor registers with it, and
#     openhim-setup.sh signs in with it. The last step checks and tells you.
#   - openhim-setup.sh (run by install-hie.sh; this script runs it too) re-applies openhim-metadata.json and points routes to an
#     old emitter name at this namespace's adaptor. Set HIE_OPENHIM_CLIENT_PASSWORDS=keep in the config first if the source's
#     EMRs must keep signing in with their current passwords.
# Core and the emitter adaptor are stopped for the restore and started again.
set -euo pipefail
ENVCODE="${1:?usage: openhim-import.sh <envcode> <archive.gz> [--yes]}"
ARCHIVE="${2:?usage: openhim-import.sh <envcode> <archive.gz> [--yes]}"
[ "${3:-}" = "--yes" ] && ASSUME_YES=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/hie-lib.sh"
export ENVCODE
hie_defaults
hie_kubectl
NS="$(hie_component_ns openhim)"
[ -r "$ARCHIVE" ] || { echo "ERROR: cannot read $ARCHIVE"; exit 1; }
gzip -t "$ARCHIVE" 2>/dev/null || true     # mongodump's --gzip archive is gzip per block; a plain gzip -t may not apply
$KUBECTL -n "$NS" get deploy openhim-mongo openhim-core >/dev/null 2>&1 || { echo "ERROR: no OpenHIM in namespace $NS — run install-hie.sh first"; exit 1; }
$KUBECTL -n "$NS" rollout status deploy/openhim-mongo --timeout=300s >/dev/null
NOW="$($KUBECTL -n "$NS" exec deploy/openhim-mongo -- mongosh --quiet openhim --eval 'db.channels.countDocuments()+" channels, "+db.clients.countDocuments()+" clients, "+db.transactions.estimatedDocumentCount()+" transactions"' 2>/dev/null || echo '?')"
echo "[openhim-import] archive: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
echo "[openhim-import] target: namespace $NS, there now: $NOW"
if [ -z "${ASSUME_YES:-}" ]; then
  read -r -p "Replace the OpenHIM database in $NS with this archive? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || { echo "Aborted — nothing changed."; exit 0; }
fi

echo "[openhim-import] stopping Core + emitter adaptor…"
for d in openhim-core openhim-cce-emitter-adaptor; do $KUBECTL -n "$NS" scale deploy "$d" --replicas=0 >/dev/null 2>&1 || true; done
$KUBECTL -n "$NS" wait --for=delete pod -l app=openhim-core --timeout=180s >/dev/null 2>&1 || true

echo "[openhim-import] mongorestore --drop (database openhim)…"
$KUBECTL -n "$NS" exec -i deploy/openhim-mongo -- mongorestore --quiet --drop --gzip --archive --nsInclude='openhim.*' < "$ARCHIVE"
echo "    now: $($KUBECTL -n "$NS" exec deploy/openhim-mongo -- mongosh --quiet openhim --eval 'db.channels.countDocuments()+" channels, "+db.clients.countDocuments()+" clients, "+db.transactions.estimatedDocumentCount()+" transactions"')"

echo "[openhim-import] starting Core…"
$KUBECTL -n "$NS" scale deploy openhim-core --replicas=1 >/dev/null
$KUBECTL -n "$NS" rollout status deploy/openhim-core --timeout=600s >/dev/null

# The root login must be the restored database's: openhim-setup.sh signs in with it and fixes the rest.
bash "$HERE/openhim-setup.sh" "$ENVCODE" || { echo "[openhim-import] openhim-setup.sh failed (above) — usually OPENHIM_ROOT_PASSWORD in Infisical /hie is not the source's root password. Fix it, then: run.sh … openhim-setup.sh"; }
$KUBECTL -n "$NS" scale deploy openhim-cce-emitter-adaptor --replicas=1 >/dev/null
$KUBECTL -n "$NS" rollout restart deploy/openhim-cce-emitter-adaptor >/dev/null
echo "[openhim-import] done.   Delete the archive now if it holds the transaction log: rm -f $ARCHIVE"
