#!/usr/bin/env bash
# one-click-installer/lib/keycloak-cce-gateway-client.sh <envcode> — moves an existing cce realm to the client name cce-gateway.
# Run under infisical-run.sh, after the cce realm exists (06-seed.sh calls it right after the realm import).
#
# The gateway's Keycloak client was called gateway-service; it is now cce-gateway. The gateway checks tokens for
# aud=cce-gateway (JWT_AUDIENCE) and reads the roles from resource_access.cce-gateway.roles. k8s/seeds/cce-realm.json has
# the new name, but 06-seed.sh does not re-import an existing realm, so an older realm still says gateway-service. Ensures:
#   - client gateway-service is renamed to cce-gateway. Its roles and every user's and group's role mappings stay: Keycloak
#     keeps them on the client's internal id, not on its name.
#   - every audience mapper that adds aud=gateway-service (the gateway-audience client scope, and any client's own mapper)
#     adds aud=cce-gateway instead.
# Idempotent: a realm that already has cce-gateway and no old audience is left as it is.
#
# Until this has run, the gateway refuses every token from that realm (wrong audience). install.sh runs it in the same run
# that applies the new gateway settings; with --skip-seed, run it by hand.
set -euo pipefail
ENVCODE="${1:?usage: keycloak-cce-gateway-client.sh <envcode>}"
NS="cce-${ENVCODE}"
: "${KEYCLOAK_ADMIN_PASSWORD:?KEYCLOAK_ADMIN_PASSWORD not set}"
if [ -z "${KUBECTL:-}" ]; then command -v kubectl >/dev/null 2>&1 && KUBECTL=kubectl || KUBECTL="sudo k3s kubectl"; fi
PORT="${KC_GWCLIENT_PF_PORT:-18085}"   # 06-seed.sh's own port-forward (18080) is still open when this runs

$KUBECTL -n "$NS" rollout status deploy/keycloak --timeout=600s >/dev/null
$KUBECTL -n "$NS" port-forward svc/keycloak "${PORT}:8080" >/dev/null 2>&1 &
PF=$!; trap 'kill $PF 2>/dev/null || true' EXIT
KC="http://localhost:${PORT}/auth"
for _ in $(seq 1 20); do curl -sf "$KC/realms/master" >/dev/null 2>&1 && break; sleep 2; done

KC="$KC" python3 - <<'PY'
import json, os, sys, urllib.request, urllib.parse, urllib.error
KC, E = os.environ["KC"], os.environ
OLD, NEW = "gateway-service", "cce-gateway"
AUD = "included.client.audience"
def call(method, path, body=None, token=None, form=None):
    data = urllib.parse.urlencode(form).encode() if form else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(KC + path, data=data, method=method)
    if token: req.add_header("Authorization", "Bearer " + token)
    if body is not None: req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read(); return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, None
st, tok = call("POST", "/realms/master/protocol/openid-connect/token",
               form={"grant_type": "password", "client_id": "admin-cli",
                     "username": E.get("KEYCLOAK_ADMIN_USER", "admin"), "password": E["KEYCLOAK_ADMIN_PASSWORD"]})
if st != 200: sys.exit(f"  ✗ Keycloak admin login failed (HTTP {st}) — KEYCLOAK_ADMIN_USER/PASSWORD in Infisical must match the master realm")
T = tok["access_token"]; R = "/admin/realms/cce"

def client(cid):
    st, cs = call("GET", f"{R}/clients?clientId={urllib.parse.quote(cid)}", token=T)
    return cs[0] if st == 200 and cs else None

new, old = client(NEW), client(OLD)
if new:
    print(f"  client {NEW}: present")
    if old:
        print(f"  ! client {OLD} also exists — not touched. Its roles are not the ones the gateway reads; move any users to"
              f" the {NEW} roles and delete it.")
elif old:
    full = call("GET", f"{R}/clients/{old['id']}", token=T)[1]
    full["clientId"] = NEW
    st, _ = call("PUT", f"{R}/clients/{old['id']}", full, T)
    if st != 204: sys.exit(f"  ✗ renaming client {OLD} to {NEW} failed (HTTP {st})")
    print(f"  client {OLD} renamed to {NEW} (roles and role mappings kept) HTTP={st}")
else:
    sys.exit(f"  ✗ neither client {NEW} nor {OLD} is in the cce realm")

# Audience mappers: in client scopes (gateway-audience) and on clients themselves.
changed = 0
for kind, items in (("client-scopes", call("GET", f"{R}/client-scopes", token=T)[1] or []),
                    ("clients", call("GET", f"{R}/clients", token=T)[1] or [])):
    for owner in items:
        for m in owner.get("protocolMappers") or []:
            if m.get("protocolMapper") == "oidc-audience-mapper" and (m.get("config") or {}).get(AUD) == OLD:
                m["config"][AUD] = NEW
                st, _ = call("PUT", f"{R}/{kind}/{owner['id']}/protocol-mappers/models/{m['id']}", m, T)
                name = owner.get("name") or owner.get("clientId")
                print(f"  audience mapper {m['name']} ({kind[:-1]} {name}): aud {OLD} -> {NEW} HTTP={st}")
                changed += 1
if not changed:
    print(f"  audience mappers: none still add aud={OLD}")
PY
