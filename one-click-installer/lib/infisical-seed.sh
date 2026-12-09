#!/usr/bin/env bash
# one-click-installer/lib/infisical-seed.sh <envcode> <path-to-seed.env>
# Populate a (freshly bootstrapped) Infisical project with config for <envcode>: values from the
# operator's seed .env file are used as-is; secret-shaped values missing from it are generated;
# non-secret values missing from it get a fixed default where one is safe, or are left BLANK for
# the operator to fill in later (external-system config this installer can't know, e.g. OpenHIM).
#
# The KEY_FOLDER table below mirrors the actual folder layout of the live PROD Infisical project
# as of 2026-07-13 (verified via `infisical secrets folders get` / `infisical secrets --path=...`
# against the real instance, not assumed) — but note `infisical run --recursive` flattens every
# folder under / into the environment regardless of which folder a key lives in, so the folder
# choice here is organizational only, not functionally load-bearing.
#
# RUN:  sudo -A bash one-click-installer/lib/infisical-run.sh <envcode> bash one-click-installer/lib/infisical-seed.sh <envcode> <path-to-seed.env>
# (Requires infisical-run.sh's env already resolvable — i.e. run AFTER one-click-installer/lib/infisical-bootstrap.sh
# has written the creds/.meta files for a brand-new envcode.)
set -euo pipefail

ENVCODE="${1:?usage: infisical-seed.sh <envcode> <path-to-seed.env>}"
SEED_FILE="${2:?usage: infisical-seed.sh <envcode> <path-to-seed.env>}"
[ -r "$SEED_FILE" ] || { echo "ERROR: cannot read seed file: $SEED_FILE"; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# shellcheck source=./infisical-secret-helpers.sh
. "$REPO/one-click-installer/lib/infisical-secret-helpers.sh"

infisical_resolve_project "$ENVCODE"
infisical_login

# --- 1) parse the seed file into an associative array -----------------------------------------
declare -A SEED=()   # "=()": a never-assigned array is UNBOUND under set -u (an empty/absent seed file crashed here)
# Split at the FIRST "=" by hand: `IFS='=' read -r key val` also drops a trailing "=" from the value, which silently corrupts a
# base64 value (a key or password ending in "=").
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in *=*) ;; *) continue ;; esac
  key="${line%%=*}"; val="${line#*=}"
  key="$(echo "$key" | tr -d '[:space:]')"
  [ -z "$key" ] && continue
  case "$key" in \#*) continue ;; esac
  # A quoted value is taken verbatim up to its closing quote. Otherwise only " #..." (whitespace, then #) is a comment, as in
  # shell/dotenv: cutting at the first "#" silently truncated passwords that contain one.
  val="$(printf '%s' "$val" | sed 's/^[[:space:]]*//')"
  case "$val" in
    \"*) val="${val#\"}"; val="${val%%\"*}" ;;
    \'*) val="${val#\'}"; val="${val%%\'*}" ;;
    *)   val="$(printf '%s' "$val" | sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]*$//')" ;;
  esac
  SEED["$key"]="$val"
done < "$SEED_FILE"
echo "[seed $ENVCODE] parsed ${#SEED[@]} key(s) from $SEED_FILE"

# --- 2) key classification: folder + how to fill it if the seed file didn't supply it ----------
# format per entry: "KEY:folder:kind[:default-or-generator]"
#   kind=secret    -> infisical_get_or_generate (random 32-char value)
#   kind=default   -> fixed value if not supplied (safe to share across every env)
#   kind=detected  -> NOT stored. The VM's address is a fact about the machine, not config: one-click-installer/lib/host-ip.sh derives it at
#                     deploy time (via infisical-run.sh), so a stored copy could only go stale (it did, 2026-10). If the
#                     operator supplies the key in the seed file anyway, that explicit override IS stored and wins.
#   kind=blank     -> left empty if not supplied ("null now, fill in later")
SPEC=(
  "POSTGRES_HOST:/postgres:detected"
  "POSTGRES_PORT:/postgres:default:5432"
  # The database name is a platform convention: the overlay passes POSTGRES_DB=ccedb to every service. This key only feeds the
  # Debezium connector template, and 04-data-pipeline.sh sets it from POSTGRES_DB, so a different value here is not used.
  "POSTGRES_DATABASE:/postgres:default:ccedb"
  "POSTGRES_USER:/postgres:default:admin"
  "POSTGRES_PASSWORD:/postgres:secret"
  "POSTGRES_READ_ONLY_USER:/postgres:default:cce_cdc_user"
  "POSTGRES_READ_ONLY_PASSWORD:/postgres:secret"
  "CLICKHOUSE_HOST:/clickhouse:detected"
  "CLICKHOUSE_PORT:/clickhouse:default:8123"
  "CLICKHOUSE_DB:/clickhouse:default:cce_analytics"
  "CLICKHOUSE_USER:/clickhouse:default:cce_pipeline"
  "CLICKHOUSE_PASSWORD:/clickhouse:secret"
  "KAFKA_BOOTSTRAP_SERVERS:/kafka:detected"
  "CONNECT_URL:/kafka-connect:default:http://localhost:8083"
  "KEYCLOAK_ADMIN_USER:/keycloak:default:admin"
  "KEYCLOAK_ADMIN_PASSWORD:/keycloak:secret"
  # The source system posts to the emitter through the gateway with HTTP Basic credentials (keycloak-inbound-basic.sh sets up
  # the Keycloak side): the gateway's password-grant client, and the inbound user that system is given. Names follow the
  # chosen emitter; the password is generated — read it from Infisical to hand to the source system's team.
  "BASIC_AUTH_ENABLED:/keycloak:default:true"
  "BASIC_AUTH_CLIENT_ID:/keycloak:default:${EMITTER_ADAPTOR:-openhim}-basic"
  "BASIC_AUTH_CLIENT_SECRET:/keycloak:secret"
  "EMITTER_INBOUND_USER:/keycloak:default:${EMITTER_ADAPTOR:-openhim}-emitter-inbound"
  "EMITTER_INBOUND_PASSWORD:/keycloak:secret"
  # The gateway's Keycloak role sync logs in as client gateway-role-sync with this secret (keycloak-gateway-role-sync.sh
  # creates the client with it). Only the gateway and Keycloak use it.
  "GATEWAY_ROLE_SYNC_CLIENT_SECRET:/keycloak:secret"
  # The default Insights sign-in user (keycloak-insights-user.sh; read-only roles). "none" = do not create one.
  "INSIGHTS_USER:/keycloak:default:insights"
  "INSIGHTS_PASSWORD:/keycloak:secret"
  "GRAFANA_ADMIN_USER:/grafana:default:admin"
  "GRAFANA_ADMIN_PASSWORD:/grafana:secret"
  # kafka-ui's login form (k8s/base/infrastructure/kafka-ui.yaml). Generated on the next install.sh run of an existing env too.
  "KAFKA_UI_ADMIN_USER:/kafka-ui:default:admin"
  "KAFKA_UI_ADMIN_PASSWORD:/kafka-ui:secret"
  # The emitter adaptor's settings live in /emitter-adaptor, whichever emitter EMITTER_ADAPTOR deploys. The OpenHIM ones are
  # added below only for the OpenHIM emitter.
  "FACILITY_FILTER_IDS:/emitter-adaptor:blank"
  "CCE_COLLECTOR_AUTH_TOKEN:/platform:secret"
  "INGRESS_HOST:/platform:blank"
  "ACME_EMAIL:/platform:blank"
  "GATEWAY_ALLOWED_ORIGINS:/platform:blank"
  # The PROD overlay references these but the seed never listed them (added to PROD after this file was written), so every new env got
  # EMPTY values and insights-service crash-looped ("Failed to convert '' to long" on cacheConfig.lookupsTtl). Values = what the reference production environment uses.
  "CACHE_TTL_ANALYTICS:/platform:default:30"
  "CACHE_TTL_LOOKUPS:/platform:default:30"
  "CACHE_TTL_METRICS:/platform:default:30"
  "CLICKHOUSE_USE_FINAL:/clickhouse:default:true"
  "IMAGE_PULL_POLICY:/platform:default:Always"
  # 2.0 intelligence-service ops alerts (ingestion-gap escalation e-mails). Thresholds = the service's own .env.example;
  # repeat = its app default. Notifications start OFF: a fresh env has no traffic yet, so tier 1 would fire after 4h — turn
  # on once the env is live. Recipients + SMTP are country-specific and left blank: only an intelligence build with ops alerts
  # (demo-rw) reads them, and it will not start without them, so supply them in SEED_ENV_FILE for such a build. The default
  # demo build has no e-mail and ignores them (overlay-vars-check notes them, it does not fail). The tier Cc's are optional.
  "CCE_OPSALERT_NOTIFICATIONS_ENABLED:/platform:default:false"
  "CCE_OPSALERT_REPEAT_INTERVAL_MINUTES:/platform:default:1440"
  "CCE_OPSALERT_TIER1_THRESHOLD_MINUTES:/platform:default:240"
  "CCE_OPSALERT_TIER2_THRESHOLD_MINUTES:/platform:default:1440"
  "CCE_OPSALERT_TIER3_THRESHOLD_MINUTES:/platform:default:2880"
  "CCE_OPSALERT_TIER1_CC:/platform:blank"
  "CCE_OPSALERT_TIER2_CC:/platform:blank"
  "CCE_OPSALERT_TIER3_CC:/platform:blank"
  "CCE_INTELLIGENCE_SMTP_PORT:/platform:default:587"
  "CCE_INTELLIGENCE_SMTP_HOST:/platform:blank"
  "CCE_INTELLIGENCE_SMTP_USERNAME:/platform:blank"
  "CCE_INTELLIGENCE_SMTP_PASSWORD:/platform:blank"
  "CCE_INTELLIGENCE_ALERT_EMAIL_TIER1:/platform:blank"
  "CCE_INTELLIGENCE_ALERT_NAME_TIER1:/platform:blank"
  "CCE_INTELLIGENCE_ALERT_EMAIL_TIER2:/platform:blank"
  "CCE_INTELLIGENCE_ALERT_NAME_TIER2:/platform:blank"
  "CCE_INTELLIGENCE_ALERT_EMAIL_TIER3:/platform:blank"
  "CCE_INTELLIGENCE_ALERT_NAME_TIER3:/platform:blank"
  "VM_HOST_IP:/platform:detected"
  "VM_HOST_CIDR:/platform:detected"
)
# Read only by the OpenHIM emitter (k8s/emitters/openhim): seeded only when it is the one deployed. Other emitters (tiberbu, ...)
# do not get them; overlay-vars-check.sh then treats them as optional.
OPENHIM_SPEC=(
  "OPENHIM_CORE_HOST:/emitter-adaptor:blank"
  "OPENHIM_CORE_API_PORT:/emitter-adaptor:default:8080"   # NOT blank: an empty-string env var cannot bind to the emitter's int property (crash-loop); 8080 = its own default
  "OPENHIM_CORE_SCHEME:/emitter-adaptor:default:https"
  "OPENHIM_CORE_AUTH_TYPE:/emitter-adaptor:default:basic"
  "OPENHIM_USERNAME:/emitter-adaptor:blank"
  "OPENHIM_PASSWORD:/emitter-adaptor:blank"
)
[ "${EMITTER_ADAPTOR:-openhim}" = openhim ] && SPEC+=("${OPENHIM_SPEC[@]}")

# Until 2026-12 the emitter's settings were seeded into /openhim-emitter-adaptor, for every emitter. Move them to
# /emitter-adaptor (each key once: `infisical run --recursive` would otherwise inject it twice), then, for an emitter other
# than OpenHIM, drop the OpenHIM keys that still hold the default this script gave them. A value someone set is kept.
infisical_move_folder /openhim-emitter-adaptor /emitter-adaptor "$PROJECT_ID" "$INFISICAL_ENV_SLUG"
if [ "${EMITTER_ADAPTOR:-openhim}" != openhim ]; then
  for entry in "${OPENHIM_SPEC[@]}"; do
    IFS=':' read -r key folder kind extra <<< "$entry"
    current=$(infisical_get "$folder" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG")
    [ -n "$current" ] || continue
    if [ "$kind" = default ] && [ "$current" = "$extra" ]; then
      infisical_delete "$folder" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG" && echo "  removed $folder $key (OpenHIM default; emitter is ${EMITTER_ADAPTOR})"
    else
      echo "  note: $folder $key is set but unused — the emitter is ${EMITTER_ADAPTOR}, not openhim (left as is)"
    fi
  done
fi

# --- 3) (removed) VM_HOST_IP resolution -------------------------------------------------------
# The host IP is no longer seeded, so there is nothing to resolve here and no way for seeding to fail
# because detection did. See one-click-installer/lib/host-ip.sh.

# --- 4) fill every key, tracking outcome for the summary ----------------------------------------
FROM_FILE=() GENERATED=() DEFAULTED=() KEPT=() BLANK=() DETECTED=()
for entry in "${SPEC[@]}"; do
  IFS=':' read -r key folder kind extra <<< "$entry"
  if [ -n "${SEED[$key]+x}" ] && [ -n "${SEED[$key]}" ]; then
    value="${SEED[$key]}"
    FROM_FILE+=("$key")
  else
    case "$kind" in
      secret)  value=$(infisical_get_or_generate "$folder" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG"); GENERATED+=("$key") ;;
      default)
        # A value already in Infisical wins: the docs tell operators to change some defaults there (e.g.
        # CCE_OPSALERT_NOTIFICATIONS_ENABLED=true), and rewriting them on every re-run silently undid that.
        if [ -n "$(infisical_get "$folder" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG")" ]; then KEPT+=("$key"); continue; fi
        value="$extra"; DEFAULTED+=("$key") ;;
      detected) DETECTED+=("$key"); continue ;;   # derived from the host at deploy time (one-click-installer/lib/host-ip.sh) — never stored
      blank)
        # The CLI rejects `secrets set KEY=` with a truly empty value ("ensure that each secret
        # has a none empty key and value"). Skip setting it entirely instead — an absent key and
        # an empty-string key behave identically to envsubst/`infisical run` consumers, so this
        # is functionally equivalent to "null now, fill in later" without fighting the CLI.
        BLANK+=("$key")
        continue
        ;;
    esac
  fi
  infisical_set "$folder" "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG" "$value"
done

# Any seed-file key NOT in SPEC still gets stored — under /platform as a catch-all — so nothing
# the operator explicitly supplied is silently dropped, even if this script doesn't recognize it.
KNOWN_KEYS=" $(printf '%s ' "${SPEC[@]}" | sed 's#:[^ ]*# #g') "
for key in "${!SEED[@]}"; do
  case "$KNOWN_KEYS" in *" $key "*) continue ;; esac
  [ -z "${SEED[$key]}" ] && continue   # same empty-value CLI limitation as the "blank" kind above
  infisical_set /platform "$key" "$PROJECT_ID" "$INFISICAL_ENV_SLUG" "${SEED[$key]}"
  FROM_FILE+=("$key (unrecognized key, stored under /platform)")
done

echo ""
echo "[seed $ENVCODE] done."
echo "  from seed file (${#FROM_FILE[@]}): ${FROM_FILE[*]:-none}"
echo "  generated secrets (${#GENERATED[@]}): ${GENERATED[*]:-none}"
echo "  fixed defaults (${#DEFAULTED[@]}): ${DEFAULTED[*]:-none}"
echo "  kept (already in Infisical, default not re-applied) (${#KEPT[@]}): ${KEPT[*]:-none}"
if [ "${#DETECTED[@]}" -gt 0 ]; then
  echo "  NOT STORED — detected from the host at deploy time (${#DETECTED[@]}): ${DETECTED[*]}"
fi
if [ "${#BLANK[@]}" -gt 0 ]; then
  echo "  LEFT BLANK — fill in before relying on these features (${#BLANK[@]}): ${BLANK[*]}"
fi
