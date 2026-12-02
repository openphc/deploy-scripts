# CCE one-click installer

Stands up a complete **Care Coordination Engine (CCE)** environment on **one dedicated Ubuntu machine**, reproducing the
reference production topology. It is generic: nothing in here is specific to one country or implementation — everything
deployment-specific comes from a config file and the Infisical secrets store.

```bash
cp one-click-installer/config/example.env one-click-installer/config/<envcode>.env   # edit it
sudo bash one-click-installer/install.sh --config one-click-installer/config/<envcode>.env
```

`--yes` skips the two confirmation prompts (for automation). A fresh machine takes about 40 minutes — most of it image pulls
and the Kafka download (see Troubleshooting).

Deploys **CCE 2.1** (protocol / matcher / step-sla; the Spring Boot 4.2 builds). The installer was verified end to end on a
freshly wiped Ubuntu 26.04 VM on 2026-10-28, with the 2.0 images; the 2.1 images have not had a full install run yet.

**Beckn add-on:** `install-beckn.sh` adds network participants to an installed machine — CCE's bridge, and optionally
OpenHIM and OpenMRS with their adaptors, each behind its own ONIX adapter (Sygnal for the CCE flows; OpenMRS keeps a Beckn
adapter pair for the Spice referrals). See
[docs/beckn-demo-setup.md](docs/beckn-demo-setup.md) (architecture) and [docs/beckn.md](docs/beckn.md) (reference).

**Detailed documentation:** [`docs/`](docs/README.md) — every script in `lib/`, `lib/native/` and `tools/`, every config
key, and the seed file: what each does, when it runs, what it changes, and how to check it worked.

## What you get

| Layer | What | Notes |
|---|---|---|
| Data (native, systemd) | PostgreSQL 16 · Kafka 3.9 (KRaft) · ClickHouse 26.5 · Kafka Connect + Debezium | versions pinned in the config |
| Platform | k3s with its bundled Traefik ingress | k3s version pinned in the config (pins Traefik too); with `INGRESS_HOST`, Traefik gets Let's Encrypt + HTTP→HTTPS ([`k8s/base/traefik/`](../k8s/base/traefik/traefik-helmchartconfig.yaml)) |
| CCE services | namespace `cce-<envcode>`: gateway, collector, protocol, matcher, step-sla, intelligence, insights service + UI, OpenHIM emitter, Keycloak, Grafana, Prometheus, kafka-ui | sizing / HPAs / rate limits cloned from the reference production overlay |
| Pipeline | Postgres → Debezium → Kafka → ClickHouse analytics schema | version: `DATA_PIPELINE_REF` (or a `data-pipeline/` kept in the repo); CDC connector points at `localhost` (survives IP changes) |
| Monitoring | Prometheus + Grafana (`/grafana`) in the namespace; node-exporter; postgres_exporter + kafka_exporter on the host (systemd services `cce-postgres-exporter` / `cce-kafka-exporter`); ClickHouse's built-in metrics | every CCE service, the host, Postgres, Kafka and ClickHouse scraped; Grafana gets Prometheus/ClickHouse/PostgreSQL datasources + the `data-pipeline/infra/grafana` dashboards, and 4 data-pipeline alert rules (CDC slot inactive, CDC lag, ClickHouse disk, inbound events stopped; `k8s/base/monitoring/grafana-alerting.yaml`) shown in Grafana's Alerting page — no contact point, so nothing is sent |
| Seed | Keycloak realm `cce` + its login theme, gateway `api_permissions`, optional clinical protocol | |
| Secrets | Infisical project `cce-<envcode>`; with `USE_LOCAL_INFISICAL=true`, Infisical itself runs natively on 127.0.0.1:8080 (`infisical-core` + Redis + a database in the native PostgreSQL) | generated unless supplied; the host IP is **detected**, never stored |
| Management | Portainer (`PORTAINER_ENABLED`, default on): native server `cce-portainer` on 9443, reachable only from the host and the k3s networks (SSH tunnel), plus an agent in k3s | admin password in Infisical `/portainer` |
| Hardening | docker-published ports blocked from the public NIC; UFW default-deny when `IS_CLOUD_DEPLOYMENT=false`; `pg_stat_statements` | |

## Requirements

* Fresh **Ubuntu 26.04** (systemd, apt), root/sudo. 8 vCPU / 24 GiB RAM / 40 GB free disk recommended — the production-sized
  overlay requests ≈7.6 vCPU and the data services share the node.
* Outbound HTTPS to: get.k3s.io, github.com, ghcr.io, quay.io, Docker Hub, registry.k8s.io, archive.apache.org,
  packages.clickhouse.com, keyserver.ubuntu.com, apt.postgresql.org + www.postgresql.org, repo1.maven.org,
  artifacts-cli.infisical.com, artifacts-infisical-core.infisical.com, and the Ubuntu mirror apt uses. `lib/prereqs.sh` checks all of them first.
* An Infisical instance — or let the installer run its own (`USE_LOCAL_INFISICAL=true`, the default).

Everything else (k3s, Infisical CLI, ClickHouse, Kafka, …) is installed for you.

**No containers.** With the defaults nothing runs in docker. Every service is a systemd service or runs in k3s, and docker is not
even installed. The data stores, Infisical, the exporters and Portainer are native; the CCE services are in k3s. The installer
reports any container it finds at the end. `EXPORTER_RUNTIME=docker` / `LOCAL_INFISICAL_RUNTIME=docker` bring back the older
container-based variants. An existing docker Infisical, docker exporters or docker Portainer are moved to native on the next run:
same keys and data, and the containers are removed. The docker volumes and an Infisical dump are kept as a rollback copy.

## Getting the code onto the machine

Copy the **whole `deploy-scripts` repository** (git clone or archive) — the installer uses `k8s/`, `grafana/` and
`keycloak-themes/` from it. `data-pipeline/` is fetched from `cce-data-pipeline` at `DATA_PIPELINE_REF` (a copy kept in
the repository is used instead when the key is empty). Do **not** copy local secret files along with it: any `*.env` other than `config/example.env`,
`data-pipeline/.env`, Infisical exports or `*.creds`. The repository location does not matter (it is not tied to a user or path).

## Configuration

Every key is documented in [`config/example.env`](config/example.env). The essentials:

| Key | Meaning |
|---|---|
| `ENVCODE` | short code → namespace `cce-<ENVCODE>` and Infisical project `cce-<ENVCODE>` |
| `IS_CLOUD_DEPLOYMENT` | `true` = behind a cloud security group (no host firewall); `false` = on-prem/direct → UFW is configured |
| `INGRESS_HOST` / `ACME_EMAIL` | DNS name + Let's Encrypt contact for TLS. **Needed for Insights sign-in** in a browser (Keycloak's login needs HTTPS). Empty = plain HTTP on the host's IP: APIs and Grafana work, Insights sign-in does not (see [config.md](docs/config.md#ingress_host)) |
| `USE_LOCAL_INFISICAL` | run a self-contained Infisical on the machine, or use an existing one |
| `IMAGE_<SERVICE>` | per-service image **tag** or **`sha256:` digest**; `IMAGE_CCE_EMITTER_ADAPTOR` for whichever emitter adaptor the overlay uses; `IMAGE_TAG_DEFAULT`, `IMAGE_REGISTRY` for all |
| `*_VERSION` | k3s, Infisical CLI, ClickHouse, Postgres, Kafka, Debezium |
| `DATA_PIPELINE_REF` | `cce-data-pipeline` branch/tag/commit to deploy (schema, CDC, connector, dashboards); fetched on every run; empty = use a `data-pipeline/` kept in the repository |
| `EMITTER_ADAPTOR` | the source system's emitter adaptor: `openhim` (default) or `tiberbu`; it receives events at `/v1/<name>-emitter-adaptor/inbound` with HTTP Basic credentials generated into Infisical |
| `KEYCLOAK_THEME_DIR` | login page theme; default = unbranded `keycloak-themes/cce-insights-theme/dev`; point at a branded copy to brand it |
| `SEED_ENV_FILE` | initial values; **must** contain the intelligence-service alert recipients + SMTP login (see `example.env`) |

The config holds **no secrets**. `config/*.env` is gitignored (only `example.env` is tracked). Credentials needed at runtime
(`INFISICAL_ADMIN_EMAIL/PASSWORD` for a remote Infisical, `PROTOCOL_AUTH`) are passed as environment variables.
Environment variables also override any config key: `sudo env IS_CLOUD_DEPLOYMENT=true bash install.sh --config …`.

## Phases

| # | Phase | Script |
|---|---|---|
| 1 | prerequisites: machine + outbound checks, k3s, Infisical CLI (docker only if a docker runtime is chosen) | `lib/prereqs.sh` |
| 2 | Infisical project + machine identity (local instance if configured: native, or migrated from docker) | `lib/infisical-native.sh` (`lib/infisical-local.sh` for `LOCAL_INFISICAL_RUNTIME=docker`), `lib/infisical-bootstrap.sh` |
| 3 | seed configuration into Infisical | `lib/infisical-seed.sh` |
| 4 | generate `k8s/overlays/<OVERLAY_NAME>` from the template, apply image versions, choose the data-pipeline version | `lib/generate-overlay.sh`, `lib/apply-image-pins.sh`, `lib/sync-data-pipeline.sh` |
| 5 | pre-flight: every overlay variable has a value; dry render (nothing applied) | `lib/overlay-vars-check.sh`, `lib/dry-render.sh` |
| 6 | Postgres+Kafka → ClickHouse → Connect → exporters → k3s deploy → CDC pipeline → seed | `lib/native/install-all.sh` (01–07) |
| 6b | Portainer: native server + agent, admin, environments | `lib/portainer.sh`, `lib/portainer-agent.yaml` |
| 7 | docker-port block (when docker is installed); UFW if not cloud | `lib/install-docker-fw.sh`, `lib/ufw-baseline.sh` |

**Re-running is safe and resumes.** An existing Infisical project, overlay, native install or connector is reused; a failure
in phase 6 can be fixed and the same command re-run.

## After installing

* Commit `k8s/overlays/<OVERLAY_NAME>/` — it records exactly which image versions are deployed.
  `data-pipeline/.deployed-ref` records which data-pipeline commit was deployed.
* Fill in external-system settings left blank (OpenHIM host/credentials, facility filter) in Infisical, then
  `sudo bash one-click-installer/lib/redeploy.sh cce-<envcode>`.
* Load this implementation's clinical protocol, if not done at install (`PROTOCOL_FILE`, endpoint
  `/v1/protocol/protocol-definitions`).
* Ops-alert e-mails start **off**. Once the environment is live and the recipients are right, set
  `CCE_OPSALERT_NOTIFICATIONS_ENABLED=true` in Infisical and redeploy `cce-intelligence-service`.
* From **outside** the network: `nmap -Pn <public-ip>` — only 22/80/443 should be open.
* Back up the Infisical files listed under [Credentials](#credentials) **off the machine**.

### Credentials

There is no plain-text credentials file. Every password is generated into the environment's Infisical project, and
`tools/show-credentials.sh` prints all the logins from there on demand (URLs and user names; passwords only with `--reveal`):

```bash
sudo bash one-click-installer/tools/show-credentials.sh <env>            # passwords masked
sudo bash one-click-installer/tools/show-credentials.sh <env> --reveal   # passwords shown
```

It covers Infisical, the Insights sign-in, the Keycloak admin console, Grafana, Portainer, PostgreSQL, ClickHouse and the
emitter inbound login for the source system. The installer creates one Insights user, `insights` (read-only roles;
`INSIGHTS_USER=none` in the seed file skips it); create named users in the Keycloak realm `cce`.

Three things live only on the machine (0600, root). Without them Infisical, and so every password, cannot be recovered:

| File | Holds |
|---|---|
| `/opt/cce-local-infisical/admin.env` | the Infisical admin login (local Infisical only) |
| `/opt/cce-local-infisical/.env` | Infisical's encryption key, auth secret and database password |
| `~<sudo user>/.cce-infisical/<env>.creds` and `.meta` | the machine identity and project ID the scripts use to read Infisical |

Keycloak, Grafana and Portainer keep their admin password in their own database after the first start, so changing it in
Infisical alone does nothing: use `lib/set-admin-passwords.sh <env>` (Grafana, Portainer), or the Keycloak admin console
and then update `KEYCLOAK_ADMIN_PASSWORD` in Infisical to match. Delete the `SEED_ENV_FILE` after the install, or keep it
as protected as the files above: it may hold the SMTP password.

### Day-2 operations

| Task | Command |
|---|---|
| New image or Infisical value → roll | `sudo bash lib/redeploy.sh cce-<env> [service…]` (`IMAGE_DIGEST=sha256:…` / `IMAGE_TAG=…` for one service) |
| Change pinned versions | edit `IMAGE_*` in the config, re-run `install.sh` (or `lib/apply-image-pins.sh <env>` + `lib/native/05-k8s-deploy.sh <env>`) |
| Change the data-pipeline version | `sudo env DATA_PIPELINE_REF=<ref> bash lib/sync-data-pipeline.sh` (or edit the config and re-run `install.sh`), then the ClickHouse schema row below |
| ClickHouse schema change | `sudo bash lib/redeploy-clickhouse.sh <env>` (additive; `DROP_FIRST="table …"` to replace changed objects) |
| Grafana dashboards | `sudo bash lib/grafana-redeploy.sh <env>` |
| Machine IP changed | `sudo bash tools/host-ip-check.sh <env>` lists anything still holding the old address |
| CDC connector re-registered | `sudo bash tools/connector-repoint.sh <env>` (keeps it IP-free; root: it reads the Infisical credentials) |
| Look up a login / password | `sudo bash tools/show-credentials.sh <env> [--reveal]` |
| Compare with another environment | `sudo bash tools/env-fingerprint.sh <env> > a.fp` on each host, then `python3 tools/env-parity.py ref.fp a.fp` |

## Troubleshooting — problems this installer already handles

These were all hit on real fresh installs; the fixes are in the scripts. Listed so you recognise them if they reappear.

| Symptom | Cause | Handled by |
|---|---|---|
| a pinned version is silently ignored | Ubuntu 26.04's `sudo-rs` ignores `sudo -E` | `lib/sudo-compat.sh` — never `sudo -E` |
| `wget` exit 8 downloading Kafka | old releases leave downloads.apache.org | archive.apache.org first, SHA-512 verified |
| install sits at *"Downloading Kafka …"* for 20+ minutes | archive.apache.org throttles (~65 KB/s seen) and is the only host still serving 3.7.0 | nothing to fix — it finishes. To skip it, copy `kafka_2.13-<version>.tgz` to `/tmp` first: it is reused if its SHA-512 matches |
| ClickHouse schema: *"Column(s) … of the AggregatingMergeTree table are neither part of the sorting key nor aggregate measures"* | ClickHouse ≥ 26.10 is stricter than the schema | pinned to the 26.5 series + `apt-mark hold` |
| deploy aborts: *"ipBlock.cidr: Invalid value: ${VM_HOST_CIDR}"* | base NetworkPolicy placeholder | substituted at render |
| keycloak stuck `ContainerCreating` (*hostPath type check failed*) | base manifest's theme path is one machine's checkout | path mapped to `KEYCLOAK_THEME_DIR` in this repo at render |
| insights / emitter crash-loop: *"Failed to convert '' to long/int"* | overlay variable empty in Infisical | `overlay-vars-check.sh` fails at pre-flight, naming it |
| `psql: … Permission denied` on a repo file | Postgres can't read inside a 750 home dir | SQL streamed on stdin |
| `gpg: cannot open '/dev/tty'` on a re-run | keyring already exists | `--dearmor --yes` |
| exporter "not reporting" aborts install | slow first scrape on a fresh VM | longer wait; warning, not fatal |
| CDC setup: *relation "…" does not exist*, connector `FAILED` | services still pulling images when CDC ran (fixed sleep) | `04-data-pipeline.sh` waits for every CDC table (`CDC_TABLE_WAIT_SECS`, default 1200); a re-run restarts a failed connector |
| collector crash-loop: *"Found non-empty schema(s) "public" but no schema history table"* | 2.0 services share one schema; the collector's manifest lacks Flyway baseline settings, so it fails unless it migrates first | generated overlay adds `SPRING_FLYWAY_BASELINE_ON_MIGRATE=true` / `_VERSION=0` for the collector |
| login page is Keycloak's stock page, not the CCE theme | the realm had no login theme (`cce-realm.json` now selects `cce-insights-theme`; older realms have none, or the old name `insights-ui-theme`) | `06-seed.sh` sets the realm's `loginTheme` (the `KEYCLOAK_THEME_DIR` theme, mounted as `cce-insights-theme`) |
| Prometheus target `node-exporter` down (*connection refused*); Postgres / Kafka dashboards empty | the base NetworkPolicy lets pods reach only data ports on the host, and the base Prometheus config has no job for the two host exporters | `05-k8s-deploy.sh` adds 9100/9187/9308 to the policy's host rule and the `postgres-exporter` / `kafka-exporter` scrape jobs |
| protocol-service / step-sla restart again and again (exit 143), never ready | on a busy fresh machine they need more than the ~105 s their liveness probe allows at their 500m CPU limit | generated overlay adds a `startupProbe` (up to 5 min) to the Spring services; a few restarts while matcher's migration V6 runs are still normal |
| prereqs: *cannot reach http://archive.ubuntu.com/…* though apt works | the check tested a host apt does not use (cloud VMs use a regional mirror), and some of Canonical's addresses accept connections but never answer | the mirrors in apt's sources are checked, and one answering address is enough |
| native Infisical: *repository 'http://apt.postgresql.org/…' is not signed* | a `umask 077` leaked from the secrets step made the PGDG keyring unreadable to apt's `_apt` user | umask confined to the secrets file; every apt keyring is `chmod 644` |
| fresh install stops right after Java installs (*exit status 2*) | the Kafka version check ran `ls` on a not-yet-installed Kafka under `set -e` | the check tolerates no Kafka |
| re-run fails in the exporter step: *install: No such file or directory* | Ubuntu 26.04's `install` (uutils coreutils) cannot copy from `/dev/stdin` over an existing file | the password file is written through a root-only temp file |
| seeded password cut short, or a value you changed in Infisical reset on re-run | the seed parser cut at the first `#`; `default` keys were rewritten every run | `#` kept inside values; existing Infisical values are kept |

## Notes

* **Known product-level item:** `k8s/emitters/openhim/openhim-emitter-adaptor.yaml` sets `EBUZIMA_CLIENT_ID=ebuzima` — the source
  system of the first implementation. Other implementations configure their own source systems in the emitter.
* **ClickHouse retention:** set by the deployed `data-pipeline/schema/04-create-indexes.sql`. Keep it at 200 days
  (`cce-data-pipeline` `demo-v2`): at 90, a pause in ingestion longer than that empties the dashboards entirely.
* **Collector Flyway settings** are added by the generated overlay because `k8s/base/services/cce-collector-service.yaml`
  lacks them (`docker-compose.yml` has them). Once the base manifest carries them, that patch is redundant but harmless.
