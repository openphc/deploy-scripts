#!/usr/bin/env bash
# one-click-installer/lib/native/ch-kafka-watchdog.sh [check|install|uninstall]
#
# Re-attaches a ClickHouse Kafka-engine queue that has lost its partition assignment and does not get it back.
#
# Why: when the broker drops a consumer, e.g. after the single-node broker was briefly fenced by its own controller during
# a disk stall, ClickHouse's Kafka engine can stay in "Can't get assignment. Will keep trying." for good. Its rows then never
# reach ClickHouse, although Postgres, Debezium and the topic are fine. On a reference UAT this hit cce_analytics.step_instances_queue
# on 2026-11-30, and Insights showed every new patient with 0/0 steps for two days. DETACH + ATTACH of the queue fixes it.
# The consumer group keeps its committed offset, so the queue resumes where it stopped and nothing is lost while the topic
# still holds the messages (7-day retention).
#
#   check      (default; run by cce-ch-kafka-watchdog.timer every 2 minutes)
#              A queue counts as stuck when ALL of these hold on two checks in a row:
#                - it is a Kafka-engine table in CH_DATABASE that a materialized view reads from (a queue whose view was
#                  detached on purpose is left alone, and so is a detached queue);
#                - none of its consumers has a partition assigned (a healthy queue always has its partition, idle or not);
#                - every topic it reads exists (a topic Debezium has not created yet is not a fault).
#              Kafka is asked for the topic list only when some queue is unassigned, and nothing is re-attached when that
#              list cannot be read (Kafka down: every queue is unassigned, and re-attaching would not help).
#              A queue this script detached but could not attach again is retried on every run; the run then exits 1, so
#              the unit shows as failed.
#   install    (root) copy this script to /usr/local/lib/cce/, write /etc/cce/ch-kafka-watchdog.env from the variables
#              below, install and start cce-ch-kafka-watchdog.{service,timer}. Re-run safe. Called by 04-data-pipeline.sh.
#   uninstall  (root) stop and remove the timer, the service and the copied script.
#
# Settings (environment, or /etc/cce/ch-kafka-watchdog.env): CH_TCP_PORT (9000), CH_DATABASE (cce_analytics),
# KAFKA_HOME (/opt/kafka), KAFKA_BOOTSTRAP (localhost:9092). ClickHouse is reached as its "default" user over the
# loopback (02-install-clickhouse.sh confines that user to it).
#
# Log: journalctl -u cce-ch-kafka-watchdog. Pause: systemctl stop cce-ch-kafka-watchdog.timer.
set -euo pipefail

CONF=/etc/cce/ch-kafka-watchdog.env
[ -r "$CONF" ] && . "$CONF"
CH_TCP_PORT="${CH_TCP_PORT:-9000}"
CH_DATABASE="${CH_DATABASE:-cce_analytics}"
KAFKA_HOME="${KAFKA_HOME:-/opt/kafka}"
KAFKA_BOOTSTRAP="${KAFKA_BOOTSTRAP:-localhost:9092}"
UNIT=cce-ch-kafka-watchdog
INSTALLED=/usr/local/lib/cce/ch-kafka-watchdog.sh

ch() { clickhouse-client --port "$CH_TCP_PORT" --param_db="$CH_DATABASE" "$@"; }
log() { echo "ch-kafka-watchdog: $*"; }

table_attached() {
  [ "$(ch -q "SELECT count() FROM system.tables WHERE database = {db:String} AND name = {t:String}" --param_t="$1")" = 1 ]
}

# Attach every queue listed in $STATE/detached that is not attached yet; keep the ones that still fail. Returns 1 if any is left.
attach_pending() {
  local f="$STATE/detached" left="" t ok
  [ -s "$f" ] || return 0
  for t in $(sort -u "$f"); do
    if table_attached "$t"; then continue; fi
    ok=0
    for _ in 1 2 3; do
      if ch -q "ATTACH TABLE \`$CH_DATABASE\`.\`$t\`" 2>&1; then ok=1; break; fi
      sleep 2
    done
    if [ "$ok" = 1 ]; then log "attached $CH_DATABASE.$t"; else log "ERROR: could not attach $CH_DATABASE.$t again — attach it by hand"; left="$left $t"; fi
  done
  if [ -n "$left" ]; then printf '%s\n' $left > "$f"; return 1; fi
  rm -f "$f"
}

reattach() {
  local t="$1"
  echo "$t" >> "$STATE/detached"   # recorded first, so a failed ATTACH is retried on the next run
  if ! ch -q "DETACH TABLE \`$CH_DATABASE\`.\`$t\`" 2>&1; then
    log "ERROR: DETACH of $CH_DATABASE.$t failed"; attach_pending; return 1
  fi
  attach_pending
}

check() {
  STATE="${STATE_DIRECTORY:-/var/lib/$UNIT}"
  mkdir -p "$STATE"
  local rc=0
  attach_pending || rc=1

  # name <TAB> topics (space-separated) <TAB> partitions assigned across the table's consumers
  local rows
  rows="$(ch --format TSV -q "
    SELECT t.name,
           arrayStringConcat(arrayMap(x -> trimBoth(x),
             splitByChar(',', extract(t.engine_full, 'kafka_topic_list\\\\s*=\\\\s*''([^'']+)'''))), ' '),
           c.assigned
    FROM system.tables AS t
    LEFT JOIN (SELECT table, sum(length(assignments.topic)) AS assigned
               FROM system.kafka_consumers WHERE database = {db:String} GROUP BY table) AS c ON c.table = t.name
    WHERE t.database = {db:String} AND t.engine = 'Kafka' AND notEmpty(t.dependencies_table)
    ORDER BY t.name")"

  local unassigned
  unassigned="$(printf '%s\n' "$rows" | awk -F'\t' 'NF == 3 && $3 == 0')"
  if [ -z "$unassigned" ]; then rm -f "$STATE/suspects"; return "$rc"; fi

  local existing
  if ! existing="$("$KAFKA_HOME/bin/kafka-topics.sh" --bootstrap-server "$KAFKA_BOOTSTRAP" --list 2>/dev/null)"; then
    log "Kafka at $KAFKA_BOOTSTRAP did not answer the topic list; nothing re-attached this run"
    return "$rc"
  fi

  local name topics tp missing new_suspects=""
  while IFS=$'\t' read -r name topics _; do
    [ -n "$name" ] || continue
    missing=0
    for tp in $topics; do printf '%s\n' "$existing" | grep -qxF -- "$tp" || missing=1; done
    [ -n "$topics" ] && [ "$missing" = 0 ] || continue
    if [ -f "$STATE/suspects" ] && grep -qxF -- "$name" "$STATE/suspects"; then
      log "$CH_DATABASE.$name has had no partition of '$topics' for two checks — re-attaching it"
      reattach "$name" || rc=1
    else
      log "$CH_DATABASE.$name has no partition of '$topics' assigned; re-attaching it if that is still so on the next check"
      new_suspects="$new_suspects $name"
    fi
  done <<< "$unassigned"
  if [ -n "$new_suspects" ]; then printf '%s\n' $new_suspects > "$STATE/suspects"; else rm -f "$STATE/suspects"; fi
  return "$rc"
}

install_units() {
  [ "$(id -u)" = 0 ] || { echo "install: run as root" >&2; exit 1; }
  local src; src="$(readlink -f "${BASH_SOURCE[0]}")"
  install -d -m 755 /usr/local/lib/cce /etc/cce
  [ "$src" = "$INSTALLED" ] || install -m 755 "$src" "$INSTALLED"
  cat > "$CONF" <<EOF
# Written by ch-kafka-watchdog.sh install (one-click-installer 04-data-pipeline.sh); re-written on every install run.
CH_TCP_PORT=$CH_TCP_PORT
CH_DATABASE=$CH_DATABASE
KAFKA_HOME=$KAFKA_HOME
KAFKA_BOOTSTRAP=$KAFKA_BOOTSTRAP
EOF
  chmod 644 "$CONF"
  cat > "/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=CCE: re-attach ClickHouse Kafka queues that lost their partition assignment
Documentation=file://$INSTALLED
After=clickhouse-server.service kafka.service

[Service]
Type=oneshot
ExecStart=$INSTALLED check
DynamicUser=yes
StateDirectory=$UNIT
Environment=HOME=/var/lib/$UNIT
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
TimeoutStartSec=120
EOF
  cat > "/etc/systemd/system/$UNIT.timer" <<EOF
[Unit]
Description=CCE: check ClickHouse Kafka queue assignments every 2 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=2min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$UNIT.timer" >/dev/null 2>&1
  echo "  $UNIT.timer: $(systemctl is-active "$UNIT.timer") (every 2 min; log: journalctl -u $UNIT)"
}

uninstall_units() {
  [ "$(id -u)" = 0 ] || { echo "uninstall: run as root" >&2; exit 1; }
  systemctl disable --now "$UNIT.timer" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$UNIT.service" "/etc/systemd/system/$UNIT.timer" "$INSTALLED" "$CONF"
  systemctl daemon-reload
  echo "  $UNIT removed"
}

case "${1:-check}" in
  check) check ;;
  install) install_units ;;
  uninstall) uninstall_units ;;
  *) echo "usage: $0 [check|install|uninstall]" >&2; exit 2 ;;
esac
