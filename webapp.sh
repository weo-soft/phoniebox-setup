#!/usr/bin/env bash
# =============================================================================
# Web App settings, applied to the installed application configuration.
# =============================================================================
# Shared by setup-phoniebox.sh and quick-setup.sh. The settings are written
# after the installation and after a configuration restore, so they are also
# applied when an older backup still contains the previous value.

WEBAPP_APP_DIR="${WEBAPP_APP_DIR:-RPi-Jukebox-RFID}"
WEBAPP_SHOW_COVERS=""
WEBAPP_LIBRARY_PAGE_SIZE=""
WEBAPP_CHECK_STATUS="not checked"
WEBAPP_CHECK_WARNINGS=0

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
webapp_config_value() {
    local file="$1" key="$2" value=""

    if [[ -f "$file" ]]; then
        value="$(grep -E "^[[:space:]]*${key}=" "$file" \
            | tail -n 1 | cut -d= -f2- \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//")"
    fi
    printf '%s' "$value"
}

# Loads the Web App settings from the application config. An absent value
# leaves the installed setting unchanged.
webapp_load_settings() {
    local config="$1" covers page_size

    WEBAPP_CONFIG_FILE="$config"
    covers="$(webapp_config_value "$config" WEBAPP_SHOW_COVERS)"
    case "$covers" in
        ""|true|false) ;;
        *)
            echo "ERROR: WEBAPP_SHOW_COVERS must be 'true' or 'false'." >&2
            return 1
            ;;
    esac
    page_size="$(webapp_config_value "$config" WEBAPP_LIBRARY_PAGE_SIZE)"
    case "$page_size" in
        ""|25|50|100|200|500) ;;
        *)
            echo "ERROR: WEBAPP_LIBRARY_PAGE_SIZE must be one of 25, 50, 100, 200, 500." >&2
            return 1
            ;;
    esac
    WEBAPP_SHOW_COVERS="$covers"
    WEBAPP_LIBRARY_PAGE_SIZE="$page_size"
    return 0
}

# Runs a Python program with the application virtual environment on the Pi.
# The program is transferred as base64; arguments must not need shell quoting.
webapp_run_remote_python() {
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
    cmd="echo ${encoded} | base64 -d | \"\$HOME/${WEBAPP_APP_DIR}/.venv/bin/python3\" -${args}"
    run_remote "$cmd"
}

# Writes the Web App display settings into the installed configuration.
# Prints changed=yes or changed=no.
webapp_apply_script() {
    cat <<'PY'
from pathlib import Path
import os
import sys

from ruamel.yaml import YAML


app = Path.home() / sys.argv[1]
covers = sys.argv[2]
page_size = sys.argv[3]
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

webapp = data.get("webapp")
if not isinstance(webapp, dict):
    webapp = {}
    data["webapp"] = webapp

changed = False
if covers != "-":
    value = covers == "true"
    if webapp.get("show_covers") is not value:
        webapp["show_covers"] = value
        changed = True
if page_size != "-":
    value = int(page_size)
    if webapp.get("library_page_size") != value:
        webapp["library_page_size"] = value
        changed = True
if not changed:
    print("changed=no")
    raise SystemExit(0)

mode = config.stat().st_mode & 0o777
temporary = config.with_name(config.name + ".setup-webapp-tmp")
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

# Reads the installed Web App settings. It prints only non-secret values.
webapp_probe_script() {
    cat <<'PY'
from pathlib import Path
import sys

from ruamel.yaml import YAML


app = Path.home() / sys.argv[1]
config = app / "shared/settings/jukebox.yaml"
if not config.is_file():
    print("installed=no")
    raise SystemExit(0)
with config.open(encoding="utf-8") as stream:
    data = YAML(typ="safe").load(stream) or {}
if not isinstance(data, dict):
    data = {}
webapp = data.get("webapp")
if not isinstance(webapp, dict):
    webapp = {}
print("installed=yes")
covers = webapp.get("show_covers")
print("show_covers=" + ("" if covers is None else (
    "true" if covers is True else "false")))
page_size = webapp.get("library_page_size")
print("library_page_size=" + (
    "" if page_size is None else str(page_size)))
PY
}

webapp_apply_settings() {
    local output changed

    if [[ -z "$WEBAPP_SHOW_COVERS" && -z "$WEBAPP_LIBRARY_PAGE_SIZE" ]]; then
        return 0
    fi

    echo ">>> Applying the Web App display settings"
    if ! output="$(webapp_run_remote_python \
            "$(webapp_apply_script)" "$WEBAPP_APP_DIR" \
            "${WEBAPP_SHOW_COVERS:--}" "${WEBAPP_LIBRARY_PAGE_SIZE:--}")"; then
        echo "WARNING: The Web App settings could not be written;" >&2
        echo "         check the application configuration on the Pi." >&2
        return 0
    fi
    changed="$(printf '%s\n' "$output" | sed -n 's/^changed=//p' | tail -n 1)"
    if [[ "$changed" != "yes" ]]; then
        echo "    The installed Web App settings already match."
        return 0
    fi
    if [[ -n "$WEBAPP_SHOW_COVERS" ]]; then
        echo "    show cover art: ${WEBAPP_SHOW_COVERS}"
    fi
    if [[ -n "$WEBAPP_LIBRARY_PAGE_SIZE" ]]; then
        echo "    library page size: ${WEBAPP_LIBRARY_PAGE_SIZE}"
    fi
    if ! webapp_restart_app; then
        echo "WARNING: Restart the jukebox service to load the Web App settings." >&2
    fi
    return 0
}

webapp_restart_app() {
    echo ">>> Restarting the jukebox service for the Web App settings"
    if run_remote 'export XDG_RUNTIME_DIR="/run/user/$(id -u)"; systemctl --user restart jukebox-daemon'; then
        echo "    Restarted."
        return 0
    fi
    warn "The jukebox service could not be restarted; the settings are loaded on the next start."
    return 1
}

# Compares the installed Web App settings with the requested values.
check_webapp() {
    local state installed show_covers page_size warnings=0

    WEBAPP_CHECK_STATUS="not checked"
    WEBAPP_CHECK_WARNINGS=0
    if [[ -z "$WEBAPP_SHOW_COVERS" && -z "$WEBAPP_LIBRARY_PAGE_SIZE" ]]; then
        return 0
    fi

    step "Checking the Web App display settings"
    if ! state="$(webapp_run_remote_python \
            "$(webapp_probe_script)" "$WEBAPP_APP_DIR")"; then
        warn "Could not read the Web App settings from the Pi."
        WEBAPP_CHECK_STATUS="unknown"
        return 0
    fi
    installed="$(printf '%s\n' "$state" | sed -n 's/^installed=//p' | tail -n 1)"
    show_covers="$(printf '%s\n' "$state" | sed -n 's/^show_covers=//p' | tail -n 1)"
    page_size="$(printf '%s\n' "$state" | sed -n 's/^library_page_size=//p' | tail -n 1)"
    if [[ "$installed" != "yes" ]]; then
        warn "The application configuration is missing."
        WEBAPP_CHECK_STATUS="warning"
        WEBAPP_CHECK_WARNINGS=1
        return 0
    fi
    echo "    Web App settings:"
    if [[ -n "$WEBAPP_SHOW_COVERS" ]]; then
        printf "%-20s: %s\n" "show_covers" "${show_covers:-MISSING}"
        if [[ "$show_covers" != "$WEBAPP_SHOW_COVERS" ]]; then
            warn "The installed show_covers value '${show_covers}' does not match '${WEBAPP_SHOW_COVERS}'."
            warnings=$(( warnings + 1 ))
        fi
    fi
    if [[ -n "$WEBAPP_LIBRARY_PAGE_SIZE" ]]; then
        printf "%-20s: %s\n" "library_page_size" "${page_size:-MISSING}"
        if [[ "$page_size" != "$WEBAPP_LIBRARY_PAGE_SIZE" ]]; then
            warn "The installed library_page_size value '${page_size}' does not match '${WEBAPP_LIBRARY_PAGE_SIZE}'."
            warnings=$(( warnings + 1 ))
        fi
    fi
    WEBAPP_CHECK_WARNINGS="$warnings"
    if [[ "$warnings" -eq 0 ]]; then
        WEBAPP_CHECK_STATUS="configured"
    else
        WEBAPP_CHECK_STATUS="warning"
    fi
    return 0
}
