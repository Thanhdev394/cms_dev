#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
CMS_CONFIG_PATH="/usr/local/etc/cms.conf"
RANKING_CONFIG_PATH="/usr/local/etc/cms_ranking.toml"
VENV_PATH="/opt/cms-venv"
CMS_DEFAULT_CONFIG_PATH="$VENV_PATH/etc/cms.toml"
RANKING_DEFAULT_CONFIG_PATH="$VENV_PATH/etc/cms_ranking.toml"

if [[ -n "${CMS_USER:-}" ]]; then
    SERVICE_USER="$CMS_USER"
elif [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    SERVICE_USER="$SUDO_USER"
elif [[ "$(id -u)" -ne 0 ]]; then
    SERVICE_USER="$(id -un)"
else
    SERVICE_USER="cmsuser"
fi

as_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    else
        sudo env DEBIAN_FRONTEND=noninteractive "$@"
    fi
}

as_postgres() {
    if [[ "$(id -u)" -eq 0 ]]; then
        runuser -u postgres -- "$@"
    else
        sudo -u postgres "$@"
    fi
}

if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    if [[ "$SERVICE_USER" == "cmsuser" ]]; then
        as_root useradd --create-home --shell /bin/bash "$SERVICE_USER"
    else
        echo "ERROR: CMS user '$SERVICE_USER' does not exist." >&2
        exit 1
    fi
fi
SERVICE_GROUP="$(id -gn "$SERVICE_USER")"

if [[ -z "${CMS_DB_PASSWORD:-}" ]]; then
    CMS_DB_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
fi
if [[ -z "$CMS_DB_PASSWORD" ]]; then
    echo "ERROR: CMS_DB_PASSWORD must not be empty." >&2
    exit 1
fi
CMS_ADMIN_USER="${CMS_ADMIN_USER:-admin}"
if [[ ! "$CMS_ADMIN_USER" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "ERROR: CMS_ADMIN_USER may contain only ASCII letters, digits, '_' or '-'." >&2
    exit 1
fi
CMS_RANKING_USERNAME="${CMS_RANKING_USERNAME:-lcoj-admin}"
if [[ ! "$CMS_RANKING_USERNAME" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "ERROR: CMS_RANKING_USERNAME may contain only ASCII letters, digits, '_' or '-'." >&2
    exit 1
fi
CMS_RANKING_PASSWORD="${CMS_RANKING_PASSWORD:-$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')}"
if [[ -z "$CMS_RANKING_PASSWORD" ]]; then
    echo "ERROR: CMS_RANKING_PASSWORD must not be empty." >&2
    exit 1
fi

if [[ -n "${CMS_PYTHON:-}" ]]; then
    PYTHON_BIN="$(command -v "$CMS_PYTHON" || true)"
    if [[ -z "$PYTHON_BIN" ]] || ! "$PYTHON_BIN" -c \
        'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' \
        >/dev/null 2>&1; then
        echo "ERROR: CMS_PYTHON must point to a working Python 3.11+ interpreter." >&2
        exit 1
    fi
else
    PYTHON_BIN=""
    for candidate in python3.13 python3.12 python3.11 python3; do
        candidate_path="$(command -v "$candidate" || true)"
        if [[ -n "$candidate_path" ]] && "$candidate_path" -c \
            'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' \
            >/dev/null 2>&1; then
            PYTHON_BIN="$candidate_path"
            break
        fi
    done
fi

if [[ ! -f "$REPO_ROOT/pyproject.toml" || ! -f "$REPO_ROOT/setup.py" ]]; then
    echo "ERROR: Could not locate the CMS repository root at $REPO_ROOT." >&2
    exit 1
fi

if [[ "$(id -u)" -ne 0 ]] && ! command -v sudo >/dev/null 2>&1; then
    echo "ERROR: Run this installer as root or install sudo first." >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
as_root apt-get update
as_root apt-get install -y \
    build-essential \
    ca-certificates \
    git \
    g++ \
    gcc \
    libbz2-dev \
    libcap-dev \
    libexpat1-dev \
    libffi-dev \
    libgdbm-dev \
    liblzma-dev \
    libncursesw5-dev \
    libnss3-dev \
    libpq-dev \
    libreadline-dev \
    libseccomp-dev \
    libsqlite3-dev \
    libssl-dev \
    libsystemd-dev \
    libuuid1 \
    libyaml-dev \
    uuid-dev \
    zlib1g-dev \
    postgresql \
    postgresql-client \
    pkg-config \
    python3-dev \
    python3-venv \
    shared-mime-info \
    zip \
    fonts-dejavu-core

# CMS requires Python 3.11+. Ubuntu 22.04 ships Python 3.10, so build the
# maintained 3.11 branch from the official CPython repository when no suitable
# interpreter is already installed.
if [[ -z "$PYTHON_BIN" ]]; then
    echo "Python 3.11+ was not found; building CPython 3.11 from source."
    PYTHON_BUILD_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/lcoj-python311.XXXXXX")"
    trap 'rm -rf -- "$PYTHON_BUILD_TEMP"' EXIT
    PYTHON_BUILD_SOURCE="$PYTHON_BUILD_TEMP/cpython"
    git clone --depth 1 --branch 3.11 https://github.com/python/cpython.git "$PYTHON_BUILD_SOURCE"
    (
        cd "$PYTHON_BUILD_SOURCE"
        ./configure --prefix=/opt/lcoj-python311 --with-ensurepip=install
        BUILD_JOBS="${CMS_PYTHON_BUILD_JOBS:-2}"
        if [[ ! "$BUILD_JOBS" =~ ^[1-9][0-9]*$ ]]; then
            echo "ERROR: CMS_PYTHON_BUILD_JOBS must be a positive integer." >&2
            exit 2
        fi
        make -j "$BUILD_JOBS"
        as_root make altinstall
    )
    rm -rf -- "$PYTHON_BUILD_TEMP"
    trap - EXIT
    PYTHON_BIN="/opt/lcoj-python311/bin/python3.11"
fi
if [[ ! -x "$PYTHON_BIN" ]] || ! "$PYTHON_BIN" -c \
    'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' \
    >/dev/null 2>&1; then
    echo "ERROR: This CMS checkout requires Python 3.11 or newer." >&2
    exit 1
fi

# Ensure WSL starts systemd while preserving existing sections in wsl.conf.
as_root python3 - /etc/wsl.conf <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines() if path.exists() else []


def set_value(section_name, key, value):
    section_re = re.compile(r"^\s*\[\s*" + re.escape(section_name) + r"\s*\]\s*$", re.I)
    key_re = re.compile(r"^\s*" + re.escape(key) + r"\s*=", re.I)
    start = next((i for i, line in enumerate(lines) if section_re.match(line)), None)
    if start is None:
        if lines and lines[-1].strip():
            lines.append("")
        lines.extend([f"[{section_name}]", f"{key}={value}"])
        return
    end = next((i for i in range(start + 1, len(lines))
                if re.match(r"^\s*\[", lines[i])), len(lines))
    for i in range(start + 1, end):
        if key_re.match(lines[i]):
            lines[i] = f"{key}={value}"
            return
    lines.insert(end, f"{key}={value}")


set_value("boot", "systemd", "true")
path.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY

# Update submodules from the repository root, then use the checked out source
# when available. This source tree does not currently declare isolate as a
# submodule, so the official IOI repository is cloned to a temporary directory
# as a fallback.
git -C "$REPO_ROOT" submodule update --init --recursive
ISOLATE_SOURCE="$REPO_ROOT/isolate"
ISOLATE_TEMP=""
if [[ ! -f "$ISOLATE_SOURCE/Makefile" ]]; then
    ISOLATE_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/lcoj-isolate.XXXXXX")"
    ISOLATE_SOURCE="$ISOLATE_TEMP/isolate"
    git clone --depth 1 --branch v2.7 https://github.com/ioi/isolate.git "$ISOLATE_SOURCE"
fi
make -C "$ISOLATE_SOURCE" isolate
as_root make -C "$ISOLATE_SOURCE" install

# The upstream source build does not run the Debian package post-install
# hooks. Create the subuid account required by Isolate, and configure its
# systemd-delegated cgroup v2 subtree explicitly.
if ! getent group isolate >/dev/null 2>&1; then
    as_root groupadd --system isolate
fi
as_root chown root:isolate /usr/local/bin/isolate
as_root chmod 4754 /usr/local/bin/isolate
if [[ "$SERVICE_USER" != root ]]; then
    as_root usermod --append --groups isolate "$SERVICE_USER"
fi
if ! getent passwd isolate >/dev/null 2>&1; then
    . /etc/os-release
    if [[ "${ID:-}" == "ubuntu" && "${VERSION_CODENAME:-}" == "jammy" ]]; then
        ADDUSER_COMMENT_FLAG="--gecos"
    else
        ADDUSER_COMMENT_FLAG="--comment"
    fi
    as_root adduser --quiet --disabled-login --ingroup isolate \
        --home /nonexistent --no-create-home --shell /bin/false \
        "$ADDUSER_COMMENT_FLAG" "" isolate
fi
python3 - /etc/subuid /etc/subgid <<'PY'
from pathlib import Path
import re
import sys

for filename in sys.argv[1:]:
    path = Path(filename)
    if not path.exists():
        raise SystemExit(f"ERROR: required subordinate ID file is missing: {path}")
    match = next((line for line in path.read_text(encoding="utf-8").splitlines()
                  if re.fullmatch(r"isolate:[0-9]+:[0-9]+", line)), None)
    if match is None or int(match.rsplit(":", 1)[1]) < 65000:
        raise SystemExit(f"ERROR: isolate needs at least 65000 subordinate IDs in {path} for CMS worker box IDs.")
PY

# Use the upstream default.cf installed by `make install` rather than a
# hand-written partial configuration. The pinned upstream v2.7 defaults
# resolve to Ubuntu 22.04's cgroups-v2 layout and standard sandbox root.
python3 - /usr/local/etc/isolate <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
if not path.is_file():
    raise SystemExit(f"ERROR: Isolate did not install its config at {path}.")
settings = {}
for line in path.read_text(encoding="utf-8").splitlines():
    line = line.partition("#")[0].strip()
    if "=" in line:
        key, value = (part.strip() for part in line.split("=", 1))
        settings[key] = value
expected = {
    "box_root": "/var/local/lib/isolate",
    "cg_root": "auto:/run/isolate/cgroup",
    "subid_user": "isolate",
}
for key, value in expected.items():
    if settings.get(key) != value:
        raise SystemExit(
            f"ERROR: {path} has {key}={settings.get(key)!r}, expected {value!r}."
        )
PY
as_root /usr/local/bin/isolate --check-config
as_root install -d -o root -g root -m 0755 /var/local/lib/isolate

ISOLATE_UNIT="/usr/local/lib/systemd/system/isolate.service"
if [[ ! -f "$ISOLATE_UNIT" ]]; then
    echo "ERROR: Isolate systemd unit was not installed at $ISOLATE_UNIT." >&2
    exit 1
fi
if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    as_root systemctl daemon-reload
    as_root systemctl enable --now isolate.service
    as_root systemctl is-active --quiet isolate.service
    if [[ ! -f /sys/fs/cgroup/cgroup.controllers ]]; then
        echo "ERROR: Isolate requires the cgroups v2 filesystem at /sys/fs/cgroup." >&2
        exit 1
    fi
    ISOLATE_CG_ROOT="$(/usr/local/bin/isolate --print-cg-root)"
    if [[ "$ISOLATE_CG_ROOT" != /sys/fs/cgroup/* || \
          ! -d "$ISOLATE_CG_ROOT" || ! -f "$ISOLATE_CG_ROOT/cgroup.controllers" ]]; then
        echo "ERROR: Isolate did not resolve a usable delegated cgroups v2 root." >&2
        exit 1
    fi
else
    as_root install -d -m 0755 /etc/systemd/system/multi-user.target.wants
    as_root ln -sfn "$ISOLATE_UNIT" \
        /etc/systemd/system/multi-user.target.wants/isolate.service
    echo "Isolate cgroup v2 service is enabled; restart WSL with systemd before starting CMS."
fi

if [[ -n "$ISOLATE_TEMP" ]]; then
    rm -rf -- "$ISOLATE_TEMP"
fi

# Create the PostgreSQL role and database without resetting existing contest
# data. The password is escaped as a SQL string literal before interpolation.
if command -v systemctl >/dev/null 2>&1; then
    as_root systemctl start postgresql || as_root service postgresql start
else
    as_root service postgresql start
fi
SQL_PASSWORD="$(python3 - "$CMS_DB_PASSWORD" <<'PY'
import sys
print(sys.argv[1].replace("'", "''"))
PY
)"
if ! as_postgres psql --no-psqlrc -tAc \
    "SELECT 1 FROM pg_roles WHERE rolname = 'cmsuser'" | grep -q '^1$'; then
    as_postgres createuser cmsuser
fi
as_postgres psql --no-psqlrc --set ON_ERROR_STOP=1 \
    --command="ALTER ROLE cmsuser WITH LOGIN PASSWORD '$SQL_PASSWORD' NOSUPERUSER NOCREATEDB NOCREATEROLE;"
if ! as_postgres psql --no-psqlrc -tAc \
    "SELECT 1 FROM pg_database WHERE datname = 'cmsdb'" | grep -q '^1$'; then
    as_postgres createdb --owner=cmsuser cmsdb
fi
as_postgres psql --no-psqlrc --set ON_ERROR_STOP=1 --dbname=cmsdb \
    --command='ALTER SCHEMA public OWNER TO cmsuser; GRANT ALL ON SCHEMA public TO cmsuser; GRANT SELECT ON pg_largeobject TO cmsuser;'

DB_URL_PASSWORD="$(python3 - "$CMS_DB_PASSWORD" <<'PY'
from urllib.parse import quote
import sys
print(quote(sys.argv[1], safe=""))
PY
)"
RANKING_URL_AUTH="$(python3 - "$CMS_RANKING_USERNAME" "$CMS_RANKING_PASSWORD" <<'PY'
from urllib.parse import quote
import sys
print(quote(sys.argv[1], safe="") + ":" + quote(sys.argv[2], safe=""))
PY
)"
RANKING_USERNAME_TOML="$(python3 - "$CMS_RANKING_USERNAME" <<'PY'
import json
import sys
print(json.dumps(sys.argv[1]))
PY
)"
RANKING_PASSWORD_TOML="$(python3 - "$CMS_RANKING_PASSWORD" <<'PY'
import json
import sys
print(json.dumps(sys.argv[1]))
PY
)"
SECRET_KEY="$(python3 - <<'PY'
import secrets
print(secrets.token_hex(16))
PY
)"

CONFIG_TMP="$(mktemp)"
cat >"$CONFIG_TMP" <<TOML
[global]
backdoor = false
file_log_debug = false
stream_log_detailed = false
temp_dir = "/tmp"
log_dir = "/var/local/log/cms"
cache_dir = "$VENV_PATH/cache"
data_dir = "$VENV_PATH/lib"
run_dir = "$VENV_PATH/run"

[database]
url = "postgresql+psycopg2://cmsuser:$DB_URL_PASSWORD@127.0.0.1:5432/cmsdb"
debug = false
twophase_commit = false

[worker]
keep_sandbox = false

[sandbox]
sandbox_implementation = "isolate"
max_file_size = 1048576
compilation_sandbox_max_processes = 1000
compilation_sandbox_max_time_s = 10.0
compilation_sandbox_max_memory_kib = 524288
trusted_sandbox_max_processes = 1000
trusted_sandbox_max_time_s = 10.0
trusted_sandbox_max_memory_kib = 4194304

[web_server]
secret_key = "$SECRET_KEY"
tornado_debug = false

[contest_web_server]
listen_address = ["0.0.0.0"]
listen_port = [8888]
cookie_duration = 10800
num_proxies_used = 0
submit_local_copy = true
submit_local_copy_path = "%s/submissions/"
tests_local_copy = true
tests_local_copy_path = "%s/tests/"
max_submission_length = 100000
max_input_length = 5000000

[admin_web_server]
listen_address = "127.0.0.1"
listen_port = 8889
cookie_duration = 36000
num_proxies_used = 0

[proxy_service]
rankings = ["http://$RANKING_URL_AUTH@127.0.0.1:8890/"]

[prometheus]
listen_address = "127.0.0.1"
listen_port = 8811

[services]
LogService = [["127.0.0.1", 29000]]
ResourceService = [["127.0.0.1", 28000]]
ScoringService = [["127.0.0.1", 28500]]
Checker = [["127.0.0.1", 22000]]
EvaluationService = [["127.0.0.1", 25000]]
Worker = [["127.0.0.1", 26000]]
ContestWebServer = [["127.0.0.1", 21000]]
AdminWebServer = [["127.0.0.1", 21100]]
ProxyService = [["127.0.0.1", 28600]]
PrintingService = []
PrometheusExporter = []
TelegramBot = []
TOML
as_root install -d -m 0755 /usr/local/etc
as_root install -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0640 \
    "$CONFIG_TMP" "$CMS_CONFIG_PATH"
as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 "$VENV_PATH/etc"
as_root install -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0640 \
    "$CONFIG_TMP" "$CMS_DEFAULT_CONFIG_PATH"
rm -f -- "$CONFIG_TMP"

RANKING_TMP="$(mktemp)"
cat >"$RANKING_TMP" <<TOML
bind_address = "0.0.0.0"
http_port = 8890
username = $RANKING_USERNAME_TOML
password = $RANKING_PASSWORD_TOML
realm_name = "LCOJ Ranking"
buffer_size = 100

[public]
show_id_column = true
TOML
as_root install -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0640 \
    "$RANKING_TMP" "$RANKING_CONFIG_PATH"
as_root install -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0640 \
    "$RANKING_TMP" "$RANKING_DEFAULT_CONFIG_PATH"
rm -f -- "$RANKING_TMP"

as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 "$VENV_PATH"
as_root chown -R "$SERVICE_USER:$SERVICE_GROUP" "$VENV_PATH"
run_as_cms_user() {
    if [[ "$(id -un)" == "$SERVICE_USER" ]]; then
        "$@"
    else
        as_root runuser -u "$SERVICE_USER" -- "$@"
    fi
}
run_as_cms_user "$PYTHON_BIN" -m venv "$VENV_PATH"
run_as_cms_user "$VENV_PATH/bin/python" -m pip install --upgrade pip "setuptools<70" wheel
run_as_cms_user "$VENV_PATH/bin/python" -m pip install -r "$SCRIPT_DIR/requirements.txt"
(
    cd "$REPO_ROOT"
    run_as_cms_user env CMS_CONFIG="$CMS_CONFIG_PATH" \
        "$VENV_PATH/bin/python" -m pip install -e .
)

for directory in log cache lib run; do
    as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 "$VENV_PATH/$directory"
done
as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 \
    /var/log/cms /var/local/log/cms
as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0755 \
    /var/local/log/cms/proctor_evidence
if [[ -e /opt/lcoj-cms && ! -L /opt/lcoj-cms ]]; then
    echo "ERROR: /opt/lcoj-cms exists and is not a symlink; refusing to replace it." >&2
    exit 1
fi
as_root ln -sfn "$REPO_ROOT/lcoj-cms" /opt/lcoj-cms

run_as_cms_user env CMS_CONFIG="$CMS_CONFIG_PATH" "$VENV_PATH/bin/cmsInitDB"
if ! run_as_cms_user env CMS_CONFIG="$CMS_CONFIG_PATH" \
    "$VENV_PATH/bin/python" -c \
    'from cms.db import Admin, SessionGen; import sys; s=SessionGen(); db=s.__enter__(); ok=db.query(Admin).filter(Admin.username == sys.argv[1]).first() is not None; s.__exit__(None, None, None); sys.exit(0 if ok else 1)' \
    "$CMS_ADMIN_USER"; then
    if [[ -n "${CMS_ADMIN_PASSWORD:-}" ]]; then
        run_as_cms_user env CMS_CONFIG="$CMS_CONFIG_PATH" \
            "$VENV_PATH/bin/cmsAddAdmin" "$CMS_ADMIN_USER" --password "$CMS_ADMIN_PASSWORD"
    else
        run_as_cms_user env CMS_CONFIG="$CMS_CONFIG_PATH" \
            "$VENV_PATH/bin/cmsAddAdmin" "$CMS_ADMIN_USER"
    fi
fi

cat <<EOF
CMS installation completed.
CMS config: $CMS_CONFIG_PATH
Ranking config: $RANKING_CONFIG_PATH
CMS virtualenv: $VENV_PATH
CMS service user: $SERVICE_USER
CMS admin user: $CMS_ADMIN_USER
If the admin user was newly created without CMS_ADMIN_PASSWORD, its generated password is shown in the cmsAddAdmin output above.
If WSL systemd was not running during installation, run 'wsl --shutdown' and reopen Ubuntu before starting CMS.
EOF
