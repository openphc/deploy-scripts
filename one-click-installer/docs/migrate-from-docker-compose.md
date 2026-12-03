# Moving a docker-compose CCE to the one-click (k3s) layout, with its data

This guide is for a machine that runs CCE with docker-compose (the older dev layout: `docker-compose.yml`, a `cce-postgres`
container, Caddy in front) and should end up on the standard layout: native PostgreSQL, Kafka and ClickHouse, CCE in k3s, and
no containers outside k3s. The CCE data, the Keycloak realm, OpenHIM and OpenMRS come along. ClickHouse is not copied:
the CDC snapshot rebuilds it from PostgreSQL.

It was first done on a dev machine on 2026-12-03 (2.0 docker-compose to 2.1 one-click, about two hours of downtime). The
steps are in the order that worked.

## 1. Back up, then freeze

1. **Back up everything to another machine** before changing anything:
   - `pg_dump -Fc` of every database and `pg_dumpall --globals-only`
   - `lib/hie/openhim-export.sh` (OpenHIM's MongoDB) and `lib/hie/openmrs-export.sh` (OpenMRS)
   - the Caddyfile and Caddy's data volume (certificates)
   - `.env` and the compose files
   - `docker inspect` of every container
2. **Freeze the inbound paths** (gateway, emitter adaptors) so nothing arrives while you take the final dumps. Then take the
   final `ccedb` and Keycloak dumps, and run the two exports again.

## 2. Remove docker

Remove every container, volume and image, and the docker packages. Move the old deployment folders aside. Reboot to clear
docker's iptables rules. The installer does not install docker unless a docker runtime is chosen.

The docker setup may leave the PostgreSQL **client** installed. The installer used to treat that as an installed server.
Since this guide was written it checks for the server itself.

## 3. Install, with the databases restored before the services start

1. Write the config file. If the machine keeps its old public hostnames, use one of them as `INGRESS_HOST`; step 6 covers the rest.
   In `SEED_ENV_FILE`, set `KEYCLOAK_ADMIN_USER` and `KEYCLOAK_ADMIN_PASSWORD` to the **source's** Keycloak master admin. The
   restored realm keeps that account, and the installer signs in with it.
2. Run phases 1–5 only. Answer **n** at the second question, "Render OK — install native services…":

   ```bash
   printf 'y\nn\n' | sudo bash one-click-installer/install.sh --config <cfg>
   ```

3. Install only the native PostgreSQL and Kafka:

   ```bash
   sudo bash one-click-installer/lib/infisical-run.sh <env> bash one-click-installer/lib/native/01-install-postgres-kafka.sh <env>
   ```

   This step creates empty `ccedb` and `keycloak` databases.
4. Restore into them as the `postgres` user:
   - First create any extra roles the dumps grant to, such as a read-only test role. Take them from the globals dump.
   - `pg_restore --no-owner --role=<POSTGRES_USER> -d ccedb ccedb.dump`
   - `pg_restore --no-owner --role=<POSTGRES_USER> -d keycloak <keycloak dump>`

   Grants to the old CDC role fail. That is expected: step 04 creates its own.
5. **Collector Flyway history.** docker-compose ran the collector with `SPRING_FLYWAY_TABLE=flyway_schema_history_collector`.
   The k8s collector uses the default `flyway_schema_history`. Without a fix it re-runs V1 against existing tables and
   crash-loops ("relation … already exists"). Rename the table before the collector starts:

   ```sql
   ALTER TABLE flyway_schema_history_collector RENAME TO flyway_schema_history;
   ```

   If the collector already created an empty `flyway_schema_history`, drop that table first. It holds only a baseline row.
6. Run the full install: `sudo bash one-click-installer/install.sh --config <cfg> --yes`. On restored data, it does the
   following:
   - **04** finds every CDC table, creates the publication and connector, and Debezium snapshots everything into ClickHouse.
     Check with `select table, sum(rows) from system.parts where database='cce_analytics' and active group by table`.
   - **06** sees that the realm exists and does not import it. It renames the gateway client `gateway-service` to
     `cce-gateway`, after a Keycloak backup in `/var/backups/cce`, and moves every audience mapper. It creates the
     installer's own clients and users next to the restored ones and aligns their secrets to Infisical. Clients it does not
     manage keep their secrets.
   - **06** inserts the `api_permissions` seed with `ON CONFLICT (id) DO NOTHING`. Since 2.1 the gateway deletes Keycloak
     client roles that have no `api_permissions` row. Check that every role your clients use still has a row.

## 4. After the install

- **Insights login on the new host.** The restored `cce-insights-ui` client only allows the old Insights URL. Add
  `https://<INGRESS_HOST>/insights/*` to its redirect URIs and `https://<INGRESS_HOST>` to its web origins.
- **Login theme.** The installer sets the realm's login theme to `cce-insights-theme`. A restored client can override it with
  its own `login_theme`. A client from the old layout often names `insights-ui-theme`, which no longer exists, and Keycloak
  then logs "Failed to find LOGIN theme" and shows its stock page. Clear the client's login theme so it inherits the realm's
  (Admin console → client → Login settings → Login theme, or the `login_theme` attribute through the admin API).
- **Extra Postgres roles.** Table grants to a role created by hand (for example a read-only role for tests) may not all come
  back with `pg_restore`. Grant again what the role needs, for example `GRANT SELECT ON ALL TABLES IN SCHEMA public`, plus
  `ALTER DEFAULT PRIVILEGES` for tables created later.
- **Receiver adaptor records.** The intelligence service's records still name docker containers, for example
  `http://openmrs-cce-receiver-adaptor:8080/…`. Point them at the k3s Services with `PUT /v1/receiver-adaptors/{id}` on the
  intelligence service, for example `http://openmrs-cce-receiver-adaptor.<openmrs ns>.svc.cluster.local:8080/…`.
- **OpenHIM and OpenMRS.** Run `install-hie.sh` ([hie.md](hie.md)). Then run `openhim-import.sh` with
  `HIE_OPENHIM_CLIENT_PASSWORDS=keep` and the source's root password in Infisical `/hie`, and `openmrs-import.sh` with the
  source's admin login. The OpenHIM import points channel routes that use the old emitter host name at the k3s Service.
- **Old hostnames.** The standard ingress serves one host (`INGRESS_HOST`). To keep the old hosts working, add Traefik routes
  in the environment's overlay. A Keycloak host that used to serve the realm at the root needs two middlewares:
  - `addPrefix /auth`
  - `X-Forwarded-Host: <INGRESS_HOST>`

  With both, tokens fetched through the old host carry the issuer the gateway checks. Use `redirectRegex` for hosts that
  only moved to a path, and a Basic-auth middleware where Caddy had `basicauth`. Its bcrypt hash can be reused; keep it in a
  Secret, not in the overlay.
- **Old deploy automation.** Disable any CI job that still runs `docker compose` against the machine.

## Known issues seen during the move

- **Insights cannot read ClickHouse.** `cce-insights-service` builds on Spring Boot 4 (`demo-dev-v5`) fail with "Unsupported
  Content-Encoding: lz4" against ClickHouse 26.5, which compresses HTTP responses by default. The workaround is a
  `users.d` file that sets `enable_http_compression` to 0 in the default profile. Remove it once the insights build is fixed.
- **Kafka UI under `/kafka-ui` answers 404.** Kafka UI is not configured for a sub-path.
