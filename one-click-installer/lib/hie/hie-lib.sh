#!/usr/bin/env bash
# one-click-installer/lib/hie/hie-lib.sh — SOURCE me. Defaults and checks of the HIE add-on (install-hie.sh): OpenHIM and
# OpenMRS next to a CCE environment, each in its own namespace, connected to CCE directly (no Beckn).
#
#   openhim   HIE_OPENHIM_NAMESPACE (default openhim)   MongoDB, OpenHIM Core, the admin console and the OpenHIM emitter adaptor,
#                                                       which posts every event of the OpenHIM channels to the CCE collector
#   openmrs   HIE_OPENMRS_NAMESPACE (default openmrs)   OpenMRS O3 (MariaDB, backend, frontend, gateway), the OpenMRS emitter
#                                                       adaptor (polls OpenMRS, posts to the OpenHIM channel /openmrs/fhir) and
#                                                       the receiver adaptor (CCE intelligence deliveries -> OpenMRS orders/tasks)
#
#   hie_defaults            fill the defaults of every HIE_* key (exported)
#   hie_validate            report config errors (non-zero when there are any)
#   hie_kubectl             KUBECTL
#   hie_hosted <c>          is component <c> in HIE_COMPONENTS
#   hie_component_ns <c>    the namespace of a component (cce = cce-<ENVCODE>)
# Every key is documented in config/example.env ("HIE add-on") and docs/hie.md.

HIE_ALL_COMPONENTS="openhim openmrs"

hie_kubectl() {
  [ -n "${KUBECTL:-}" ] && return 0
  if command -v kubectl >/dev/null 2>&1; then KUBECTL="kubectl"
  elif command -v k3s >/dev/null 2>&1; then KUBECTL="k3s kubectl"
  else echo "ERROR: no kubectl / k3s found" >&2; return 1; fi
}

hie_hosted() { case " ${HIE_COMPONENTS:-} " in *" $1 "*) return 0;; *) return 1;; esac; }

hie_component_ns() {
  case "$1" in
    cce)     printf 'cce-%s' "${ENVCODE:?ENVCODE not set}";;
    openhim) printf '%s' "${HIE_OPENHIM_NAMESPACE:-openhim}";;
    openmrs) printf '%s' "${HIE_OPENMRS_NAMESPACE:-openmrs}";;
    *) echo "ERROR: unknown HIE component '$1' (one of: $HIE_ALL_COMPONENTS)" >&2; return 1;;
  esac
}

# name default — set + export only when empty
_hie_default() { if [ -z "${!1:-}" ]; then export "$1=$2"; else export "$1"; fi; }

hie_defaults() {
  local reg img
  # commas or spaces: "openhim,openmrs" and "openhim openmrs" are both accepted
  HIE_COMPONENTS="$(printf '%s' "${HIE_COMPONENTS:-$HIE_ALL_COMPONENTS}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"; export HIE_COMPONENTS
  _hie_default HIE_OPENHIM_NAMESPACE openhim
  _hie_default HIE_OPENMRS_NAMESPACE openmrs
  export HIE_CCE_NAMESPACE="cce-${ENVCODE:?ENVCODE not set}"
  _hie_default HIE_OPENMRS_HOST_DIR /opt/openmrs
  # Optional extra public hosts of OpenHIM (empty = not published): the Core API on a host of its own (the console always
  # reaches it at https://<HIE_OPENHIM_HOST>/openhim-api), and the HTTPS channel port 5000 for EMRs that post to OpenHIM from
  # outside this machine. In-cluster, the OpenMRS emitter uses the plain-HTTP channel port 5001 and needs neither.
  export HIE_OPENHIM_API_HOST="${HIE_OPENHIM_API_HOST:-}" HIE_OPENHIM_CHANNEL_HOST="${HIE_OPENHIM_CHANNEL_HOST:-}"
  # OpenHIM emitter adaptor: facility filter (empty = every facility) and clinical-data redaction before CCE
  # (empty = the image's default, which redacts).
  export HIE_OPENHIM_FACILITY_FILTER_IDS="${HIE_OPENHIM_FACILITY_FILTER_IDS:-}" HIE_OPENHIM_REDACTION_ENABLED="${HIE_OPENHIM_REDACTION_ENABLED:-}"
  # The OpenHIM client ids the emitter adaptor maps to a CCE source (openhim-metadata.json has the same ids).
  _hie_default HIE_OPENHIM_EBUZIMA_CLIENT_ID ebuzima-emr-client
  _hie_default HIE_OPENHIM_SPICE_CLIENT_ID spice-fhir-client
  _hie_default HIE_OPENHIM_OPENMRS_CLIENT_ID openmrs-fhir-client
  _hie_default HIE_OPENHIM_SPICE_FACILITY_CLIENT_ID spice-facility-client
  # keep = an OpenHIM client that already exists keeps its password (e.g. after restoring an OpenHIM whose EMRs sign in with
  # passwords this installer never knew); sync = set it to Infisical's OPENHIM_CLIENT_PASSWORD_<CLIENTID> (default).
  _hie_default HIE_OPENHIM_CLIENT_PASSWORDS sync
  # Images. IMAGE_REGISTRY (installer config) replaces the registry/owner, as for the CCE services. A sha256: value pins a digest.
  reg="${IMAGE_REGISTRY:-ghcr.io/openphc}"
  _hie_default HIE_OPENHIM_EMITTER_IMAGE  "$reg/openhim-cce-emitter-adaptor:${IMAGE_OPENHIM_CCE_EMITTER_ADAPTOR:-release-2.1.0-latest}"
  _hie_default HIE_OPENMRS_EMITTER_IMAGE  "$reg/openmrs-cce-emitter-adaptor:${IMAGE_OPENMRS_CCE_EMITTER_ADAPTOR:-latest}"
  _hie_default HIE_OPENMRS_RECEIVER_IMAGE "$reg/openmrs-cce-receiver-adaptor:${IMAGE_OPENMRS_CCE_RECEIVER_ADAPTOR:-latest}"
  for img in HIE_OPENHIM_EMITTER_IMAGE HIE_OPENMRS_EMITTER_IMAGE HIE_OPENMRS_RECEIVER_IMAGE; do
    case "${!img}" in *:sha256:*) export "$img=${!img/:sha256:/@sha256:}";; esac
  done
}

hie_validate() {
  local bad=0 c
  for c in $HIE_COMPONENTS; do
    case " $HIE_ALL_COMPONENTS " in *" $c "*) ;; *) echo "CONFIG: HIE_COMPONENTS: unknown component '$c' (one of: $HIE_ALL_COMPONENTS)" >&2; bad=1;; esac
  done
  [ -n "$HIE_COMPONENTS" ] || { echo "CONFIG: HIE_COMPONENTS is empty" >&2; bad=1; }
  hie_hosted openhim && [ -z "${HIE_OPENHIM_HOST:-}" ] && { echo "CONFIG: HIE_OPENHIM_HOST is required (the OpenHIM console's public host)" >&2; bad=1; }
  hie_hosted openmrs && [ -z "${HIE_OPENMRS_HOST:-}" ] && { echo "CONFIG: HIE_OPENMRS_HOST is required (the OpenMRS public host)" >&2; bad=1; }
  # The OpenMRS emitter posts to the OpenHIM channel in-cluster: OpenMRS alone needs an OpenHIM to send to.
  hie_hosted openmrs && ! hie_hosted openhim && [ -z "${HIE_OPENMRS_OPENHIM_URL:-}" ] && {
    echo "CONFIG: openmrs without openhim needs HIE_OPENMRS_OPENHIM_URL (the OpenHIM channel the OpenMRS emitter posts to)" >&2; bad=1; }
  case "${HIE_OPENHIM_REDACTION_ENABLED:-}" in ''|true|false) ;; *) echo "CONFIG: HIE_OPENHIM_REDACTION_ENABLED must be true, false or empty" >&2; bad=1;; esac
  case "${HIE_OPENHIM_CLIENT_PASSWORDS:-sync}" in sync|keep) ;; *) echo "CONFIG: HIE_OPENHIM_CLIENT_PASSWORDS must be sync or keep" >&2; bad=1;; esac
  for c in HIE_OPENHIM_NAMESPACE HIE_OPENMRS_NAMESPACE; do
    [ "${!c}" != "$HIE_CCE_NAMESPACE" ] || { echo "CONFIG: $c must not be the CCE namespace ($HIE_CCE_NAMESPACE)" >&2; bad=1; }
  done
  return "$bad"
}
