#!/usr/bin/env bash
# =============================================================================
# one-click-installer/lib/native/setup-postgres-kafka.sh — PostgreSQL & Kafka (KRaft), native via systemd.
# Run by 01-install-postgres-kafka.sh (install phase 6), which passes the passwords, versions and k3s CIDRs from the config
# and Infisical, then fixes Kafka's advertised listener. Re-run safe: it reuses what is installed and upgrades Kafka in
# place when KAFKA_VERSION is newer. (Was k8s/infrastructure/setup-prod-infra.sh.)
#
# By hand (normally not needed):
#   sudo env POSTGRES_PROD_PASSWORD=… bash one-click-installer/lib/native/setup-postgres-kafka.sh
# =============================================================================

set -euo pipefail

echo "=== CCE PROD Infrastructure Setup ==="
echo ""

# --- Configuration ---
# POSTGRES_DB/POSTGRES_USER are a fixed platform convention (same on every environment) —
# overridable via env for flexibility, but not meant to vary per env in practice.
POSTGRES_VERSION="${POSTGRES_VERSION:-16}"   # overridable (one-click config)
POSTGRES_DB="${POSTGRES_DB:-ccedb}"
POSTGRES_USER="${POSTGRES_USER:-admin}"
POSTGRES_PASSWORD="${POSTGRES_PROD_PASSWORD:?set POSTGRES_PROD_PASSWORD in the environment}"
POSTGRES_PORT=5432

KAFKA_VERSION="${KAFKA_VERSION:-3.9.2}"   # overridable (one-click config: KAFKA_VERSION; same default)
KAFKA_SCALA_VERSION="2.13"
KAFKA_PORT=9092
KAFKA_CONTROLLER_PORT=9094
KAFKA_HOME="/opt/kafka"
KAFKA_DATA_DIR="/var/lib/kafka/data"
KAFKA_LOG_DIR="/var/log/kafka"
KAFKA_USER="kafka"

# =============================================================================
# 1. PostgreSQL Installation
# =============================================================================
echo "[1/4] Installing PostgreSQL ${POSTGRES_VERSION}..."

# Add PostgreSQL APT repository
# The SERVER, not psql: a machine can have only the client (postgresql-client, e.g. left by a docker-compose setup),
# and taking psql for the server skipped the install — Infisical then failed with 'sudo: unknown user postgres'.
if ! compgen -G '/usr/lib/postgresql/*/bin/postgres' >/dev/null; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq gnupg2 lsb-release
    echo "deb http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" | \
        sudo tee /etc/apt/sources.list.d/pgdg.list
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | sudo gpg --dearmor --yes -o /etc/apt/trusted.gpg.d/postgresql.gpg
    sudo chmod 644 /etc/apt/trusted.gpg.d/postgresql.gpg   # apt verifies as _apt; under a restrictive umask gpg writes 0600
    sudo apt-get update -qq
    sudo apt-get install -y -qq postgresql-${POSTGRES_VERSION}
    echo "  PostgreSQL ${POSTGRES_VERSION} installed."
else
    echo "  PostgreSQL already installed, skipping."
fi

# Configure PostgreSQL
echo "[2/4] Configuring PostgreSQL..."

# Allow connections from k3s pod network (10.42.0.0/16) and localhost
PG_HBA="/etc/postgresql/${POSTGRES_VERSION}/main/pg_hba.conf"
PG_CONF="/etc/postgresql/${POSTGRES_VERSION}/main/postgresql.conf"

# Listen on all interfaces (needed for k3s pods to connect via host IP)
sudo sed -i "s/#listen_addresses = 'localhost'/listen_addresses = '*'/" "${PG_CONF}"
sudo sed -i "s/listen_addresses = 'localhost'/listen_addresses = '*'/" "${PG_CONF}"

# Add the k3s pod and service networks to pg_hba if not already present (K3S_CLUSTER_CIDR / K3S_SERVICE_CIDR when the cluster
# was created with other ranges; defaults are k3s's own).
for cidr in "${K3S_CLUSTER_CIDR:-10.42.0.0/16}" "${K3S_SERVICE_CIDR:-10.43.0.0/16}"; do
    if ! grep -qE "^host[[:space:]]+all[[:space:]]+all[[:space:]]+${cidr//./\\.}[[:space:]]" "${PG_HBA}"; then
        echo "host    all    all    ${cidr}    md5   # k3s pods/services" | sudo tee -a "${PG_HBA}"
    fi
done

# Restart PostgreSQL to apply config
sudo systemctl restart postgresql
sudo systemctl enable postgresql

# Create database and user
sudo -u postgres psql -tc "SELECT 1 FROM pg_roles WHERE rolname='${POSTGRES_USER}'" | grep -q 1 || \
    sudo -u postgres psql -c "CREATE USER ${POSTGRES_USER} WITH PASSWORD '${POSTGRES_PASSWORD}' CREATEDB;"
# Every run, re-apply the password so PostgreSQL follows POSTGRES_PASSWORD (what the services are given): it was only set on
# create, so rotating it left the services locked out. Passed as a psql variable on stdin (quoted by psql, not in argv).
printf "ALTER USER %s WITH PASSWORD :'pw';\n" "${POSTGRES_USER}" | sudo -u postgres psql -q -v ON_ERROR_STOP=1 -v pw="${POSTGRES_PASSWORD}" >/dev/null

sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='${POSTGRES_DB}'" | grep -q 1 || \
    sudo -u postgres psql -c "CREATE DATABASE ${POSTGRES_DB} OWNER ${POSTGRES_USER};"

echo "  PostgreSQL configured: port=${POSTGRES_PORT}, db=${POSTGRES_DB}, user=${POSTGRES_USER}"

# =============================================================================
# 2. Kafka Installation (KRaft mode — no Zookeeper)
# =============================================================================
echo "[3/4] Installing Kafka ${KAFKA_VERSION} (KRaft mode)..."

# Install Java if not present
if ! command -v java &>/dev/null; then
    sudo apt-get install -y -qq openjdk-17-jre-headless
fi

# Create kafka user
if ! id "${KAFKA_USER}" &>/dev/null; then
    sudo useradd -r -s /bin/false "${KAFKA_USER}"
fi

# Download a SHA-512-verified Kafka ${KAFKA_VERSION} tarball to /tmp (reused if already there and matching).
kafka_fetch() {
    KAFKA_TARBALL="kafka_${KAFKA_SCALA_VERSION}-${KAFKA_VERSION}.tgz"
    # downloads.apache.org (and dlcdn) only host CURRENT releases: once a newer Kafka ships, ${KAFKA_VERSION} is moved off them and
    # the old URL 404s — wget exit 8 — which silently broke every fresh install after 3.7.0 stopped being current. archive.apache.org
    # is permanent, so try it first; the others are fallbacks (they serve the newest release fastest).
    KAFKA_MIRRORS=(
        "https://archive.apache.org/dist/kafka/${KAFKA_VERSION}"
        "https://downloads.apache.org/kafka/${KAFKA_VERSION}"
        "https://dlcdn.apache.org/kafka/${KAFKA_VERSION}"
    )
    KAFKA_TGZ="/tmp/${KAFKA_TARBALL}"
    KAFKA_OK=""
    for base in "${KAFKA_MIRRORS[@]}"; do
        # Checksum first (tiny): a tarball already in /tmp that matches it is reused — archive.apache.org can take 20+ minutes.
        wget -q "${base}/${KAFKA_TARBALL}.sha512" -O "${KAFKA_TGZ}.sha512" || { echo "  (not available at ${base})"; rm -f "${KAFKA_TGZ}.sha512"; continue; }
        # Kafka's .sha512 is "<file>: AB12 CD34 …" (upper-case, space/newline-grouped). Normalise to a bare lowercase hex digest.
        expected="$(sed 's/^[^:]*://' "${KAFKA_TGZ}.sha512" | tr -d ' \n\r' | tr 'A-F' 'a-f')"
        if [ -s "${KAFKA_TGZ}" ] && [ -n "${expected}" ] && [ "$(sha512sum "${KAFKA_TGZ}" | cut -d' ' -f1)" = "${expected}" ]; then
            KAFKA_OK=1; echo "  reusing ${KAFKA_TGZ} (SHA-512 verified)"; break
        fi
        echo "  Downloading Kafka from ${base}/${KAFKA_TARBALL}..."
        if wget -q "${base}/${KAFKA_TARBALL}" -O "${KAFKA_TGZ}"; then
            actual="$(sha512sum "${KAFKA_TGZ}" | cut -d' ' -f1)"
            if [ -n "${expected}" ] && [ "${expected}" = "${actual}" ]; then KAFKA_OK=1; echo "  SHA-512 verified"; break; fi
            echo "  !! checksum MISMATCH from ${base} (expected ${expected:0:16}…, got ${actual:0:16}…) — trying next mirror"
        else
            echo "  (not available at ${base})"
        fi
        rm -f "${KAFKA_TGZ}" "${KAFKA_TGZ}.sha512"
    done
    [ -n "${KAFKA_OK}" ] || { echo "ERROR: could not download a verified Kafka ${KAFKA_VERSION} from any mirror"; exit 1; }
    rm -f "${KAFKA_TGZ}.sha512"
}

# The installed version, from the broker jar's name (libs/kafka_2.13-<version>.jar); empty when there is none.
# "|| true": with no Kafka yet, ls exits 2, and under set -e + pipefail that killed every fresh install right here.
kafka_installed_version() {
    { ls "${KAFKA_HOME}"/libs/kafka_*.jar 2>/dev/null || true; } | sed -nE 's#.*/kafka_[0-9.]+-([0-9]+\.[0-9]+\.[0-9]+)\.jar$#\1#p' | head -1
}

KAFKA_CURRENT="$(kafka_installed_version)"
if [ ! -d "${KAFKA_HOME}" ]; then
    kafka_fetch
    sudo mkdir -p "${KAFKA_HOME}"
    sudo tar -xzf "${KAFKA_TGZ}" -C "${KAFKA_HOME}" --strip-components=1
    rm -f "${KAFKA_TGZ}"
    sudo chown -R "${KAFKA_USER}:${KAFKA_USER}" "${KAFKA_HOME}"
    echo "  Kafka extracted to ${KAFKA_HOME}"
elif [ -n "${KAFKA_CURRENT}" ] && [ "${KAFKA_CURRENT}" != "${KAFKA_VERSION}" ] \
     && [ "$(printf '%s\n%s\n' "${KAFKA_CURRENT}" "${KAFKA_VERSION}" | sort -V | tail -1)" = "${KAFKA_VERSION}" ]; then
    # In-place upgrade to a newer KAFKA_VERSION (e.g. 3.7.0 -> 3.9.2 for CVE-2025-27817/-27818). Same layout, same data:
    # the data directory (${KAFKA_DATA_DIR}) is outside ${KAFKA_HOME} and is not touched. Kept from the old install: config/
    # (server, Connect, log4j), .cluster-id (it must match the data dir's meta.properties) and connect-plugins/ (Debezium).
    # Kafka and Kafka Connect are down for about a minute; Connect is started again by 03-install-kafka-connect.sh.
    # metadata.version is NOT finalized, so going back is possible: stop kafka, put ${KAFKA_HOME}-${KAFKA_CURRENT} back.
    echo "  Upgrading Kafka ${KAFKA_CURRENT} -> ${KAFKA_VERSION} in place"
    kafka_fetch
    sudo systemctl stop kafka-connect 2>/dev/null || true
    sudo systemctl stop kafka 2>/dev/null || true
    KAFKA_OLD="${KAFKA_HOME}-${KAFKA_CURRENT}"; [ -e "${KAFKA_OLD}" ] && KAFKA_OLD="${KAFKA_OLD}.$(date +%Y%m%d%H%M%S)"
    sudo mv "${KAFKA_HOME}" "${KAFKA_OLD}"
    sudo mkdir -p "${KAFKA_HOME}"
    sudo tar -xzf "${KAFKA_TGZ}" -C "${KAFKA_HOME}" --strip-components=1
    rm -f "${KAFKA_TGZ}"
    sudo cp -a "${KAFKA_OLD}/config/." "${KAFKA_HOME}/config/"
    [ -f "${KAFKA_OLD}/.cluster-id" ] && sudo cp -a "${KAFKA_OLD}/.cluster-id" "${KAFKA_HOME}/"
    [ -d "${KAFKA_OLD}/connect-plugins" ] && sudo cp -a "${KAFKA_OLD}/connect-plugins" "${KAFKA_HOME}/"
    sudo chown -R "${KAFKA_USER}:${KAFKA_USER}" "${KAFKA_HOME}"
    echo "  Kafka ${KAFKA_VERSION} installed; previous install kept at ${KAFKA_OLD} (rollback copy)"
else
    echo "  Kafka ${KAFKA_CURRENT:-?} already installed at ${KAFKA_HOME}, skipping download."
    [ -n "${KAFKA_CURRENT}" ] && [ "${KAFKA_CURRENT}" != "${KAFKA_VERSION}" ] \
        && echo "  NOTE: KAFKA_VERSION=${KAFKA_VERSION} is older than the installed ${KAFKA_CURRENT} — not downgrading." || true
fi

# Create data and log directories
sudo mkdir -p "${KAFKA_DATA_DIR}" "${KAFKA_LOG_DIR}"
sudo chown -R "${KAFKA_USER}:${KAFKA_USER}" "${KAFKA_DATA_DIR}" "${KAFKA_LOG_DIR}"

# Generate cluster ID if not exists
CLUSTER_ID_FILE="${KAFKA_HOME}/.cluster-id"
if [ ! -f "${CLUSTER_ID_FILE}" ]; then
    CLUSTER_ID=$(${KAFKA_HOME}/bin/kafka-storage.sh random-uuid)
    echo "${CLUSTER_ID}" | sudo tee "${CLUSTER_ID_FILE}"
    sudo chown "${KAFKA_USER}:${KAFKA_USER}" "${CLUSTER_ID_FILE}"
else
    CLUSTER_ID=$(cat "${CLUSTER_ID_FILE}")
fi

# Configure Kafka for KRaft mode
cat <<EOF | sudo tee "${KAFKA_HOME}/config/kraft/server.properties"
# KRaft mode configuration — PROD
node.id=1
process.roles=broker,controller
controller.quorum.voters=1@localhost:${KAFKA_CONTROLLER_PORT}

# Listeners
listeners=PLAINTEXT://0.0.0.0:${KAFKA_PORT},CONTROLLER://0.0.0.0:${KAFKA_CONTROLLER_PORT}
advertised.listeners=PLAINTEXT://localhost:${KAFKA_PORT}
listener.security.protocol.map=PLAINTEXT:PLAINTEXT,CONTROLLER:PLAINTEXT
controller.listener.names=CONTROLLER
inter.broker.listener.name=PLAINTEXT

# Log/data directories
log.dirs=${KAFKA_DATA_DIR}

# Topic defaults
num.partitions=3
default.replication.factor=1
offsets.topic.replication.factor=1
transaction.state.log.replication.factor=1
transaction.state.log.min.isr=1

# Auto-create topics
auto.create.topics.enable=true

# Single node: this process is broker AND controller, so the broker heartbeats to itself. With the 9 s default, a disk stall
# made the controller fence its own broker (a reference UAT, 2026-11-30 and 2026-12-01): every consumer group's coordinator moved,
# and one ClickHouse Kafka queue never re-joined. With no other broker to fail over to, a longer session only rides out the stall.
broker.session.timeout.ms=30000

# Retention
log.retention.hours=168
log.segment.bytes=1073741824
log.retention.check.interval.ms=300000

# Performance
num.network.threads=3
num.io.threads=8
socket.send.buffer.bytes=102400
socket.receive.buffer.bytes=102400
socket.request.max.bytes=104857600
EOF

sudo chown "${KAFKA_USER}:${KAFKA_USER}" "${KAFKA_HOME}/config/kraft/server.properties"

# Format storage if not already done
if [ ! -f "${KAFKA_DATA_DIR}/meta.properties" ]; then
    sudo -u "${KAFKA_USER}" ${KAFKA_HOME}/bin/kafka-storage.sh format \
        -t "${CLUSTER_ID}" \
        -c "${KAFKA_HOME}/config/kraft/server.properties"
fi

# Create systemd service
echo "[4/4] Creating systemd services..."

cat <<EOF | sudo tee /etc/systemd/system/kafka.service
[Unit]
Description=Apache Kafka (KRaft mode) — PROD
Documentation=https://kafka.apache.org
After=network.target

[Service]
Type=simple
User=${KAFKA_USER}
Group=${KAFKA_USER}
Environment="KAFKA_HEAP_OPTS=-Xmx1G -Xms1G"
Environment="KAFKA_LOG4J_OPTS=-Dlog4j.configuration=file:${KAFKA_HOME}/config/log4j.properties"
ExecStart=${KAFKA_HOME}/bin/kafka-server-start.sh ${KAFKA_HOME}/config/kraft/server.properties
ExecStop=${KAFKA_HOME}/bin/kafka-server-stop.sh
Restart=on-failure
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable kafka
sudo systemctl start kafka

echo ""
echo "=== Setup Complete ==="
echo ""
echo "PostgreSQL:"
echo "  Status:   sudo systemctl status postgresql"
echo "  Port:     ${POSTGRES_PORT}"
echo "  Database: ${POSTGRES_DB}"
echo "  User:     ${POSTGRES_USER}"
echo "  Connect:  psql -h localhost -p ${POSTGRES_PORT} -U ${POSTGRES_USER} -d ${POSTGRES_DB}"
echo ""
echo "Kafka:"
echo "  Status:   sudo systemctl status kafka"
echo "  Port:     ${KAFKA_PORT}"
echo "  Topics:   ${KAFKA_HOME}/bin/kafka-topics.sh --list --bootstrap-server localhost:${KAFKA_PORT}"
echo ""
echo "Firewall: Ensure ports ${POSTGRES_PORT} and ${KAFKA_PORT} are accessible from k3s pod network (${K3S_CLUSTER_CIDR:-10.42.0.0/16})"
