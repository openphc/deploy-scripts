#!/usr/bin/env bash
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/creds-dir.sh"   # cce_creds_dir
# one-click-installer/lib/infisical-secret-helpers.sh — shared Infisical secret helpers. SOURCE this file
# (not executable on its own); it defines functions, does not run anything.
#
# Used by one-click-installer/lib/native/07-monitoring-exporters.sh and one-click-installer/lib/infisical-seed.sh so there's one
# implementation of "reuse an existing secret, or generate+store a new one" (idempotent — safe to
# re-run; never rotates a value that already exists).
#
# Functions:
#   infisical_login                                          -> sets/exports INFISICAL_TOKEN
#   infisical_get       <path> <key> <projectId> <envSlug>    -> prints value, or empty if unset
#   infisical_set       <path> <key> <projectId> <envSlug> <value>
#   infisical_get_or_generate <path> <key> <projectId> <envSlug> [generator_cmd...] -> prints value
#   infisical_delete    <path> <key> <projectId> <envSlug>
#   infisical_move_folder <fromPath> <toPath> <projectId> <envSlug> -> moves every key, then removes the empty folder
#
# Requires INFISICAL_CLIENT_ID / INFISICAL_CLIENT_SECRET in the environment (as injected by
# one-click-installer/lib/infisical-run.sh) and INFISICAL_DOMAIN (defaults to http://localhost:8080).

: "${INFISICAL_DOMAIN:=http://localhost:8080}"

# Resolve an env code to (PROJECT_ID, INFISICAL_ENV_SLUG) using the SAME logic as
# one-click-installer/lib/infisical-run.sh's case-switch + .meta fallback (kept in sync manually — this is a
# small, stable lookup, not worth a shared-file coupling between the two). Sets the two vars in
# the caller's scope (not a subshell) so callers just do: infisical_resolve_project prod; echo
# "$PROJECT_ID $INFISICAL_ENV_SLUG"
infisical_resolve_project() {
  local envcode="$1" creds_dir="${2:-$(cce_creds_dir)}"
  local meta="$creds_dir/${envcode}.meta"
  [ -r "$meta" ] || { echo "ERROR: no project for env '$envcode' — missing $meta" >&2; return 1; }
  set -a; . "$meta"; set +a
  : "${PROJECT_ID:?$meta must set PROJECT_ID}"
  : "${INFISICAL_ENV_SLUG:?$meta must set INFISICAL_ENV_SLUG}"
  export PROJECT_ID INFISICAL_ENV_SLUG
}

infisical_login() {
  : "${INFISICAL_CLIENT_ID:?INFISICAL_CLIENT_ID not set — run this under one-click-installer/lib/infisical-run.sh}"
  : "${INFISICAL_CLIENT_SECRET:?INFISICAL_CLIENT_SECRET not set}"
  INFISICAL_TOKEN=$(infisical login --method=universal-auth \
    --client-id="$INFISICAL_CLIENT_ID" --client-secret="$INFISICAL_CLIENT_SECRET" \
    --plain --silent --domain="$INFISICAL_DOMAIN")
  [ -n "$INFISICAL_TOKEN" ] || { echo "ERROR: Infisical Universal-Auth login failed" >&2; return 1; }
  export INFISICAL_TOKEN
}

infisical_get() {
  local path="$1" key="$2" project_id="$3" env_slug="$4"
  : "${INFISICAL_TOKEN:?call infisical_login first}"
  INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets get "$key" \
    --path="$path" --projectId="$project_id" --env="$env_slug" --domain="$INFISICAL_DOMAIN" \
    --plain 2>/dev/null || true
}

# Folders do NOT auto-vivify — `secrets set --path=/foo` 404s on a fresh project until /foo is
# explicitly created (discovered 2026-07-13 seeding a brand-new project; existing prod/uat
# projects already had their folders, so this never surfaced before). Ensure-once per (project,
# path) using an in-process cache so a seeding run touching the same folder repeatedly doesn't
# reissue the create call every time.
declare -A _INFISICAL_FOLDERS_ENSURED
infisical_ensure_folder() {
  local path="$1" project_id="$2" env_slug="$3"
  [ "$path" = "/" ] && return 0
  local cache_key="${project_id}:${env_slug}:${path}"
  [ -n "${_INFISICAL_FOLDERS_ENSURED[$cache_key]:-}" ] && return 0
  : "${INFISICAL_TOKEN:?call infisical_login first}"
  INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets folders create \
    --name="${path#/}" --path=/ --env="$env_slug" --projectId="$project_id" \
    --domain="$INFISICAL_DOMAIN" >/dev/null 2>&1 || true   # idempotent: ignore "already exists"
  _INFISICAL_FOLDERS_ENSURED[$cache_key]=1
}

infisical_set() {
  local path="$1" key="$2" project_id="$3" env_slug="$4" value="$5"
  : "${INFISICAL_TOKEN:?call infisical_login first}"
  infisical_ensure_folder "$path" "$project_id" "$env_slug"
  INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets set --path="$path" \
    --projectId="$project_id" --env="$env_slug" --domain="$INFISICAL_DOMAIN" "$key=$value" >/dev/null
}

# Default generator: a random 32-char alnum string (openssl rand, filtered).
_infisical_default_generator() { openssl rand -base64 24 | tr -d '=+/' | head -c 32; }

infisical_get_or_generate() {
  local path="$1" key="$2" project_id="$3" env_slug="$4"; shift 4 || true
  local existing
  existing=$(infisical_get "$path" "$key" "$project_id" "$env_slug")
  if [ -n "$existing" ]; then
    printf '%s' "$existing"
    return 0
  fi
  local value
  if [ "$#" -gt 0 ]; then
    value=$("$@")
  else
    value=$(_infisical_default_generator)
  fi
  infisical_set "$path" "$key" "$project_id" "$env_slug" "$value"
  printf '%s' "$value"
}

infisical_delete() {
  local path="$1" key="$2" project_id="$3" env_slug="$4"
  : "${INFISICAL_TOKEN:?call infisical_login first}"
  INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets delete "$key" --path="$path" --type=shared \
    --projectId="$project_id" --env="$env_slug" --domain="$INFISICAL_DOMAIN" >/dev/null 2>&1
}

# Move every secret of a top-level folder into another one, then delete the emptied folder. Used when a folder is
# renamed (e.g. /openhim-emitter-adaptor -> /emitter-adaptor): `infisical run --recursive` flattens all folders, so a key
# left in BOTH would reach the services twice with no defined winner. Per key:
#   - not set in <toPath>: copied there, read back, and only then deleted from <fromPath>;
#   - already set in <toPath>: that value wins (the seed writes there); the <fromPath> copy is deleted, with a warning
#     naming the key (never the value) when the two differ.
# A key that cannot be copied or verified stays in <fromPath> (warning), and so does the folder. No-op when <fromPath>
# does not exist. Never prints a secret value.
infisical_move_folder() {
  local from="$1" to="$2" project_id="$3" env_slug="$4"
  : "${INFISICAL_TOKEN:?call infisical_login first}"
  local common=(--projectId="$project_id" --env="$env_slug" --domain="$INFISICAL_DOMAIN")
  # Is <fromPath> there at all? (listing a missing folder is an error on some server versions, empty on others)
  INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets folders get --path=/ "${common[@]}" 2>/dev/null \
    | grep -qE "(^|[^[:alnum:]_-])${from#/}([^[:alnum:]_-]|$)" || return 0
  local keys
  keys=$(INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets --path="$from" "${common[@]}" -o json 2>/dev/null \
    | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
for s in d if isinstance(d,list) else []:
    k=s.get("secretKey") or s.get("key")
    if k: print(k)') || keys=""
  local key old new moved=0 kept=0 failed=0
  for key in $keys; do
    old=$(infisical_get "$from" "$key" "$project_id" "$env_slug")
    new=$(infisical_get "$to" "$key" "$project_id" "$env_slug")
    if [ -z "$new" ]; then
      if [ -n "$old" ]; then
        infisical_set "$to" "$key" "$project_id" "$env_slug" "$old" || true
        if [ "$(infisical_get "$to" "$key" "$project_id" "$env_slug")" != "$old" ]; then
          echo "  WARNING: could not copy $key to $to — left in $from" >&2; failed=$((failed+1)); continue
        fi
      fi
      moved=$((moved+1))
    else
      [ "$new" = "$old" ] || echo "  WARNING: $key is set in both $from and $to with different values — keeping $to's" >&2
      kept=$((kept+1))
    fi
    infisical_delete "$from" "$key" "$project_id" "$env_slug" \
      || { echo "  WARNING: could not delete $key from $from" >&2; failed=$((failed+1)); }
  done
  if [ "$failed" -eq 0 ]; then
    INFISICAL_TOKEN="$INFISICAL_TOKEN" infisical secrets folders delete --name="${from#/}" --path=/ "${common[@]}" >/dev/null 2>&1 \
      || echo "  WARNING: $from is empty but could not be deleted" >&2
  fi
  echo "  folder $from -> $to: $moved moved, $kept already in $to, $failed left behind"
}
