#!/usr/bin/env bash
# one-click-installer/lib/keycloak-gateway-role-sync.sh <envcode> — the Keycloak client the gateway's role sync logs in as.
# Run under infisical-run.sh, after the cce realm exists (06-seed.sh calls it). k8s/seeds/cce-realm.json has none of this.
#
# The gateway (KEYCLOAK_ROLE_SYNC_ENABLED=true) keeps the client roles of gateway-service the same as the permission names
# in api_permissions (creating and deleting roles), so a new permission can be given to users as soon as its row is
# added. It logs in with client
# credentials as the service account of gateway-role-sync. Ensures:
#   - client gateway-role-sync (confidential, service account only), its secret = Infisical's
#     GATEWAY_ROLE_SYNC_CLIENT_SECRET (the gateway is that secret's only consumer, so Keycloak follows Infisical)
#   - its service account holds the realm-management roles view-clients (find gateway-service, read its roles) and
#     manage-clients (create, update and delete them)
# Idempotent. Without GATEWAY_ROLE_SYNC_CLIENT_SECRET it does nothing: the gateway then keeps the sync off.
set -euo pipefail
ENVCODE="${1:?usage: keycloak-gateway-role-sync.sh <envcode>}"
NS="cce-${ENVCODE}"
[ -n "${GATEWAY_ROLE_SYNC_CLIENT_SECRET:-}" ] || {
  echo "  GATEWAY_ROLE_SYNC_CLIENT_SECRET is not set — skipping (the gateway's Keycloak role sync stays off)"; exit 0; }
: "${KEYCLOAK_ADMIN_PASSWORD:?KEYCLOAK_ADMIN_PASSWORD not set}"
if [ -z "${KUBECTL:-}" ]; then command -v kubectl >/dev/null 2>&1 && KUBECTL=kubectl || KUBECTL="sudo k3s kubectl"; fi
PORT="${KC_ROLESYNC_PF_PORT:-18084}"   # 06-seed.sh's own port-forward (18080) is still open when this runs

$KUBECTL -n "$NS" rollout status deploy/keycloak --timeout=600s >/dev/null
$KUBECTL -n "$NS" port-forward svc/keycloak "${PORT}:8080" >/dev/null 2>&1 &
PF=$!; trap 'kill $PF 2>/dev/null || true' EXIT
KC="http://localhost:${PORT}/auth"
for _ in $(seq 1 20); do curl -sf "$KC/realms/master" >/dev/null 2>&1 && break; sleep 2; done

# Everything else is the admin REST API; python keeps the JSON handling honest and the secret out of argv.
KC="$KC" python3 - <<'PY'
import json, os, sys, urllib.request, urllib.parse, urllib.error
KC, E = os.environ["KC"], os.environ
CLIENT = "gateway-role-sync"
ROLES = ["view-clients", "manage-clients"]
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

secret = E["GATEWAY_ROLE_SYNC_CLIENT_SECRET"]
c = client(CLIENT)
if not c:
    rep = {"clientId": CLIENT, "enabled": True, "publicClient": False, "clientAuthenticatorType": "client-secret",
           "secret": secret, "serviceAccountsEnabled": True, "standardFlowEnabled": False, "implicitFlowEnabled": False,
           "directAccessGrantsEnabled": False, "protocol": "openid-connect",
           "description": "The gateway's Keycloak role sync: makes each api_permissions name a gateway-service client role"}
    st, _ = call("POST", f"{R}/clients", rep, T)
    print(f"  created client {CLIENT} (service account) HTTP={st}")
    c = client(CLIENT) or sys.exit(f"  ✗ client {CLIENT} could not be created")
else:
    st, cur = call("GET", f"{R}/clients/{c['id']}/client-secret", token=T)
    if (cur or {}).get("value") == secret and c.get("serviceAccountsEnabled"):
        print(f"  client {CLIENT}: present, secret matches Infisical")
    else:
        c.update({"secret": secret, "serviceAccountsEnabled": True})
        st, _ = call("PUT", f"{R}/clients/{c['id']}", c, T)
        print(f"  client {CLIENT}: secret/service account aligned to Infisical HTTP={st}")

st, sa = call("GET", f"{R}/clients/{c['id']}/service-account-user", token=T)
if st != 200: sys.exit(f"  ✗ no service account for {CLIENT} (HTTP {st})")
rm = client("realm-management") or sys.exit("  ✗ client realm-management missing from the cce realm")
st, have = call("GET", f"{R}/users/{sa['id']}/role-mappings/clients/{rm['id']}", token=T)
missing = [r for r in ROLES if r not in {h["name"] for h in (have or [])}]
if not missing:
    print(f"  service account {CLIENT}: has {', '.join(ROLES)}")
else:
    reps = [call("GET", f"{R}/clients/{rm['id']}/roles/{r}", token=T)[1] for r in missing]
    st, _ = call("POST", f"{R}/users/{sa['id']}/role-mappings/clients/{rm['id']}", reps, T)
    print(f"  service account {CLIENT}: granted {', '.join(missing)} HTTP={st}")
PY
