#!/usr/bin/env bash
set -Eeuo pipefail

VENV="/opt/cms-venv"
CMS_CONFIG="/usr/local/etc/cms.conf"
RANKING_CONFIG="/usr/local/etc/cms_ranking.toml"
PROCTOR_SCRIPT="/opt/lcoj-cms/proctor-hub/proctor_server.py"
LOG_DIR="/var/log/cms"
CMS_FILE_LOG_DIR="/var/local/log/cms"
EVIDENCE_DIR="$CMS_FILE_LOG_DIR/proctor_evidence"
ISOLATE_BIN="/usr/local/bin/isolate"
ACTION="${1:-}"
CONTEST_ID="${2:-}"

if [[ ! -d "$VENV" ]]; then
    echo "ERROR: CMS virtualenv was not found at $VENV." >&2
    exit 1
fi
SERVICE_UID="$(stat -c '%u' "$VENV")"
SERVICE_USER="$(getent passwd "$SERVICE_UID" | cut -d: -f1)"
if [[ -z "$SERVICE_USER" ]]; then
    echo "ERROR: the CMS virtualenv owner has no matching system account." >&2
    exit 1
fi
SERVICE_GROUP="$(id -gn "$SERVICE_USER")"

as_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

as_service_user() {
    if [[ "$(id -u)" -eq "$SERVICE_UID" ]]; then
        "$@"
    elif [[ "$(id -u)" -eq 0 ]]; then
        runuser -u "$SERVICE_USER" -- "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo -u "$SERVICE_USER" -- "$@"
    else
        echo "ERROR: run this as $SERVICE_USER or as root." >&2
        return 1
    fi
}

process_exists() {
    "$VENV/bin/python" - "$1" "$SERVICE_UID" <<'PY'
import os
import sys
import psutil

wanted = sys.argv[1]
wanted_uid = int(sys.argv[2])
for process in psutil.process_iter(["cmdline", "uids"]):
    try:
        uids = process.info.get("uids")
        if uids is None or uids.real != wanted_uid:
            continue
        if any(os.path.basename(value) == wanted for value in process.info["cmdline"] or []):
            raise SystemExit(0)
    except (psutil.NoSuchProcess, psutil.AccessDenied):
        continue
raise SystemExit(1)
PY
}

start_one() {
    local process_name="$1"
    local log_name="$2"
    shift 2
    local log_path="$LOG_DIR/$log_name"
    if process_exists "$process_name"; then
        echo "$process_name is already running."
        return
    fi
    as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 "$LOG_DIR"
    as_root touch "$log_path"
    as_root chown "$SERVICE_USER:$SERVICE_GROUP" "$log_path"
    as_root chmod 0640 "$log_path"
    (
        as_service_user nohup env CMS_CONFIG="$CMS_CONFIG" CMS_RANKING_CONFIG="$RANKING_CONFIG" "$@"
    ) >>"$log_path" 2>&1 </dev/null &
}

wait_for_port() {
    local port="$1"
    local timeout="$2"
    "$VENV/bin/python" - "$port" "$timeout" <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
deadline = time.time() + int(sys.argv[2])
while time.time() < deadline:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            raise SystemExit(0)
    except OSError:
        time.sleep(0.5)
raise SystemExit(1)
PY
}

verify_isolate_ready() {
    if [[ ! -x "$ISOLATE_BIN" ]]; then
        echo "ERROR: Isolate is not installed at $ISOLATE_BIN." >&2
        exit 1
    fi
    if [[ ! -f /sys/fs/cgroup/cgroup.controllers ]]; then
        echo "ERROR: CMS evaluation requires the cgroups v2 filesystem; /sys/fs/cgroup/cgroup.controllers is missing." >&2
        exit 1
    fi
    if [[ ! -d /run/systemd/system ]] || ! command -v systemctl >/dev/null 2>&1; then
        echo "ERROR: systemd is not running. On first WSL setup, run 'wsl --shutdown' and reopen Ubuntu after installing CMS." >&2
        exit 1
    fi
    as_root systemctl start isolate.service
    if ! as_root systemctl is-active --quiet isolate.service; then
        echo "ERROR: isolate.service is not active; inspect 'journalctl -u isolate.service'." >&2
        exit 1
    fi
    as_root "$ISOLATE_BIN" --check-config
    local cg_root
    cg_root="$(as_root "$ISOLATE_BIN" --print-cg-root)"
    if [[ "$cg_root" != /sys/fs/cgroup/* || \
          ! -d "$cg_root" || ! -f "$cg_root/cgroup.controllers" ]]; then
        echo "ERROR: Isolate did not resolve a delegated cgroups v2 root (got '$cg_root')." >&2
        exit 1
    fi

    # CMS Worker uses Isolate as the unprivileged CMS user. Exercise the
    # setuid binary, subuid mappings, and delegated cgroup before launching CMS.
    if ! as_service_user "$ISOLATE_BIN" --box-id=0 --cg --init; then
        echo "ERROR: Isolate could not initialize a cgroup sandbox as $SERVICE_USER." >&2
        exit 1
    fi
    if ! as_service_user "$ISOLATE_BIN" --box-id=0 --cg --run -- /bin/true; then
        as_service_user "$ISOLATE_BIN" --box-id=0 --cg --cleanup || true
        echo "ERROR: Isolate could not execute a test command as $SERVICE_USER." >&2
        exit 1
    fi
    as_service_user "$ISOLATE_BIN" --box-id=0 --cg --cleanup
    echo "Isolate cgroups v2 sandbox check passed ($cg_root)."
}

link_cms_logs() {
    local service
    for service in EvaluationService Worker Checker ScoringService ResourceService; do
        as_root ln -sfn "$CMS_FILE_LOG_DIR/${service}-0/last.log" \
            "$CMS_FILE_LOG_DIR/${service}.log"
    done
}

start_stack() {
    if [[ ! "$CONTEST_ID" =~ ^[0-9]+$ ]] || [[ "$CONTEST_ID" -lt 1 ]]; then
        echo "ERROR: pass a positive CMS contest id to start." >&2
        exit 2
    fi
    if [[ ! -x "$VENV/bin/cmsResourceService" || ! -f "$PROCTOR_SCRIPT" ]]; then
        echo "ERROR: CMS is not installed at the expected paths. Run install_cms.sh first." >&2
        exit 1
    fi
    if [[ ! -f "$CMS_CONFIG" || ! -f "$RANKING_CONFIG" ]]; then
        echo "ERROR: CMS configuration files are missing." >&2
        exit 1
    fi
    as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 \
        "$LOG_DIR" "$CMS_FILE_LOG_DIR" "$EVIDENCE_DIR"
    verify_isolate_ready
    link_cms_logs
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        as_root systemctl start postgresql || as_root service postgresql start
    else
        as_root service postgresql start
    fi

    start_one cmsLogService logservice.log "$VENV/bin/cmsLogService"
    if ! wait_for_port 29000 30; then
        echo "ERROR: LogService did not open port 29000." >&2
        exit 1
    fi
    start_one cmsResourceService resourceservice.log "$VENV/bin/cmsResourceService" -a "$CONTEST_ID"
    start_one cmsRankingWebServer ranking.log "$VENV/bin/cmsRankingWebServer"
    start_one proctor_server.py proctor.log "$VENV/bin/python" "$PROCTOR_SCRIPT" \
        --host 0.0.0.0 --port 8891 --data-dir "$EVIDENCE_DIR" \
        --log-file /var/local/log/cms/proctor-hub.log

    local failed=0
    for port in 8888 8889 8890 8891; do
        if ! wait_for_port "$port" 90; then
            echo "ERROR: no service opened port $port within 90 seconds." >&2
            failed=1
        fi
    done
    if [[ "$failed" -ne 0 ]]; then
        echo "Review $LOG_DIR before retrying." >&2
        exit 1
    fi
    echo "CMS services are ready for contest $CONTEST_ID."
    echo "Contestant site: port 8888; admin site: port 8889 (loopback only); ranking: port 8890; proctor: port 8891."
}

stop_stack() {
    if [[ ! -x "$VENV/bin/python" ]]; then
        echo "ERROR: CMS Python was not found at $VENV/bin/python." >&2
        exit 1
    fi
    "$VENV/bin/python" - "$SERVICE_UID" <<'PY'
import os
import signal
import sys
import psutil

service_order = [
    "cmsResourceService",
    "cmsAdminWebServer",
    "cmsContestWebServer",
    "cmsWorker",
    "cmsEvaluationService",
    "cmsChecker",
    "cmsScoringService",
    "cmsProxyService",
    "cmsLogService",
    "cmsRankingWebServer",
    "proctor_server.py",
]
uid = int(sys.argv[1])

def matching(name):
    found = []
    for process in psutil.process_iter(["cmdline", "uids"]):
        try:
            process_uids = process.info.get("uids")
            if process_uids is None or process_uids.real != uid:
                continue
            if any(os.path.basename(value) == name for value in process.info["cmdline"] or []):
                found.append(process)
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            continue
    return found

for name in service_order:
    processes = matching(name)
    if not processes:
        continue
    for process in processes:
        try:
            process.send_signal(signal.SIGTERM)
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            pass
    _gone, alive = psutil.wait_procs(processes, timeout=12)
    for process in alive:
        try:
            process.kill()
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            pass
    if alive:
        psutil.wait_procs(alive, timeout=3)
    print("Stopped " + name)
PY
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        as_root systemctl stop postgresql
    else
        as_root service postgresql stop
    fi
    echo "CMS processes stopped and PostgreSQL shutdown requested."
}

case "$ACTION" in
    start)
        start_stack
        ;;
    stop)
        stop_stack
        ;;
    *)
        echo "Usage: $0 start <contest-id> | stop" >&2
        exit 2
        ;;
esac
