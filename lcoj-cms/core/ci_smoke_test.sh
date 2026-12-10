#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
VENV_PATH="${CMS_VENV:-/opt/cms-venv}"
CMS_CONFIG_PATH="${CMS_CONFIG:-/usr/local/etc/cms.conf}"

if [[ ! -x "$VENV_PATH/bin/python" || ! -f "$CMS_CONFIG_PATH" ]]; then
    echo "ERROR: Run install_cms.sh before the CMS smoke test." >&2
    exit 1
fi
export CMS_CONFIG="$CMS_CONFIG_PATH"
export PATH="$VENV_PATH/bin:$PATH"

report_smoke_error() {
    local status="$1"
    local line="$2"
    local command="$3"
    command="${command//$'\n'/ }"
    printf '::error title=CMS smoke command failed::line %s; exit %s; command: %s\n' \
        "$line" "$status" "$command"
    return "$status"
}
trap 'report_smoke_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

CMS_LOG_DIR="/var/local/log/cms"
dump_scoring_timeout_diagnostics() {
    local service log_path
    echo "===== scoring timeout diagnostics: CMS service logs (last 80 lines) =====" >&2
    for service in EvaluationService Worker Checker ScoringService ResourceService; do
        log_path="$CMS_LOG_DIR/$service.log"
        echo "===== $log_path =====" >&2
        if [[ -r "$log_path" ]]; then
            tail -n 80 -- "$log_path" >&2 || true
        else
            echo "[missing or unreadable: $log_path]" >&2
        fi
    done
    echo "===== /var/log/cms launch output (last 80 lines) =====" >&2
    for log_path in /var/log/cms/resourceservice.log /var/log/cms/logservice.log; do
        if [[ -r "$log_path" ]]; then
            echo "===== $log_path =====" >&2
            tail -n 80 -- "$log_path" >&2 || true
        fi
    done
    echo "===== ps aux | grep cms =====" >&2
    ps aux | grep cms >&2 || true
}

WORK_DIR="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lcoj-cms-smoke.XXXXXX")"
trap 'rm -rf -- "$WORK_DIR"' EXIT

CONTEST_NAME="lcoj_ci_$(date +%s)_$$"
TASK_NAME="S$(date +%s)"
USER_PREFIX="C$(date +%s)"
THEMIS_SOURCE="$WORK_DIR/themis"
TASK_OUTPUT="$WORK_DIR/task"
RESULTS_CSV="$WORK_DIR/results.csv"
RESULTS_XLSX="$WORK_DIR/results.xlsx"
CREDENTIALS_PDF="$WORK_DIR/credentials.pdf"
BRAND_ROOT="$WORK_DIR/brandroot"

mkdir -p "$WORK_DIR/contest" "$THEMIS_SOURCE" "$BRAND_ROOT/cmsranking"
cp -a "$REPO_ROOT/cmsranking/static" "$BRAND_ROOT/cmsranking/"
python3 - "$WORK_DIR/school-logo.png" <<'PY'
from pathlib import Path
import struct
import sys
import zlib


def chunk(name, payload):
    body = name + payload
    return struct.pack(">I", len(payload)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(b"\x00\x24\x68\x9a\xff"))
png += chunk(b"IEND", b"")
Path(sys.argv[1]).write_bytes(png)
PY
python3 "$REPO_ROOT/lcoj-cms/core/brand_dashboard.py" \
    --repo-root "$BRAND_ROOT" \
    --logo "$WORK_DIR/school-logo.png" \
    --title "LCOJ CMS smoke test" \
    --top-k 4
python3 - "$BRAND_ROOT/cmsranking/static" <<'PY'
from pathlib import Path
import sys

static = Path(sys.argv[1])
page = (static / "Ranking.html").read_text(encoding="utf-8")
css = (static / "Ranking.css").read_text(encoding="utf-8")
if "LCOJ CMS smoke test" not in page or "var topK = 4;" not in page:
    raise SystemExit("Ranking title or Top K branding was not applied.")
if "school_logo.png" not in page or "height: 48px;" not in css or "width: auto;" not in css:
    raise SystemExit("Ranking logo path or aspect-ratio styling was not applied.")
print("Ranking branding and Top K checks passed.")
PY

cat >"$WORK_DIR/contest/contest.yaml" <<YAML
name: "$CONTEST_NAME"
description: "LCOJ CMS continuous integration smoke contest"
languages:
  - "C++17 / g++"
tasks: []
token_mode: disabled
YAML

"$VENV_PATH/bin/cmsImportContest" -y --loader italy_yaml "$WORK_DIR/contest"
CONTEST_ID="$("$VENV_PATH/bin/python" - "$CONTEST_NAME" <<'PY'
import sys
from cms.db import Contest, SessionGen

with SessionGen() as session:
    contest = session.query(Contest).filter(Contest.name == sys.argv[1]).one()
    print(contest.id)
PY
)"
echo "Created smoke contest id $CONTEST_ID."

printf '21\n' >"$THEMIS_SOURCE/01.INP"
printf '42\n' >"$THEMIS_SOURCE/01.OUT"
printf '9\n' >"$THEMIS_SOURCE/02.INP"
printf '18\n' >"$THEMIS_SOURCE/02.OUT"
python3 "$REPO_ROOT/lcoj-cms/teacher-tools/themis2cms.py" \
    "$THEMIS_SOURCE" \
    --output "$TASK_OUTPUT" \
    --contest-id "$CONTEST_ID" \
    --task-name "$TASK_NAME" \
    --title "LCOJ CI Smoke Task" \
    --file-stem "$TASK_NAME" \
    --time-limit 3 \
    --memory-limit 256 \
    --cms-import-task "$VENV_PATH/bin/cmsImportTask"

"$VENV_PATH/bin/python" "$REPO_ROOT/lcoj-cms/teacher-tools/gen_accounts.py" \
    --count 5 \
    --contest-id "$CONTEST_ID" \
    --prefix "$USER_PREFIX" \
    --pdf-out "$CREDENTIALS_PDF" \
    --contest-name "$CONTEST_NAME" \
    --server-ip 127.0.0.1 \
    --config "$CMS_CONFIG_PATH" \
    --cms-import-user "$VENV_PATH/bin/cmsImportUser"

"$VENV_PATH/bin/python" - "$CREDENTIALS_PDF" <<'PY'
from pathlib import Path
import sys

pdf = Path(sys.argv[1]).read_bytes()
if not pdf.startswith(b"%PDF-") or len(pdf) < 1000:
    raise SystemExit("The account utility did not produce a valid-looking PDF.")
print("A4 account-card PDF was generated.")
PY

# ResourceService owns the configured CMS service lifecycle. Start the stack
# with this contest so it launches CWS, Checker, ScoringService,
# EvaluationService, Worker, and the other configured services before grading.
SERVICE_START_LOG="$WORK_DIR/service-start.log"
set +e
sudo bash "$SCRIPT_DIR/manage_services.sh" start "$CONTEST_ID" 2>&1 | tee "$SERVICE_START_LOG"
SERVICE_START_STATUS=${PIPESTATUS[0]}
set -e
if [[ "$SERVICE_START_STATUS" -ne 0 ]]; then
    SERVICE_START_DETAIL="$(tail -n 30 "$SERVICE_START_LOG" | tr '\n' ' ')"
    printf '::error title=CMS service startup failed::%s\n' "$SERVICE_START_DETAIL"
    exit "$SERVICE_START_STATUS"
fi
"$VENV_PATH/bin/python" <<'PY'
import time

from cms import ServiceCoord
from cms.db.filecacher import FileCacher
from cms.io import RemoteServiceClient

CORE_SERVICES = (
    "LogService",
    "ResourceService",
    "ScoringService",
    "Checker",
    "EvaluationService",
    "Worker",
)
DEADLINE = time.monotonic() + 150
last_error = "services have not been probed yet"


def rpc(service_name, method="echo", **kwargs):
    client = RemoteServiceClient(ServiceCoord(service_name, 0))
    client.connect()
    try:
        if not client.wait_for_connection(timeout=2):
            raise RuntimeError(f"{service_name} RPC connection timed out")
        return getattr(client, method)(**kwargs).get(timeout=5)
    finally:
        client.disconnect()


while time.monotonic() < DEADLINE:
    try:
        for name in CORE_SERVICES:
            if rpc(name, string="cms-smoke-ready") != "cms-smoke-ready":
                raise RuntimeError(f"{name} returned an invalid echo response")

        workers = rpc("EvaluationService", "workers_status")
        if not workers or not any(worker.get("connected") for worker in workers.values()):
            raise RuntimeError(f"EvaluationService has no connected worker: {workers!r}")
        queue = rpc("EvaluationService", "queue_status")
        if not isinstance(queue, list):
            raise RuntimeError(f"EvaluationService queue status is invalid: {queue!r}")

        # CMS has no separate TestFileCacher daemon; FileCacher is an
        # in-process DB-backed store used by ContestWebServer and Worker.
        # Verify its actual configured backend before inserting the submission.
        cacher = FileCacher()
        payload = b"lcoj-cms-file-cacher-smoke"
        digest = cacher.put_file_content(payload, "CI FileCacher readiness probe")
        if FileCacher().get_file_content(digest) != payload:
            raise RuntimeError("CMS FileCacher DB round-trip did not preserve bytes")

        print("CMS RPC readiness passed: " + ", ".join(CORE_SERVICES))
        print("EvaluationService queue RPC and connected Worker are ready.")
        print("CMS FileCacher DB round-trip passed (no separate TestFileCacher daemon).")
        break
    except Exception as error:
        last_error = f"{type(error).__name__}: {error}"
        time.sleep(2)
else:
    raise SystemExit("CMS services were not ready within 150 seconds: " + last_error)
PY


SOLUTION="$WORK_DIR/solution.cpp"
cat >"$SOLUTION" <<CPP
#include <cstdio>
#include <iostream>

int main() {
    std::freopen("${TASK_NAME}.INP", "r", stdin);
    std::freopen("${TASK_NAME}.OUT", "w", stdout);
    long long value;
    if (!(std::cin >> value)) return 1;
    std::cout << value * 2 << '\\n';
    return 0;
}
CPP

"$VENV_PATH/bin/cmsAddSubmission" \
    --contest-id "$CONTEST_ID" \
    --file "$TASK_NAME.%l:$SOLUTION" \
    --language "C++17 / g++" \
    "${USER_PREFIX}01" "$TASK_NAME"

SUBMISSION_ID="$("$VENV_PATH/bin/python" - "$CONTEST_ID" "$TASK_NAME" "${USER_PREFIX}01" <<'PY'
import sys
from cms.db import Participation, SessionGen, Submission, Task, User

contest_id = int(sys.argv[1])
task_name, username = sys.argv[2:]
with SessionGen() as session:
    task = session.query(Task).filter(
        Task.contest_id == contest_id, Task.name == task_name
    ).one()
    submission = (
        session.query(Submission)
        .join(Submission.participation)
        .join(Participation.user)
        .filter(Submission.task_id == task.id)
        .filter(User.username == username)
        .order_by(Submission.id.desc())
        .first()
    )
    if submission is None:
        raise SystemExit("cmsAddSubmission did not create a database row")
    print(submission.id)
PY
)"
"$VENV_PATH/bin/python" - "$SUBMISSION_ID" <<'PY'
import sys

from cms import ServiceCoord
from cms.io import RemoteServiceClient

submission_id = int(sys.argv[1])
client = RemoteServiceClient(ServiceCoord("EvaluationService", 0))
client.connect()
try:
    if not client.wait_for_connection(timeout=10):
        message = "EvaluationService did not accept new_submission RPC"
        print("::error title=EvaluationService notification failed::" + message)
        raise SystemExit(message)
    # cmsAddSubmission sends a best-effort notification. Confirm the RPC here
    # so a committed row cannot silently wait for the periodic database sweep.
    try:
        client.new_submission(submission_id=submission_id).get(timeout=30)
    except Exception as error:
        message = f"new_submission RPC failed: {type(error).__name__}: {error}"
        print("::error title=EvaluationService notification failed::" + message)
        raise
    print(f"EvaluationService acknowledged new_submission for {submission_id}.")
finally:
    client.disconnect()
PY

set +e
"$VENV_PATH/bin/python" - "$CONTEST_ID" "$TASK_NAME" "${USER_PREFIX}01" <<'PY'
import sys
import time
from cms.db import Contest, Participation, SessionGen, Submission, Task, User

contest_id = int(sys.argv[1])
task_name = sys.argv[2]
username = sys.argv[3]
deadline = time.monotonic() + 240
last_status = "no submission result yet"
while time.monotonic() < deadline:
    with SessionGen() as session:
        contest = session.query(Contest).filter(Contest.id == contest_id).one()
        task = session.query(Task).filter(
            Task.contest_id == contest_id, Task.name == task_name
        ).one()
        submission = (
            session.query(Submission)
            .join(Submission.participation)
            .join(Participation.user)
            .filter(Submission.task_id == task.id)
            .filter(User.username == username)
            .order_by(Submission.id.desc())
            .first()
        )
        if submission is not None:
            result = submission.get_result(task.active_dataset)
            if result is not None:
                last_status = (
                    f"status={result.get_status()} compilation={result.compilation_outcome} "
                    f"evaluation={result.evaluation_outcome} score={result.score}"
                )
                if result.scored():
                    if round(float(result.score), 2) != 100.0:
                        error_message = "Expected score 100.0, got " + last_status
                        print(error_message, file=sys.stderr)
                        print("::error title=CMS submission score incorrect::" + error_message)
                        raise SystemExit(1)
                    print("Freopen C++ submission scored 100.0.")
                    break
    time.sleep(2)
else:
    error_message = "Submission was not scored within 240 seconds: " + last_status
    print(error_message, file=sys.stderr)
    print("::error title=CMS submission scoring timeout::" + error_message)
    raise SystemExit(124)
PY
SCORE_STATUS=$?
set -e
if [[ "$SCORE_STATUS" -eq 124 ]]; then
    dump_scoring_timeout_diagnostics
    exit 1
elif [[ "$SCORE_STATUS" -ne 0 ]]; then
    echo "Scoring result poll failed with exit code $SCORE_STATUS." >&2
    exit "$SCORE_STATUS"
fi

EXPORT_LOG="$WORK_DIR/results-export.log"
set +e
"$VENV_PATH/bin/python" "$REPO_ROOT/lcoj-cms/teacher-tools/export_results.py" \
    --contest-id "$CONTEST_ID" \
    --top-k 4 \
    --csv-out "$RESULTS_CSV" \
    --xlsx-out "$RESULTS_XLSX" \
    --config "$CMS_CONFIG_PATH" 2>&1 | tee "$EXPORT_LOG"
EXPORT_STATUS=${PIPESTATUS[0]}
set -e
if [[ "$EXPORT_STATUS" -ne 0 ]]; then
    EXPORT_DETAIL="$(tail -n 30 "$EXPORT_LOG" | tr '\n' ' ')"
    printf '::error title=CMS results export failed::%s\n' "$EXPORT_DETAIL"
    exit "$EXPORT_STATUS"
fi

"$VENV_PATH/bin/python" - "$RESULTS_CSV" "$RESULTS_XLSX" <<'PY'
import csv
from pathlib import Path
import sys
from openpyxl import load_workbook

csv_path = Path(sys.argv[1])
xlsx_path = Path(sys.argv[2])
raw_csv = csv_path.read_bytes()
if not raw_csv.startswith(b"\xef\xbb\xbf"):
    raise SystemExit("CSV output is missing the UTF-8 BOM.")
with csv_path.open(encoding="utf-8-sig", newline="") as input_file:
    rows = list(csv.DictReader(input_file))
if len(rows) != 5:
    raise SystemExit(f"Expected five dynamic smoke accounts in results, got {len(rows)}.")
if not any("CANH BAO DONG DIEM" in row["Kết quả"] for row in rows):
    raise SystemExit("Top-K tie warning was not present at the cutoff.")
workbook = load_workbook(xlsx_path, read_only=True, data_only=True)
sheet = workbook["Results"]
if sheet.max_row != 6:
    raise SystemExit(f"Expected a header and five Excel rows, got {sheet.max_row}.")
print("CSV, Excel, dynamic Top K, and boundary-tie warning checks passed.")
PY

python3 - <<'PY'
import base64
import json
from urllib.request import Request, urlopen

base = "http://127.0.0.1:8891"
def post(path, payload):
    request = Request(
        base + path,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urlopen(request, timeout=5) as response:
        return json.load(response)

heartbeat = post("/api/heartbeat", {
    "sbd": "SMOKE01",
    "hostname": "ci-runner",
    "ide": "test-client",
})
if heartbeat.get("ok") is not True:
    raise SystemExit("Proctor heartbeat request failed.")
alert = post("/api/alert", {
    "sbd": "SMOKE01",
    "timestamp": "2026-01-01T00:00:00Z",
    "type": "WINDOW_SWITCH",
    "detail": "CI smoke event",
    "screenshot_b64": base64.b64encode(b"\xff\xd8\xff\xe0lcoj-smoke\xff\xd9").decode("ascii"),
})
if alert.get("ok") is not True or not alert.get("evidence"):
    raise SystemExit("Proctor alert or evidence upload failed.")
with urlopen(base + "/evidence/" + alert["evidence"], timeout=5) as response:
    if response.read() != b"\xff\xd8\xff\xe0lcoj-smoke\xff\xd9":
        raise SystemExit("Proctor evidence retrieval did not match the uploaded JPEG bytes.")
with urlopen(base + "/", timeout=5) as response:
    dashboard = response.read().decode("utf-8")
if "SMOKE01" not in dashboard or "WINDOW_SWITCH" not in dashboard:
    raise SystemExit("Proctor dashboard did not show the smoke heartbeat and alert.")
print("Proctor heartbeat, alert, dashboard, and evidence checks passed.")
PY

echo "LCOJ CMS end-to-end smoke test passed."
