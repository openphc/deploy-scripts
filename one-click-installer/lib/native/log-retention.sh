#!/usr/bin/env bash
# one-click-installer/lib/native/log-retention.sh [run|install|uninstall]
#
# Keeps LOG_RETENTION_DAYS (default 15) days of logs on the machine.
#
#   run        (default; daily, by cce-log-retention.timer) removes what is older than LOG_RETENTION_DAYS:
#                - ROTATED log files only (a file being written is never touched):
#                    /var/log/clickhouse-server   clickhouse-server.log.N.gz, clickhouse-server.err.log.N.gz, …
#                    $KAFKA_HOME/logs             server.log.YYYY-MM-DD-HH, connect.log.…, controller.log.…, GC logs .N
#                                                 (Kafka and Connect roll these every hour and never delete them)
#                    /var/log/postgresql          postgresql-*.log.N[.gz] (logrotate keeps 10 weeks)
#                    /var/log/infisical-core      svlogd's rotated @*.s files
#                - the systemd journal (journalctl --vacuum-time), on top of MaxRetentionSec in the journald drop-in;
#                - ClickHouse system log tables that ClickHouse renamed to <name>_<N> (system.text_log_0, …) when their
#                  TTL changed, once their newest row is older than LOG_RETENTION_DAYS. The live tables have a TTL
#                  (02-install-clickhouse.sh) and ClickHouse expires their rows itself.
#              Each removal is logged: journalctl -u cce-log-retention.
#   install    (root) copy this script to /usr/local/lib/cce/, write /etc/cce/log-retention.env, the journald drop-in
#              (MaxRetentionSec) and cce-log-retention.{service,timer}; run once. Re-run safe. Called by install-all.sh.
#   uninstall  (root) remove the timer, the service, the drop-in and the copied script.
#
# Not covered here, already bounded: k3s container logs (kubelet keeps 5 × 10 MiB per container) and the OS logs under
# /var/log managed by logrotate (syslog, auth, ufw, …: weeks, not months).
#
# Settings (environment, or /etc/cce/log-retention.env): LOG_RETENTION_DAYS (15), CH_TCP_PORT (9000), KAFKA_HOME (/opt/kafka).
set -euo pipefail

CONF=/etc/cce/log-retention.env
[ -r "$CONF" ] && . "$CONF"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-15}"
CH_TCP_PORT="${CH_TCP_PORT:-9000}"
KAFKA_HOME="${KAFKA_HOME:-/opt/kafka}"
UNIT=cce-log-retention
INSTALLED=/usr/local/lib/cce/log-retention.sh
JOURNALD_DROPIN=/etc/systemd/journald.conf.d/cce-log-retention.conf

[[ "$LOG_RETENTION_DAYS" =~ ^[1-9][0-9]*$ ]] || { echo "LOG_RETENTION_DAYS must be a whole number of days, 1 or more" >&2; exit 2; }
log() { echo "log-retention: $*"; }

# prune <dir> <find name/regex args...>: delete matching regular files last modified more than LOG_RETENTION_DAYS ago
prune() {
  local dir="$1"; shift
  [ -d "$dir" ] || return 0
  local n
  n="$(find "$dir" -regextype posix-extended -type f \( "$@" \) -mmin +$((LOG_RETENTION_DAYS * 1440)) -print -delete | wc -l)"
  [ "$n" = 0 ] || log "removed $n rotated file(s) older than ${LOG_RETENTION_DAYS} days from $dir"
}

run() {
  prune /var/log/clickhouse-server -name 'clickhouse-server*.log.*'
  prune "$KAFKA_HOME/logs" -regex '.*\.log\.[0-9]{4}-[0-9]{2}-[0-9]{2}(-[0-9]{2})?' -o -regex '.*-gc\.log\.[0-9]+'
  prune /var/log/postgresql -name '*.log.*'
  prune /var/log/infisical-core -name '@*.s'

  if command -v journalctl >/dev/null 2>&1; then
    journalctl --vacuum-time="${LOG_RETENTION_DAYS}d" 2>&1 | grep -E '^(Deleted|Vacuuming done)' | tail -1 | sed 's/^/log-retention: journal: /' || true
  fi

  # Renamed ClickHouse system log tables (<log>_<N>) whose rows have all aged out.
  if command -v clickhouse-client >/dev/null 2>&1 && clickhouse-client --port "$CH_TCP_PORT" -q "SELECT 1" >/dev/null 2>&1; then
    local t col newest
    ch() { clickhouse-client --port "$CH_TCP_PORT" "$@"; }
    for t in $(ch -q "
        SELECT name FROM system.tables
        WHERE database = 'system' AND match(name, '^[a-z_]+_log_[0-9]+$') AND engine LIKE '%MergeTree'"); do
      col="$(ch -q "SELECT name FROM system.columns WHERE database = 'system' AND table = '$t'
                    AND name IN ('event_date', 'finish_date') ORDER BY name = 'event_date' DESC LIMIT 1")"
      [ -n "$col" ] || continue
      newest="$(ch -q "SELECT toString(max($col)) FROM system.\`$t\`")"   # an empty table gives 1970-01-01
      [ -n "$newest" ] || continue
      if [ "$newest" \< "$(date -u -d "-${LOG_RETENTION_DAYS} days" +%F)" ]; then
        clickhouse-client --port "$CH_TCP_PORT" -q "DROP TABLE system.\`$t\` SYNC" \
          && log "dropped ClickHouse system.$t (renamed old system log, newest row $newest)"
      fi
    done
  fi
}

install_units() {
  [ "$(id -u)" = 0 ] || { echo "install: run as root" >&2; exit 1; }
  local src; src="$(readlink -f "${BASH_SOURCE[0]}")"
  install -d -m 755 /usr/local/lib/cce /etc/cce /etc/systemd/journald.conf.d
  [ "$src" = "$INSTALLED" ] || install -m 755 "$src" "$INSTALLED"
  cat > "$CONF" <<EOF
# Written by log-retention.sh install (one-click-installer install-all.sh); re-written on every install run.
LOG_RETENTION_DAYS=$LOG_RETENTION_DAYS
CH_TCP_PORT=$CH_TCP_PORT
KAFKA_HOME=$KAFKA_HOME
EOF
  chmod 644 "$CONF"
  local dropin
  dropin="$(printf '# Written by one-click-installer log-retention.sh (LOG_RETENTION_DAYS).\n[Journal]\nMaxRetentionSec=%sday\n' "$LOG_RETENTION_DAYS")"
  if [ "$(cat "$JOURNALD_DROPIN" 2>/dev/null)" != "$dropin" ]; then
    printf '%s\n' "$dropin" > "$JOURNALD_DROPIN"
    systemctl restart systemd-journald
  fi
  cat > "/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=CCE: remove logs older than LOG_RETENTION_DAYS (rotated log files, journal, old ClickHouse system log tables)
Documentation=file://$INSTALLED

[Service]
Type=oneshot
ExecStart=$INSTALLED run
Nice=10
IOSchedulingClass=idle
EOF
  cat > "/etc/systemd/system/$UNIT.timer" <<EOF
[Unit]
Description=CCE: daily log retention

[Timer]
OnCalendar=daily
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$UNIT.timer" >/dev/null 2>&1
  systemctl start "$UNIT.service" || true
  echo "  $UNIT.timer: $(systemctl is-active "$UNIT.timer") (daily, ${LOG_RETENTION_DAYS} days kept; log: journalctl -u $UNIT)"
}

uninstall_units() {
  [ "$(id -u)" = 0 ] || { echo "uninstall: run as root" >&2; exit 1; }
  systemctl disable --now "$UNIT.timer" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$UNIT.service" "/etc/systemd/system/$UNIT.timer" "$INSTALLED" "$CONF"
  if [ -f "$JOURNALD_DROPIN" ]; then rm -f "$JOURNALD_DROPIN"; systemctl restart systemd-journald; fi
  systemctl daemon-reload
  echo "  $UNIT removed"
}

case "${1:-run}" in
  run) run ;;
  install) install_units ;;
  uninstall) uninstall_units ;;
  *) echo "usage: $0 [run|install|uninstall]" >&2; exit 2 ;;
esac
