#!/usr/bin/env bash
# =============================================================================
# Jellyfin settings, validation and installation check.
# =============================================================================
# Shared by setup-phoniebox.sh and quick-setup.sh. The caller provides
# run_remote(). The functions read and write the application configuration;
# they never print the Jellyfin password.

JELLYFIN_APP_DIR="${JELLYFIN_APP_DIR:-RPi-Jukebox-RFID}"
JELLYFIN_CONFIG_FILE=""
JELLYFIN_ENABLE="false"
JELLYFIN_HOST=""
JELLYFIN_FALLBACK_HOST=""
JELLYFIN_USERNAME=""
JELLYFIN_PASSWORD=""
JELLYFIN_OFFLINE_TARGET=""
JELLYFIN_OFFLINE_AUTO_SYNC=""
JELLYFIN_OFFLINE_DOWNLOAD_WORKERS=""
JELLYFIN_CHECK_STATUS="not checked"
JELLYFIN_CHECK_WARNINGS=0

if ! declare -F info > /dev/null 2>&1; then
    info() { echo "    $*"; }
fi
if ! declare -F step > /dev/null 2>&1; then
    step() { echo ""; echo ">>> $*"; }
fi
if ! declare -F warn > /dev/null 2>&1; then
    warn() { echo "WARNING: $*" >&2; }
fi
if ! declare -F fail > /dev/null 2>&1; then
    fail() { echo "" >&2; echo "ERROR: $*" >&2; exit 1; }
fi

# Reads a KEY=VALUE entry from a flat configuration file.
jellyfin_config_value() {
    local file="$1" key="$2" value=""

    if [[ -f "$file" ]]; then
        value="$(grep -E "^[[:space:]]*${key}=" "$file" \
            | tail -n 1 | cut -d= -f2- \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//")"
    fi
    printf '%s' "$value"
}

# Applies the same canonical form as the application: a missing scheme is
# treated as HTTP and trailing slashes are removed.
jellyfin_normalize_host() {
    local host="$1"

    host="$(printf '%s' "$host" \
        | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ -n "$host" && "$host" != *"://"* ]]; then
        host="http://${host}"
    fi
    while [[ "$host" == */ ]]; do
        host="${host%/}"
    done
    printf '%s' "$host"
}

# Loads and validates the Jellyfin settings from the application config.
jellyfin_load_settings() {
    local config="$1" enable host fallback username password target auto_sync
    local workers

    JELLYFIN_CONFIG_FILE="$config"
    enable="$(jellyfin_config_value "$config" ENABLE_JELLYFIN)"
    if [[ -z "$enable" ]]; then
        enable="false"
    fi
    case "$enable" in
        true|false) ;;
        *)
            echo "ERROR: ENABLE_JELLYFIN must be 'true' or 'false' (got '$enable')." >&2
            return 1
            ;;
    esac

    host="$(jellyfin_normalize_host "$(jellyfin_config_value "$config" JELLYFIN_HOST)")"
    fallback="$(jellyfin_normalize_host "$(jellyfin_config_value "$config" JELLYFIN_FALLBACK_HOST)")"
    username="$(jellyfin_config_value "$config" JELLYFIN_USERNAME)"
    password="$(jellyfin_config_value "$config" JELLYFIN_PASSWORD)"

    if [[ "$enable" == "true" ]]; then
        if [[ -z "$host" ]]; then
            echo "ERROR: JELLYFIN_HOST is required when ENABLE_JELLYFIN=true." >&2
            return 1
        fi
        if [[ ! "$host" =~ ^https?://[^[:space:]]+$ ]]; then
            echo "ERROR: JELLYFIN_HOST must be an http:// or https:// address." >&2
            return 1
        fi
        if [[ -n "$fallback" && ! "$fallback" =~ ^https?://[^[:space:]]+$ ]]; then
            echo "ERROR: JELLYFIN_FALLBACK_HOST must be an http:// or https:// address." >&2
            return 1
        fi
        if [[ -z "$username" ]]; then
            echo "ERROR: JELLYFIN_USERNAME is required when ENABLE_JELLYFIN=true." >&2
            return 1
        fi
        if [[ -z "$password" ]]; then
            echo "ERROR: JELLYFIN_PASSWORD is required when ENABLE_JELLYFIN=true." >&2
            return 1
        fi
    fi

    target="$(jellyfin_config_value "$config" JELLYFIN_OFFLINE_TARGET)"
    if [[ -n "$target" && "$target" != "internal" \
        && ! "$target" =~ ^usb:[A-Za-z0-9_-]+$ ]]; then
        echo "ERROR: JELLYFIN_OFFLINE_TARGET must be 'internal' or 'usb:<uuid>' (got '$target')." >&2
        return 1
    fi
    auto_sync="$(jellyfin_config_value "$config" JELLYFIN_OFFLINE_AUTO_SYNC)"
    if [[ -n "$auto_sync" && "$auto_sync" != "true" && "$auto_sync" != "false" ]]; then
        echo "ERROR: JELLYFIN_OFFLINE_AUTO_SYNC must be 'true' or 'false'." >&2
        return 1
    fi
    workers="$(jellyfin_config_value "$config" JELLYFIN_OFFLINE_DOWNLOAD_WORKERS)"
    if [[ -n "$workers" && ! "$workers" =~ ^[1-4]$ ]]; then
        echo "ERROR: JELLYFIN_OFFLINE_DOWNLOAD_WORKERS must be between 1 and 4." >&2
        return 1
    fi

    JELLYFIN_ENABLE="$enable"
    JELLYFIN_HOST="$host"
    JELLYFIN_FALLBACK_HOST="$fallback"
    JELLYFIN_USERNAME="$username"
    JELLYFIN_PASSWORD="$password"
    JELLYFIN_OFFLINE_TARGET="$target"
    JELLYFIN_OFFLINE_AUTO_SYNC="$auto_sync"
    JELLYFIN_OFFLINE_DOWNLOAD_WORKERS="$workers"
    return 0
}

# Runs a Python program with the application virtual environment on the Pi.
# The program is transferred as base64, so its quoting cannot collide with the
# remote shell. Arguments are restricted to values that need no shell quoting.
jellyfin_run_remote_python() {
    local script="$1" encoded args="" arg cmd

    shift
    encoded="$(printf '%s' "$script" | base64 | tr -d '\n')"
    for arg in "$@"; do
        if [[ ! "$arg" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
            echo "ERROR: unsafe argument for a remote Python program: $arg" >&2
            return 1
        fi
        args+=" $arg"
    done

    if ! declare -F run_remote > /dev/null 2>&1; then
        echo "ERROR: run_remote() is not defined." >&2
        return 1
    fi
    cmd="echo ${encoded} | base64 -d | \"\$HOME/${JELLYFIN_APP_DIR}/.venv/bin/python3\" -${args}"
    run_remote "$cmd"
}

# Reads the installed Jellyfin configuration and secret state. It prints only
# status values, never a password or another secret.
jellyfin_probe_script() {
    cat <<'PY'
import json
from pathlib import Path
import stat
import sys

from ruamel.yaml import YAML


app = Path.home() / sys.argv[1]
config = app / "shared/settings/jukebox.yaml"
if not config.is_file():
    print("installed=no")
    sys.exit(0)

print("installed=yes")
with config.open(encoding="utf-8") as stream:
    data = YAML(typ="safe").load(stream) or {}
if not isinstance(data, dict):
    data = {}

players = data.get("players")
if not isinstance(players, dict):
    players = {}
jellyfin = players.get("jellyfin")
if not isinstance(jellyfin, dict):
    jellyfin = {}

host = str(jellyfin.get("host") or "").strip()
fallback = str(jellyfin.get("fallback_host") or "").strip()
username = str(jellyfin.get("username") or "").strip()
print("enabled=" + ("true" if jellyfin.get("enabled") is True else "false"))
print("host=" + host)
print("fallback=" + fallback)
print("username=" + username)
print("password_in_yaml=" + (
    "yes" if str(jellyfin.get("password") or "") else "no"))

secrets = data.get("secrets")
secrets_path = (
    secrets.get("path") if isinstance(secrets, dict) else None)
secrets_path = Path(str(secrets_path or "../../shared/secrets")).expanduser()
if not secrets_path.is_absolute():
    secrets_path = app / "src" / "jukebox" / secrets_path
secret_file = secrets_path / "jellyfin.json"
if not secret_file.is_file():
    print("secret_file=no")
    print("secret_mode=")
    print("secret_password=no")
else:
    print("secret_file=yes")
    print("secret_mode=" + format(
        stat.S_IMODE(secret_file.stat().st_mode), "o"))
    try:
        with secret_file.open(encoding="utf-8") as stream:
            payload = json.load(stream)
    except (OSError, ValueError):
        payload = {}
    if not isinstance(payload, dict):
        payload = {}
    print("secret_password=" + (
        "yes" if str(payload.get("password") or "") else "no"))

offline = jellyfin.get("offline")
if not isinstance(offline, dict):
    offline = {}
print("offline_target=" + str(offline.get("target") or ""))
print("auto_sync=" + (
    "true" if offline.get("auto_sync_cards") is True else "false"))
print("download_workers=" + str(offline.get("download_workers") or ""))
PY
}

jellyfin_probe() {
    jellyfin_run_remote_python "$(jellyfin_probe_script)" "$JELLYFIN_APP_DIR"
}

# Merges the Jellyfin connection values of the freshly installed configuration
# into a restored jukebox.yaml. The values live in the pre-restore archive on
# the Pi; no password or other secret is transferred.
jellyfin_restore_connection_script() {
    cat <<'PY'
import os
from pathlib import Path
import sys
import tarfile

from ruamel.yaml import YAML


app = Path.home() / sys.argv[1]
archive = app / "shared" / "settings.pre-restore.tar.gz"
config = app / "shared/settings/jukebox.yaml"
if not archive.is_file() or not config.is_file():
    print("merged=no")
    raise SystemExit(0)

yaml = YAML(typ="rt")
yaml.preserve_quotes = True
with config.open(encoding="utf-8") as stream:
    restored = yaml.load(stream) or {}
if not isinstance(restored, dict):
    print("merged=error")
    raise SystemExit(1)

with tarfile.open(archive, "r:gz") as tar:
    member = None
    for candidate in tar.getmembers():
        name = candidate.name.replace("\\", "/")
        if candidate.isfile() and (
                name == "settings/jukebox.yaml"
                or name.endswith("/settings/jukebox.yaml")):
            member = candidate
    if member is None:
        print("merged=no")
        raise SystemExit(0)
    stream = tar.extractfile(member)
    if stream is None:
        print("merged=no")
        raise SystemExit(0)
    with stream:
        fresh = yaml.load(stream) or {}
if not isinstance(fresh, dict):
    print("merged=no")
    raise SystemExit(0)

fresh_players = fresh.get("players")
fresh_jellyfin = (
    fresh_players.get("jellyfin")
    if isinstance(fresh_players, dict) else None)
if not isinstance(fresh_jellyfin, dict):
    print("merged=no")
    raise SystemExit(0)

players = restored.get("players")
if not isinstance(players, dict):
    players = {}
    restored["players"] = players
jellyfin = players.get("jellyfin")
if not isinstance(jellyfin, dict):
    jellyfin = {}
    players["jellyfin"] = jellyfin

changed = False
for key in ("enabled", "host", "username"):
    if key in fresh_jellyfin and jellyfin.get(key) != fresh_jellyfin.get(key):
        jellyfin[key] = fresh_jellyfin.get(key)
        changed = True
fallback = fresh_jellyfin.get("fallback_host")
if str(fallback or "").strip() and jellyfin.get("fallback_host") != fallback:
    jellyfin["fallback_host"] = fallback
    changed = True
if "password" in jellyfin:
    del jellyfin["password"]
    changed = True

if not changed:
    print("merged=no")
    raise SystemExit(0)

mode = config.stat().st_mode & 0o777
temporary = config.with_name(config.name + ".setup-jellyfin-restore-tmp")
try:
    with temporary.open("w", encoding="utf-8") as stream:
        yaml.dump(restored, stream)
    with temporary.open(encoding="utf-8") as stream:
        check = YAML(typ="rt").load(stream)
    if not isinstance(check, dict):
        raise ValueError("the written configuration is not a mapping")
    os.chmod(temporary, mode)
    os.replace(temporary, config)
except Exception:
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
    raise
print("merged=yes")
PY
}

# Re-applies the Jellyfin connection values after --restore-config. The
# pre-restore archive contains the configuration the installer wrote. Existing
# custom Jellyfin settings in the restored file are kept; only enabled, host,
# username, a configured fallback and a legacy password field are adjusted.
jellyfin_restore_connection() {
    local output merged

    if [[ "$JELLYFIN_ENABLE" != "true" ]]; then
        return 0
    fi
    if ! output="$(jellyfin_run_remote_python \
            "$(jellyfin_restore_connection_script)" "$JELLYFIN_APP_DIR")"; then
        echo "WARNING: The Jellyfin connection values could not be re-applied" >&2
        echo "         after restoring the configuration." >&2
        return 0
    fi
    merged="$(printf '%s\n' "$output" | sed -n 's/^merged=//p' | tail -n 1)"
    case "$merged" in
        yes)
            echo "    Jellyfin connection values re-applied from the installation."
            ;;
        no)
            echo "    No restored Jellyfin connection values needed adjustment."
            ;;
        *)
            echo "WARNING: The Jellyfin connection merge returned an unexpected result." >&2
            ;;
    esac
    return 0
}

# Writes the optional offline settings into the installed application config.
# It prints changed=yes or changed=no.
jellyfin_offline_script() {
    cat <<'PY'
from pathlib import Path
import os
import sys

from ruamel.yaml import YAML


app = Path.home() / sys.argv[1]
target = None if sys.argv[2] == "-" else sys.argv[2]
auto_sync = None if sys.argv[3] == "-" else (sys.argv[3] == "true")
workers = None if sys.argv[4] == "-" else int(sys.argv[4])
config = app / "shared/settings/jukebox.yaml"
if not config.is_file():
    print("error=no application configuration")
    raise SystemExit(1)

yaml = YAML(typ="rt")
yaml.preserve_quotes = True
with config.open(encoding="utf-8") as stream:
    data = yaml.load(stream) or {}
if not isinstance(data, dict):
    print("error=invalid application configuration")
    raise SystemExit(1)

players = data.get("players")
if not isinstance(players, dict):
    players = {}
    data["players"] = players
jellyfin = players.get("jellyfin")
if not isinstance(jellyfin, dict):
    print("error=Jellyfin is not configured")
    raise SystemExit(1)
offline = jellyfin.get("offline")
if not isinstance(offline, dict):
    offline = {}
    jellyfin["offline"] = offline

changed = False
if target is not None and offline.get("target") != target:
    offline["target"] = target
    changed = True
if auto_sync is not None:
    value = bool(auto_sync)
    if offline.get("auto_sync_cards") is not value:
        offline["auto_sync_cards"] = value
        changed = True
if workers is not None:
    if offline.get("download_workers") != workers:
        offline["download_workers"] = workers
        changed = True

if not changed:
    print("changed=no")
    raise SystemExit(0)

mode = config.stat().st_mode & 0o777
temporary = config.with_name(config.name + ".setup-jellyfin-tmp")
try:
    with temporary.open("w", encoding="utf-8") as stream:
        yaml.dump(data, stream)
    with temporary.open(encoding="utf-8") as stream:
        check = YAML(typ="rt").load(stream)
    if not isinstance(check, dict):
        raise ValueError("the written configuration is not a mapping")
    os.chmod(temporary, mode)
    os.replace(temporary, config)
except Exception:
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
    raise
print("changed=yes")
PY
}

# Applies JELLYFIN_OFFLINE_TARGET and JELLYFIN_OFFLINE_AUTO_SYNC after the
# installation. The installer already created the Jellyfin block when it is
# enabled.
configure_jellyfin_offline() {
    local output changed target auto_sync workers

    if [[ "$JELLYFIN_ENABLE" != "true" ]]; then
        return 0
    fi
    if [[ -z "$JELLYFIN_OFFLINE_TARGET" \
        && -z "$JELLYFIN_OFFLINE_AUTO_SYNC" \
        && -z "$JELLYFIN_OFFLINE_DOWNLOAD_WORKERS" ]]; then
        return 0
    fi

    echo ">>> Applying the Jellyfin offline settings"
    target="${JELLYFIN_OFFLINE_TARGET:--}"
    auto_sync="${JELLYFIN_OFFLINE_AUTO_SYNC:--}"
    workers="${JELLYFIN_OFFLINE_DOWNLOAD_WORKERS:--}"
    if ! output="$(jellyfin_run_remote_python \
            "$(jellyfin_offline_script)" \
            "$JELLYFIN_APP_DIR" "$target" "$auto_sync" "$workers")"; then
        echo "WARNING: The Jellyfin offline settings could not be written;" >&2
        echo "         check the application configuration on the Pi." >&2
        return 0
    fi
    changed="$(printf '%s\n' "$output" | sed -n 's/^changed=//p' | tail -n 1)"
    if [[ "$changed" != "yes" ]]; then
        echo "    The installed offline settings already match."
        return 0
    fi
    if [[ "$JELLYFIN_OFFLINE_TARGET" != "" ]]; then
        echo "    target   : ${JELLYFIN_OFFLINE_TARGET}"
    fi
    if [[ "$JELLYFIN_OFFLINE_AUTO_SYNC" != "" ]]; then
        echo "    auto sync: ${JELLYFIN_OFFLINE_AUTO_SYNC}"
    fi
    if [[ "$JELLYFIN_OFFLINE_DOWNLOAD_WORKERS" != "" ]]; then
        echo "    workers  : ${JELLYFIN_OFFLINE_DOWNLOAD_WORKERS}"
    fi
    if ! jellyfin_restart_app; then
        echo "WARNING: Restart the jukebox service to load the offline settings." >&2
    fi
    return 0
}

# Restarts the jukebox service so it reads the new application configuration.
jellyfin_restart_app() {
    echo ">>> Restarting the jukebox service for the Jellyfin configuration"
    if run_remote 'export XDG_RUNTIME_DIR="/run/user/$(id -u)"; systemctl --user restart jukebox-daemon'; then
        echo "    Restarted."
        return 0
    fi
    warn "The jukebox service could not be restarted; the configuration is loaded on the next start."
    return 1
}

# Prints the state of the Jellyfin installation and sets JELLYFIN_CHECK_STATUS
# and JELLYFIN_CHECK_WARNINGS. Warnings never fail the installation.
check_jellyfin() {
    local state installed enabled host fallback username password_in_yaml
    local secret_file secret_mode secret_password target auto_sync
    local workers
    local warnings=0

    JELLYFIN_CHECK_STATUS="not checked"
    JELLYFIN_CHECK_WARNINGS=0

    step "Checking Jellyfin on the Pi"
    if [[ "$JELLYFIN_ENABLE" != "true" ]]; then
        info "disabled (ENABLE_JELLYFIN=false)"
        JELLYFIN_CHECK_STATUS="disabled"
        return 0
    fi
    if ! state="$(jellyfin_probe)"; then
        warn "Could not read the Jellyfin configuration from the Pi."
        JELLYFIN_CHECK_STATUS="unknown"
        return 0
    fi

    installed="$(jellyfin_probe_value "$state" installed)"
    enabled="$(jellyfin_probe_value "$state" enabled)"
    host="$(jellyfin_normalize_host "$(jellyfin_probe_value "$state" host)")"
    fallback="$(jellyfin_normalize_host "$(jellyfin_probe_value "$state" fallback)")"
    username="$(jellyfin_probe_value "$state" username)"
    password_in_yaml="$(jellyfin_probe_value "$state" password_in_yaml)"
    secret_file="$(jellyfin_probe_value "$state" secret_file)"
    secret_mode="$(jellyfin_probe_value "$state" secret_mode)"
    secret_password="$(jellyfin_probe_value "$state" secret_password)"
    target="$(jellyfin_probe_value "$state" offline_target)"
    auto_sync="$(jellyfin_probe_value "$state" auto_sync)"
    workers="$(jellyfin_probe_value "$state" download_workers)"

    echo "    Jellyfin status:"
    if [[ "$installed" != "yes" ]]; then
        printf "%-16s: %s\n" "configuration" "MISSING"
        warn "The application configuration has no Jellyfin block."
        warnings=$(( warnings + 1 ))
    else
        printf "%-16s: %s\n" "configuration" "present"
    fi

    if [[ "$enabled" == "true" ]]; then
        printf "%-16s: %s\n" "enabled" "yes"
    else
        printf "%-16s: %s\n" "enabled" "no"
        warn "Jellyfin is not enabled in the installed application configuration."
        warnings=$(( warnings + 1 ))
    fi

    printf "%-16s: %s\n" "host" "${host:-MISSING}"
    if [[ "$host" != "$JELLYFIN_HOST" ]]; then
        warn "The installed Jellyfin host '${host}' does not match '${JELLYFIN_HOST}'."
        warnings=$(( warnings + 1 ))
    fi
    if [[ "$fallback" != "$JELLYFIN_FALLBACK_HOST" ]]; then
        if [[ -n "$JELLYFIN_FALLBACK_HOST" ]]; then
            warn "The installed Jellyfin fallback '${fallback}' does not match '${JELLYFIN_FALLBACK_HOST}'."
            warnings=$(( warnings + 1 ))
        fi
    fi
    printf "%-16s: %s\n" "fallback" "${fallback:-not set}"
    printf "%-16s: %s\n" "username" "${username:-MISSING}"
    if [[ "$username" != "$JELLYFIN_USERNAME" ]]; then
        warn "The installed Jellyfin username '${username}' does not match '${JELLYFIN_USERNAME}'."
        warnings=$(( warnings + 1 ))
    fi

    if [[ "$password_in_yaml" == "yes" ]]; then
        printf "%-16s: %s\n" "password" "in jukebox.yaml (unexpected)"
        warn "The Jellyfin password is stored in jukebox.yaml instead of the secret store."
        warnings=$(( warnings + 1 ))
    else
        printf "%-16s: %s\n" "password" "not in jukebox.yaml"
    fi
    if [[ "$secret_file" == "yes" && "$secret_password" == "yes" ]]; then
        printf "%-16s: %s\n" "secret store" "present (${secret_mode})"
        if [[ "$secret_mode" != "600" ]]; then
            warn "The Jellyfin secret file should have mode 600 (found ${secret_mode})."
            warnings=$(( warnings + 1 ))
        fi
    else
        printf "%-16s: %s\n" "secret store" "MISSING"
        warn "The Jellyfin secret store does not contain a password."
        warnings=$(( warnings + 1 ))
    fi

    if [[ -n "$JELLYFIN_OFFLINE_TARGET" ]]; then
        printf "%-16s: %s\n" "offline target" "${target:-MISSING}"
        if [[ "$target" != "$JELLYFIN_OFFLINE_TARGET" ]]; then
            warn "The installed Jellyfin offline target '${target}' does not match '${JELLYFIN_OFFLINE_TARGET}'."
            warnings=$(( warnings + 1 ))
        fi
    else
        printf "%-16s: %s\n" "offline target" "${target:-not set}"
    fi
    if [[ -n "$JELLYFIN_OFFLINE_AUTO_SYNC" ]]; then
        printf "%-16s: %s\n" "auto sync" "${auto_sync}"
        if [[ "$auto_sync" != "$JELLYFIN_OFFLINE_AUTO_SYNC" ]]; then
            warn "The installed Jellyfin auto-sync value '${auto_sync}' does not match '${JELLYFIN_OFFLINE_AUTO_SYNC}'."
            warnings=$(( warnings + 1 ))
        fi
    else
        printf "%-16s: %s\n" "auto sync" "${auto_sync}"
    fi
    if [[ -n "$JELLYFIN_OFFLINE_DOWNLOAD_WORKERS" ]]; then
        printf "%-16s: %s\n" "offline workers" "${workers:-MISSING}"
        if [[ "$workers" != "$JELLYFIN_OFFLINE_DOWNLOAD_WORKERS" ]]; then
            warn "The installed Jellyfin download worker count '${workers}' does not match '${JELLYFIN_OFFLINE_DOWNLOAD_WORKERS}'."
            warnings=$(( warnings + 1 ))
        fi
    fi

    JELLYFIN_CHECK_WARNINGS="$warnings"
    if [[ "$warnings" -eq 0 ]]; then
        JELLYFIN_CHECK_STATUS="configured"
    else
        JELLYFIN_CHECK_STATUS="warning"
    fi
    return 0
}

# Reads one value out of a 'key=value' report of jellyfin_probe().
jellyfin_probe_value() {
    local state="$1" key="$2"
    printf '%s\n' "$state" | sed -n "s/^${key}=//p" | tail -n 1
}
