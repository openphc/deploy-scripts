#!/usr/bin/env bash
# one-click-installer/lib/hie/hie-seed.sh <envcode> [seed-file] — put the HIE add-on's secrets and settings into Infisical, folder
# /hie of the environment's project. Run under infisical-run.sh (install-hie.sh does). Safe to re-run: a value that exists is kept.
#
# Like lib/infisical-seed.sh: a value in the seed file is stored as given (and replaces the stored one); a missing one is
# generated or defaulted, by kind:
#   secret    random 32 characters
#   default   a fixed value
#   blank     nothing stored until the operator supplies it
# Keys:
#   openhim   OPENHIM_ROOT_USER / OPENHIM_ROOT_PASSWORD (the Core admin; a new OpenHIM's default password is replaced with it),
#             OPENHIM_CLIENT_PASSWORD_<CLIENTID> for every client of k8s/hie/openhim/openhim-metadata.json
#   openmrs   OPENMRS_DB_PASSWORD / OPENMRS_DB_ROOT_PASSWORD (MariaDB), OPENMRS_ADMIN_USER / OPENMRS_ADMIN_PASSWORD (the account the
#             adaptors sign in with — it must EXIST in OpenMRS: admin / Admin123 is what the O3 reference application installs),
#             receiver settings SPICE_FHIR_* and OPENMRS_NOTIFICATION_RECIPIENTS_STATIC_UUIDS, ECG AI module OPENMRS_ECG_AI_*
set -euo pipefail
ENVCODE="${1:?usage: hie-seed.sh <envcode> [seed-file]}"
SEED_FILE="${2:-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; LIB="$(cd "$HERE/.." && pwd)"; REPO="$(cd "$LIB/../.." && pwd)"
. "$LIB/infisical-secret-helpers.sh"
. "$HERE/hie-lib.sh"
hie_defaults
infisical_resolve_project "$ENVCODE"
infisical_login

declare -A SEED=()
if [ -n "$SEED_FILE" ]; then
  [ -r "$SEED_FILE" ] || { echo "ERROR: cannot read seed file: $SEED_FILE"; exit 1; }
  # Split at the FIRST "=" by hand: `IFS='=' read -r key val` also drops a trailing "=" from the value.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    key="$(echo "$key" | tr -d '[:space:]')"
    [ -z "$key" ] && continue
    case "$key" in \#*) continue ;; esac
    val="$(printf '%s' "$val" | sed 's/^[[:space:]]*//')"
    case "$val" in
      \"*) val="${val#\"}"; val="${val%%\"*}" ;;
      \'*) val="${val#\'}"; val="${val%%\'*}" ;;
      *)   val="$(printf '%s' "$val" | sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]*$//')" ;;
    esac
    SEED["$key"]="$val"
  done < "$SEED_FILE"
fi

F=/hie
SPEC=()
if hie_hosted openhim; then
  SPEC+=("OPENHIM_ROOT_USER:default:root@openhim.org" "OPENHIM_ROOT_PASSWORD:secret")
  while read -r cid; do [ -n "$cid" ] && SPEC+=("OPENHIM_CLIENT_PASSWORD_${cid}:secret"); done < <(
    python3 -c 'import json,re,sys
for c in json.load(open(sys.argv[1]))["clients"]: print(re.sub(r"[^A-Z0-9]", "_", c["clientID"].upper()))' "$REPO/k8s/hie/openhim/openhim-metadata.json")
fi
if hie_hosted openmrs; then
  SPEC+=("OPENMRS_DB_PASSWORD:secret" "OPENMRS_DB_ROOT_PASSWORD:secret" "OPENMRS_ADMIN_USER:default:admin" "OPENMRS_ADMIN_PASSWORD:default:Admin123")
  SPEC+=("SPICE_FHIR_ENABLED:default:false" "SPICE_FHIR_BASE_URL:blank" "SPICE_FHIR_CLIENT:blank" "SPICE_FHIR_TOKEN:blank"
         "SPICE_FHIR_LOOKUP_RESOURCE:default:RelatedPerson" "SPICE_FHIR_IDENTIFIER_SYSTEM:blank" "OPENMRS_NOTIFICATION_RECIPIENTS_STATIC_UUIDS:blank")
  SPEC+=("OPENMRS_ECG_AI_PROVIDER:default:gemini" "OPENMRS_ECG_AI_MODEL:blank" "OPENMRS_ECG_AI_API_KEY:blank")
  # Without OpenHIM here the emitter still needs its OpenHIM client password (the remote OpenHIM's, HIE_OPENMRS_OPENHIM_URL).
  hie_hosted openhim || SPEC+=("OPENHIM_CLIENT_PASSWORD_$(printf '%s' "$HIE_OPENHIM_OPENMRS_CLIENT_ID" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g'):blank")
fi

FROM_FILE=() GENERATED=() DEFAULTED=() KEPT=() BLANK=()
for entry in ${SPEC[@]+"${SPEC[@]}"}; do
  IFS=':' read -r key kind extra <<< "$entry"
  if [ -n "${SEED[$key]:-}" ]; then
    infisical_set "$F" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG" "${SEED[$key]}"; FROM_FILE+=("$key"); continue
  fi
  if [ -n "$(infisical_get "$F" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG")" ]; then KEPT+=("$key"); continue; fi
  case "$kind" in
    secret)  infisical_get_or_generate "$F" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG" >/dev/null; GENERATED+=("$key") ;;
    default) infisical_set "$F" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG" "$extra"; DEFAULTED+=("$key") ;;
    blank)   BLANK+=("$key") ;;
  esac
done
# Where the UIs are, for tools that run without the config file (tools/show-credentials.sh).
if hie_hosted openhim; then infisical_set "$F" OPENHIM_PUBLIC_URL "$PROJECT_ID" "$INFISICAL_ENV_SLUG" "https://${HIE_OPENHIM_HOST}"; fi
if hie_hosted openmrs; then infisical_set "$F" OPENMRS_PUBLIC_URL "$PROJECT_ID" "$INFISICAL_ENV_SLUG" "https://${HIE_OPENMRS_HOST}"; fi
KNOWN=" $(printf '%s ' ${SPEC[@]+"${SPEC[@]}"} | sed 's#:[^ ]*# #g') "
for key in "${!SEED[@]}"; do
  case "$KNOWN" in *" $key "*) continue ;; esac
  echo "  note: seed key $key is not an HIE add-on key — ignored (use SEED_ENV_FILE of install.sh for CCE keys)"
done

echo "[hie-seed $ENVCODE] Infisical folder $F"
echo "  from seed file (${#FROM_FILE[@]}): ${FROM_FILE[*]:-none}"
echo "  generated (${#GENERATED[@]}): ${GENERATED[*]:-none}"
echo "  defaults (${#DEFAULTED[@]}): ${DEFAULTED[*]:-none}"
echo "  kept, already in Infisical (${#KEPT[@]}): ${KEPT[*]:-none}"
[ "${#BLANK[@]}" -eq 0 ] || echo "  left blank until supplied (${#BLANK[@]}): ${BLANK[*]}"
