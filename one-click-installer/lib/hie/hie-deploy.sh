#!/usr/bin/env bash
# one-click-installer/lib/hie/hie-deploy.sh <envcode> <component> — render and apply ONE HIE component (openhim | openmrs) and the
# CCE side of the HIE paths. Run under infisical-run.sh, with the installer config loaded (install-hie.sh does both). Safe to re-run.
#
#   1. k8s/hie/<component> rendered: ${VARS} filled with envsubst (BEFORE kustomize, which would drop quotes), then kustomize;
#      openhim: optional/api-host.yaml and optional/channel-host.yaml added when HIE_OPENHIM_API_HOST / _CHANNEL_HOST are set
#   2. applied into the component's namespace (created when missing)
#   3. k8s/hie/cce/network-policy.yaml applied into the CCE namespace (cce-<envcode>): the collector accepts OpenHIM's emitter,
#      the intelligence service reaches the OpenMRS receiver adaptor and OpenHIM's emitter
# Nothing rendered is written into the repository (it holds passwords): a temp dir only.
# DRY_RUN=1 renders and checks everything, prints the resource list, and applies nothing.
set -euo pipefail
ENVCODE="${1:?usage: hie-deploy.sh <envcode> <component>}"
COMPONENT="${2:?usage: hie-deploy.sh <envcode> <component>   (openhim | openmrs)}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; LIB="$(cd "$HERE/.." && pwd)"; REPO="$(cd "$LIB/../.." && pwd)"
. "$HERE/hie-lib.sh"
export ENVCODE
hie_defaults
hie_kubectl
NS="$(hie_component_ns "$COMPONENT")"
SRC="$REPO/k8s/hie/$COMPONENT"
[ -r "$SRC/kustomization.yaml" ] || { echo "ERROR: no $SRC/kustomization.yaml"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
umask 077
say() { echo "  [$COMPONENT] $*"; }

# ── values the manifests read that are derived, not configured ───────────────────────────────────────────────────────────
cid_key() { printf 'OPENHIM_CLIENT_PASSWORD_%s' "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g')"; }
k="$(cid_key "$HIE_OPENHIM_OPENMRS_CLIENT_ID")"; export OPENMRS_OPENHIM_CLIENT_PASSWORD="${!k:-}"
export HIE_OPENMRS_OPENHIM_URL="${HIE_OPENMRS_OPENHIM_URL:-http://openhim-core.${HIE_OPENHIM_NAMESPACE}.svc.cluster.local:5001/openmrs/fhir}"
# The OpenMRS backend's extra-module settings: their own hash rolls the backend only when one of them changes (a restart takes minutes).
OPENMRS_BACKEND_ENV_VARS="OPENMRS_ECG_AI_PROVIDER OPENMRS_ECG_AI_MODEL OPENMRS_ECG_AI_API_KEY"
for v in $OPENMRS_BACKEND_ENV_VARS; do export "$v=${!v:-}"; done
OPENMRS_BACKEND_ENV_HASH="$(for v in $OPENMRS_BACKEND_ENV_VARS; do printf '%s=%s\n' "$v" "${!v}"; done | sha256sum | cut -c1-16)"
export OPENMRS_BACKEND_ENV_HASH

# Every ${VAR} a file references must have a value, or it would render as "" and fail later, far from the cause.
OPTIONAL=" HIE_OPENHIM_FACILITY_FILTER_IDS HIE_CONFIG_HASH SPICE_FHIR_BASE_URL SPICE_FHIR_CLIENT SPICE_FHIR_TOKEN SPICE_FHIR_IDENTIFIER_SYSTEM OPENMRS_NOTIFICATION_RECIPIENTS_STATIC_UUIDS $OPENMRS_BACKEND_ENV_VARS "
check_vars() {   # <file...> -> prints the envsubst variable list; exits if a non-optional one is empty
  local v missing=() list=""
  for v in $(grep -ho '\${[A-Z_0-9]*}' "$@" | tr -d '${}' | sort -u); do
    list="$list \${$v}"
    if [ -z "${!v:-}" ]; then case "$OPTIONAL" in *" $v "*) export "$v=${!v:-}";; *) missing+=("$v");; esac; fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "ERROR [$COMPONENT]: no value for: ${missing[*]}" >&2
    echo "       HIE_* keys come from the installer config; passwords from Infisical /hie (hie-seed.sh) and the CCE environment's folders." >&2
    exit 1
  fi
  printf '%s' "$list"
}

# ── 1. render ────────────────────────────────────────────────────────────────────────────────────────────────────────────
cp -r "$REPO/k8s/hie" "$TMP/hie"
mapfile -t MANIFESTS < <(cd "$REPO/k8s/hie" && find "$COMPONENT" cce -maxdepth 1 -name '*.yaml' ! -name kustomization.yaml | sort)
OPTIONAL_FILES=()
if [ "$COMPONENT" = openhim ]; then
  [ -n "$HIE_OPENHIM_API_HOST" ] && OPTIONAL_FILES+=(openhim/optional/api-host.yaml)
  [ -n "$HIE_OPENHIM_CHANNEL_HOST" ] && OPTIONAL_FILES+=(openhim/optional/channel-host.yaml)
fi
VARS="$(cd "$REPO/k8s/hie" && check_vars "${MANIFESTS[@]}" ${OPTIONAL_FILES[@]+"${OPTIONAL_FILES[@]}"})"
render() {
  local f
  for f in "${MANIFESTS[@]}" ${OPTIONAL_FILES[@]+"${OPTIONAL_FILES[@]}"}; do envsubst "$VARS" < "$REPO/k8s/hie/$f" > "$TMP/hie/$f"; done
  $KUBECTL kustomize "$TMP/hie/$COMPONENT"
  for f in ${OPTIONAL_FILES[@]+"${OPTIONAL_FILES[@]}"}; do echo "---"; cat "$TMP/hie/$f"; done
}
# HIE_CONFIG_HASH rolls the pods that read their settings once, at start, whenever a value they consume changes: the hash of
# the whole render (taken with the hash itself empty).
export HIE_CONFIG_HASH=""
HIE_CONFIG_HASH="$(render | sha256sum | cut -c1-16)"
render > "$TMP/render.yaml"
# REDACTION_ENABLED only when configured: empty keeps the image's default (true).
if [ "$COMPONENT" = openhim ] && [ -n "$HIE_OPENHIM_REDACTION_ENABLED" ]; then
  python3 - "$TMP/render.yaml" "$HIE_OPENHIM_REDACTION_ENABLED" <<'PY'
import sys
p, val = sys.argv[1], sys.argv[2]
s = open(p).read()
anchor = "        - name: MANAGEMENT_METRICS_TAGS_APPLICATION\n          value: openhim-cce-emitter-adaptor\n"
if anchor not in s: sys.exit("ERROR: could not place REDACTION_ENABLED in the emitter adaptor's env")
open(p, "w").write(s.replace(anchor, anchor + f'        - name: REDACTION_ENABLED\n          value: "{val}"\n', 1))
PY
fi
envsubst "$VARS" < "$REPO/k8s/hie/cce/network-policy.yaml" > "$TMP/cce-netpol.yaml"
for f in "$TMP/render.yaml" "$TMP/cce-netpol.yaml"; do
  if grep -q '\${[A-Z_0-9]*}' "$f"; then
    echo "ERROR [$COMPONENT]: unsubstituted variable(s) left in the render: $(grep -o '\${[A-Z_0-9]*}' "$f" | sort -u | tr '\n' ' ')" >&2; exit 1
  fi
done

if [ "$COMPONENT" = openmrs ] && [ -z "${DRY_RUN:-}" ]; then
  # Site data the frontend and the backend mount from the node. Created empty when there is none, so a plain install starts.
  D="$HIE_OPENMRS_HOST_DIR"
  ( umask 022; mkdir -p "$D/frontend/custom-esms" "$D/backend/modules"; [ -s "$D/config-core_demo.json" ] || echo '{}' > "$D/config-core_demo.json" )
fi

if [ -n "${DRY_RUN:-}" ]; then
  say "DRY_RUN — namespace $NS, $(grep -c '^kind:' "$TMP/render.yaml") resources (+ $(grep -c '^kind:' "$TMP/cce-netpol.yaml") in $HIE_CCE_NAMESPACE); nothing applied"
  grep -E '^kind:|^  name:' "$TMP/render.yaml" | paste - - | sed 's/kind: //; s/ *name: / /' | sort | sed 's/^/      /'
  exit 0
fi

# ── 2. apply ─────────────────────────────────────────────────────────────────────────────────────────────────────────────
$KUBECTL get ns "$HIE_CCE_NAMESPACE" >/dev/null 2>&1 || { echo "ERROR: namespace $HIE_CCE_NAMESPACE does not exist — run install.sh for '$ENVCODE' first"; exit 1; }
$KUBECTL create namespace "$NS" --dry-run=client -o yaml | $KUBECTL apply -f - >/dev/null
$KUBECTL -n "$NS" apply -f "$TMP/render.yaml" | sed "s/^/      /"
# Optional hosts that were set before and are not any more: remove what they created.
if [ "$COMPONENT" = openhim ]; then
  [ -n "$HIE_OPENHIM_API_HOST" ] || $KUBECTL -n "$NS" delete ingress openhim-api-host-ingress --ignore-not-found | sed "s/^/      /"
  [ -n "$HIE_OPENHIM_CHANNEL_HOST" ] || $KUBECTL -n "$NS" delete ingress,svc openhim-channel-ingress openhim-core-channels --ignore-not-found 2>/dev/null | sed "s/^/      /"
fi

# ── 3. the CCE side ──────────────────────────────────────────────────────────────────────────────────────────────────────
$KUBECTL -n "$HIE_CCE_NAMESPACE" apply -f "$TMP/cce-netpol.yaml" | sed "s/^/      /"
case "$COMPONENT" in
  openhim) say "OpenHIM: https://$HIE_OPENHIM_HOST/ (console)$( [ -n "$HIE_OPENHIM_API_HOST" ] && echo ", https://$HIE_OPENHIM_API_HOST/ (Core API)")$( [ -n "$HIE_OPENHIM_CHANNEL_HOST" ] && echo ", https://$HIE_OPENHIM_CHANNEL_HOST/<channel> (channels)"); events -> cce-collector-service.$HIE_CCE_NAMESPACE";;
  openmrs) say "OpenMRS: https://$HIE_OPENMRS_HOST/openmrs/spa; emitter -> $HIE_OPENMRS_OPENHIM_URL"
           say "CCE receiver adaptor address: http://openmrs-cce-receiver-adaptor.$NS.svc.cluster.local:8080";;
esac
