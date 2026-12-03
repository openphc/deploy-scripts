# HIE add-on: OpenHIM and OpenMRS next to a CCE environment

`install-hie.sh` adds two source systems to a machine that `install.sh` has already set up:

- **OpenHIM**, the health information exchange. EMRs post FHIR resources to its channels. Its emitter adaptor turns each one
  into a CCE event and posts it to the CCE collector.
- **OpenMRS O3**, an EMR. Its emitter adaptor sends new and changed records through an OpenHIM channel to CCE. Its receiver
  adaptor takes CCE's care actions (orders, tasks, referrals) and creates them in OpenMRS.

Each runs in its own namespace and talks to the CCE namespace inside the cluster. The CCE environment keeps its own emitter
(`EMITTER_ADAPTOR`, for example `tiberbu`), so one CCE can take events from that system and from OpenHIM at the same time.

There is no Beckn here. The `release-*-beckn` branches connect the same systems as Beckn network participants instead.

## What runs where

```mermaid
flowchart LR
  subgraph openmrs["namespace openmrs"]
    O3["OpenMRS O3<br/>db · backend · frontend · gateway"]
    OE["openmrs-cce-emitter-adaptor"]
    OR["openmrs-cce-receiver-adaptor"]
  end
  subgraph openhim["namespace openhim"]
    HC["openhim-core<br/>channels :5000 https / :5001 http"]
    HE["openhim-cce-emitter-adaptor"]
    HM[("MongoDB")]
    HX["openhim-console"]
  end
  subgraph cce["namespace cce-&lt;env&gt;"]
    COL["cce-collector-service"]
    INT["cce-intelligence-service"]
    EM["own emitter<br/>(EMITTER_ADAPTOR)"]
  end
  EMR["external EMRs"] -- "HTTPS channel host (optional)" --> HC
  OE -- "polls REST + FHIR" --> O3
  OE -- "POST /openmrs/fhir :5001" --> HC
  HC --> HM
  HC -- "route /inbound" --> HE
  HE -- "POST /v1/events" --> COL
  EM --> COL
  INT -- "care actions" --> OR
  OR --> O3
```

Every arrow that crosses a namespace is opened by a NetworkPolicy. All other cross-namespace traffic is denied, as in
`k8s/base/network-policy.yaml`:

| From | To | Port | Policy file |
|---|---|---|---|
| openmrs: `openmrs-cce-emitter-adaptor` | openhim: `openhim-core` | 5001 | `k8s/hie/openmrs/network-policy.yaml`, `k8s/hie/openhim/network-policy.yaml` |
| openhim: `openhim-cce-emitter-adaptor` | cce: `cce-collector-service` | 8080 | `k8s/hie/openhim/network-policy.yaml`, `k8s/hie/cce/network-policy.yaml` |
| cce: `cce-intelligence-service` | openmrs: `openmrs-cce-receiver-adaptor` | 8080 | `k8s/hie/openmrs/network-policy.yaml`, `k8s/hie/cce/network-policy.yaml` |
| cce: `cce-intelligence-service` | openhim: `openhim-cce-emitter-adaptor` | 8082 | `k8s/hie/openhim/network-policy.yaml`, `k8s/hie/cce/network-policy.yaml` |

The last row covers a receiver adaptor record in CCE that delivers to an `/inbound` endpoint, such as a test sink.

## Install

1. Run `install.sh` first, with `INGRESS_HOST` and `ACME_EMAIL` set. The OpenHIM and OpenMRS hosts are HTTPS.
2. Point a DNS name at the machine for each component.
3. Fill in the `HIE_*` keys in the same config file. `config/example.env` lists them under "HIE add-on".
4. Run the add-on:

   ```bash
   sudo bash one-click-installer/install-hie.sh --config one-click-installer/config/<env>.env
   ```

   Use `--only openhim` or `--only openmrs` to deploy one component. `DRY_RUN=1` renders everything and applies nothing.

The script runs in three phases:

1. **Secrets.** `lib/hie/hie-seed.sh` fills the Infisical folder `/hie`. It generates the OpenHIM root password and one
   password per OpenHIM client, plus the MariaDB passwords. The OpenMRS adaptor login defaults to `admin` / `Admin123`, which is
   what the O3 reference application creates. Values in `HIE_SEED_ENV_FILE` are stored as given.
2. **Deploy.** `lib/hie/hie-deploy.sh <component>` renders `k8s/hie/<component>` and applies it into the component's namespace.
   It also applies `k8s/hie/cce/network-policy.yaml` into the CCE namespace.
3. **Configure.** `lib/hie/openhim-setup.sh` signs in to OpenHIM Core and does four things:
   - replaces the default root password with the one in Infisical
   - creates or updates the clients and channels from `k8s/hie/openhim/openhim-metadata.json`
   - points any route that uses an old emitter host name (from a docker-compose setup) at `openhim-cce-emitter-adaptor:8082`
   - leaves clients and channels that are not in the file alone

   The first OpenMRS start on an empty database installs the reference application, which takes 10–20 minutes.

Everything is safe to re-run.

## Config keys

| Key | Default | Meaning |
|---|---|---|
| `HIE_COMPONENTS` | `openhim,openmrs` | What this machine hosts. |
| `HIE_OPENHIM_HOST` | — (required for openhim) | The OpenHIM console at `https://<host>/`, with the Core API at `/openhim-api`. |
| `HIE_OPENHIM_API_HOST` | empty | Optional. The Core API on a host of its own, for tools set up against a separate API host. |
| `HIE_OPENHIM_CHANNEL_HOST` | empty | Optional. OpenHIM's HTTPS channels (port 5000) for EMRs outside this machine. Every channel still needs its client's login. |
| `HIE_OPENMRS_HOST` | — (required for openmrs) | OpenMRS at `https://<host>/openmrs/spa`. |
| `HIE_OPENHIM_NAMESPACE` / `HIE_OPENMRS_NAMESPACE` | `openhim` / `openmrs` | The namespaces. |
| `HIE_OPENMRS_HOST_DIR` | `/opt/openmrs` | OpenMRS site files on the node: `config-core_demo.json`, `frontend/custom-esms/`, `backend/modules/`. |
| `HIE_OPENMRS_OPENHIM_URL` | the in-cluster `/openmrs/fhir` channel | The channel the OpenMRS emitter posts to. Required for `openmrs` without `openhim`. |
| `HIE_OPENHIM_FACILITY_FILTER_IDS` | empty (all) | Facility filter of the OpenHIM emitter adaptor. |
| `HIE_OPENHIM_REDACTION_ENABLED` | empty (image default: on) | `false` sends full clinical payloads to CCE. |
| `HIE_OPENHIM_CLIENT_PASSWORDS` | `sync` | `sync` sets every client's password to Infisical's. `keep` leaves the password of an existing client alone. Use `keep` after restoring an OpenHIM whose EMRs sign in with passwords Infisical does not have. |
| `HIE_SEED_ENV_FILE` | empty | `KEY=value` file with initial `/hie` values. Keep it outside the repository. |
| `IMAGE_OPENHIM_CCE_EMITTER_ADAPTOR` | `release-2.1.0-latest` | Tag or `sha256:` digest. |
| `IMAGE_OPENMRS_CCE_EMITTER_ADAPTOR` / `IMAGE_OPENMRS_CCE_RECEIVER_ADAPTOR` | `latest` | Tag or `sha256:` digest. |

These secrets and settings live in the Infisical folder `/hie`:

- OpenHIM: `OPENHIM_ROOT_USER`, `OPENHIM_ROOT_PASSWORD`, and `OPENHIM_CLIENT_PASSWORD_<CLIENTID>` for each client
- OpenMRS: `OPENMRS_DB_PASSWORD`, `OPENMRS_DB_ROOT_PASSWORD`, `OPENMRS_ADMIN_USER`, `OPENMRS_ADMIN_PASSWORD`
- receiver adaptor: `SPICE_FHIR_*` (lookup of unknown patients, off by default) and `OPENMRS_NOTIFICATION_RECIPIENTS_STATIC_UUIDS`
- ECG AI module: `OPENMRS_ECG_AI_*`

`tools/show-credentials.sh <env> --reveal` prints them.

## Connecting CCE to the OpenMRS receiver

CCE's intelligence service sends a care action to the receiver adaptor named in a receiver adaptor record. That record's
`definition.address` must be the in-cluster address:

```
http://openmrs-cce-receiver-adaptor.<HIE_OPENMRS_NAMESPACE>.svc.cluster.local:8080/<path the adaptor serves>
```

`hie-deploy.sh openmrs` prints the address. A destination mapping (for example `OPENMRS`) points protocol actions at that record.

## Copying an existing OpenHIM or OpenMRS

These scripts move a docker-compose setup (the old dev layout) into the add-on. Each export runs on the source machine, needs
only docker, and changes nothing there. The archives hold patient data, so copy them over SSH and delete them after the
import.

| Step | OpenHIM | OpenMRS |
|---|---|---|
| Export on the source | `lib/hie/openhim-export.sh <file>` (mongodump of `openhim`; `EXCLUDE_TRANSACTIONS=1` leaves out the transaction log) | `lib/hie/openmrs-export.sh <file>` (database, `/openmrs/data`, site files) |
| Import here | `lib/hie/run.sh --config <cfg> openhim-import.sh <file>` | `lib/hie/run.sh --config <cfg> openmrs-import.sh <file>` |
| Logins that come with the data | the root user, every client password | every OpenMRS user, including the adaptors' account |
| Set in Infisical `/hie` first | `OPENHIM_ROOT_PASSWORD` = the source's root password. Set `HIE_OPENHIM_CLIENT_PASSWORDS=keep` so client passwords stay. | `OPENMRS_ADMIN_USER` / `OPENMRS_ADMIN_PASSWORD` = a source account |

Both imports stop the affected pods, replace the data and start them again. The OpenHIM import then runs `openhim-setup.sh`,
which points restored routes at the k3s emitter. The OpenMRS import rewrites `openmrs-runtime.properties` to this
installation's database login.

## Checks

```bash
kubectl -n openhim get pods; kubectl -n openmrs get pods
kubectl -n cce-<env> get networkpolicy hie-openhim-to-collector hie-intelligence-to-hie
# an OpenMRS change reaches CCE: the emitter log shows the POST to OpenHIM, and the event appears in inbound_event_log (source openmrs)
kubectl -n openmrs logs deploy/openmrs-cce-emitter-adaptor --tail=50
```
