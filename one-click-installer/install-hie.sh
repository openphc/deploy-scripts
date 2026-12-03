#!/usr/bin/env bash
# ════════════════════════════════════════════════════════════════════════════════════════════════════
# one-click-installer/install-hie.sh — add OpenHIM and OpenMRS (the HIE add-on) to a machine install.sh has already set up.
#
#   sudo bash one-click-installer/install-hie.sh --config one-click-installer/config/<envcode>.env [--yes] [--only openhim,openmrs]
#
# The same config file as install.sh, with the HIE_* keys filled in (config/example.env, "HIE add-on"; docs/hie.md).
# Deploys the components in HIE_COMPONENTS, each in its own namespace, connected to the CCE environment in-cluster:
#   openhim  MongoDB + OpenHIM Core + console + the OpenHIM emitter adaptor (channels -> CCE collector)
#   openmrs  OpenMRS O3 + the emitter adaptor (OpenMRS -> OpenHIM channel /openmrs/fhir) + the receiver adaptor (CCE care
#            actions -> OpenMRS)
# The CCE environment keeps its own emitter (EMITTER_ADAPTOR, e.g. tiberbu): OpenHIM's emitter is an extra source next to it.
#
# Needs: install.sh run for this env code with INGRESS_HOST + ACME_EMAIL set (k3s, Traefik with Let's Encrypt, Infisical) and a
# DNS name per component that points at this machine. Safe to re-run; --only limits a run to some components.
# DRY_RUN=1 renders and checks everything and applies nothing.
# Moving a docker-compose OpenHIM / OpenMRS here: lib/hie/openhim-export.sh + openhim-import.sh, openmrs-export.sh +
# openmrs-import.sh (docs/hie.md, "Copying an existing OpenHIM / OpenMRS").
# ════════════════════════════════════════════════════════════════════════════════════════════════════
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; LIB="$HERE/lib"; HLIB="$LIB/hie"
[ "$(id -u)" = 0 ] || { echo "ERROR: run as root:  sudo bash $0 --config <file>"; exit 1; }
chmod +x "$LIB"/*.sh "$HLIB"/*.sh "$HERE"/*.sh 2>/dev/null || true

CONFIG=""; ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="${2:?--config needs a file}"; shift 2;;
    --only)   ONLY="${2:?--only needs a component list}"; shift 2;;
    --yes|-y) export ASSUME_YES=1; shift;;
    -h|--help) sed -n '2,20p' "$0"; exit 0;;
    *) echo "unknown argument: $1  (usage: install-hie.sh --config <file> [--yes] [--only openhim,openmrs])"; exit 2;;
  esac
done
[ -n "$CONFIG" ] || { echo "ERROR: --config <file> is required"; exit 2; }
. "$LIB/load-config.sh"; cce_load_config "$CONFIG"
[ -n "${ENVCODE:-}" ] || { echo "CONFIG: ENVCODE is required"; exit 1; }
export ENVCODE
. "$HLIB/hie-lib.sh"; hie_defaults
hie_validate || { echo "Fix the config above (config/example.env documents every HIE_* key) and re-run."; exit 1; }
hie_kubectl
RUN="${ONLY:-$HIE_COMPONENTS}"; RUN="$(printf '%s' "$RUN" | tr ',' ' ')"
for c in $RUN; do hie_hosted "$c" || { echo "ERROR: --only $c: not in HIE_COMPONENTS ($HIE_COMPONENTS)"; exit 1; }; done
confirm() { if [ -n "${ASSUME_YES:-}" ]; then echo "$1 [y/N] y  (--yes)"; return 0; fi; read -r -p "$1 [y/N] " a; [ "$a" = y ] || [ "$a" = Y ]; }
phase() { echo; echo "████ $*"; }
# Run a script with the environment's secrets injected; drop the Infisical CLI's chatter. The status is the script's own.
INF() {
  local rc=0
  bash "$LIB/infisical-run.sh" "$ENVCODE" "$@" 2>&1 \
    | { grep -vE 'new release of infisical|To update, run|Your logged-in session|Injecting [0-9]+ Infisical|^host-ip:' || true; } || rc=$?
  return "$rc"
}

. "$LIB/creds-dir.sh"
[ -r "$(cce_creds_dir)/${ENVCODE}.meta" ] || { echo "ERROR: environment '$ENVCODE' is not installed on this machine (no Infisical project) — run install.sh first"; exit 1; }
$KUBECTL get ns "$HIE_CCE_NAMESPACE" >/dev/null 2>&1 || { echo "ERROR: namespace $HIE_CCE_NAMESPACE does not exist — run install.sh first"; exit 1; }
$KUBECTL get helmchartconfig traefik -n kube-system -o jsonpath='{.spec.valuesContent}' 2>/dev/null | grep -q 'certificatesresolvers.le.acme' \
  || { echo "ERROR: Traefik has no Let's Encrypt resolver. The OpenHIM / OpenMRS hosts are HTTPS: set INGRESS_HOST + ACME_EMAIL and run install.sh first."; exit 1; }

cat <<SUMMARY

════════════════════════════════════════════════════════════════
 HIE add-on                         environment: $ENVCODE (CCE namespace $HIE_CCE_NAMESPACE)
 Components here:    $HIE_COMPONENTS$( [ "$RUN" != "$HIE_COMPONENTS" ] && echo "   (this run: $RUN)" )
$(hie_hosted openhim && printf ' OpenHIM:            https://%s/   ns %s%s%s\n                     emitter %s\n' "$HIE_OPENHIM_HOST" "$HIE_OPENHIM_NAMESPACE" "${HIE_OPENHIM_API_HOST:+   API host $HIE_OPENHIM_API_HOST}" "${HIE_OPENHIM_CHANNEL_HOST:+   channel host $HIE_OPENHIM_CHANNEL_HOST}" "$HIE_OPENHIM_EMITTER_IMAGE")
$(hie_hosted openmrs && printf ' OpenMRS:            https://%s/openmrs/spa   ns %s   site files %s\n                     emitter %s\n                     receiver %s\n' "$HIE_OPENMRS_HOST" "$HIE_OPENMRS_NAMESPACE" "$HIE_OPENMRS_HOST_DIR" "$HIE_OPENMRS_EMITTER_IMAGE" "$HIE_OPENMRS_RECEIVER_IMAGE")
 Redaction:          $( [ "${HIE_OPENHIM_REDACTION_ENABLED:-}" = false ] && echo "OFF — full clinical payloads go to CCE" || echo "on (image default${HIE_OPENHIM_REDACTION_ENABLED:+, set: $HIE_OPENHIM_REDACTION_ENABLED})")
 Client passwords:   $HIE_OPENHIM_CLIENT_PASSWORDS
════════════════════════════════════════════════════════════════
SUMMARY
confirm "Proceed?" || { echo "Aborted."; exit 0; }

phase "1/3 Secrets: Infisical /hie (OpenHIM root + client passwords, OpenMRS database + adaptor login, receiver settings)"
INF bash "$HLIB/hie-seed.sh" "$ENVCODE" "${HIE_SEED_ENV_FILE:-}"

phase "2/3 Deploy: $RUN"
for c in $RUN; do INF bash "$HLIB/hie-deploy.sh" "$ENVCODE" "$c"; done
[ -z "${DRY_RUN:-}" ] || { echo; echo "DRY_RUN: nothing applied."; exit 0; }

phase "3/3 Configure and wait"
wait_for() {   # <ns> <timeout> <deployment…>: report, never abort — a slow first start is not a failed install
  local ns="$1" t="$2" d; shift 2
  for d in "$@"; do
    $KUBECTL -n "$ns" rollout status "deploy/$d" --timeout="$t" >/dev/null 2>&1 && echo "  ✓ $ns/$d" || echo "  … $ns/$d not ready after $t  ($KUBECTL -n $ns describe deploy/$d; logs deploy/$d)"
  done
}
for c in $RUN; do
  NS="$(hie_component_ns "$c")"
  case "$c" in
    openhim) wait_for "$NS" 600s openhim-mongo openhim-core
             INF bash "$HLIB/openhim-setup.sh" "$ENVCODE"
             wait_for "$NS" 300s openhim-console openhim-cce-emitter-adaptor;;
    openmrs) wait_for "$NS" 300s openmrs-db openmrs-gateway openmrs-frontend
             # the first start on an empty database installs the reference application (10-20 minutes)
             wait_for "$NS" 1500s openmrs-backend
             wait_for "$NS" 300s openmrs-cce-receiver-adaptor openmrs-cce-emitter-adaptor;;
  esac
done

echo; echo "████ Result"
for c in $HIE_COMPONENTS; do
  NS="$(hie_component_ns "$c")"
  $KUBECTL -n "$NS" get pods -l app.kubernetes.io/part-of=cce-hie --no-headers 2>/dev/null | awk -v c="$c" '{split($2,a,"/"); t++; if ($3=="Running" && a[1]==a[2]) r++; else print "   not ready: "$1" "$2" "$3} END{printf "   %-8s pods ready: %d/%d\n", c, r, t}'
done
cat <<DONE

Done.
$(hie_hosted openhim && echo "  OpenHIM:     https://$HIE_OPENHIM_HOST/   (console; Core API under /openhim-api)   events -> CCE collector ($HIE_CCE_NAMESPACE)")
$(hie_hosted openmrs && echo "  OpenMRS:     https://$HIE_OPENMRS_HOST/openmrs/spa   CCE receiver adaptor: http://openmrs-cce-receiver-adaptor.$HIE_OPENMRS_NAMESPACE.svc.cluster.local:8080")
  Logins:      sudo bash $HERE/tools/show-credentials.sh $ENVCODE [--reveal]   (OpenHIM root, client passwords, OpenMRS admin: Infisical /hie)
  One script:  sudo bash $HLIB/run.sh --config $CONFIG <script> [args]   (openhim-setup.sh, hie-deploy.sh <c>, openmrs-import.sh …)
  Docs:        $HERE/docs/hie.md
DONE
