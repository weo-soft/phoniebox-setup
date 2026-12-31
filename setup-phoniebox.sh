#!/usr/bin/env bash
# =============================================================================
# setup-phoniebox.sh
# -----------------------------------------------------------------------------
# Non-interactive installation of RPi-Jukebox-RFID (Phoniebox future3) on a
# Raspberry Pi over SSH.
#
# The official installer (installation/install-jukebox.sh) supports a
# non-interactive mode: all options are passed via a flat KEY=VALUE config
# file (--config <file>). This script handles the complete flow:
#   1. Establish an SSH connection to the Pi (IP, user, password)
#   2. Run pre-flight checks on the Pi (OS, architecture, python3, wget, curl, apt)
#   3. Verify the installation source (raw.githubusercontent.com)
#   4. Validate the MCP23017 settings (the application installer sets it up)
#   5. Validate the Jellyfin settings when Jellyfin is enabled
#   6. Install the PowerBlock driver when ENABLE_POWERBLOCK=true
#   7. Configure the Waveshare UPS Module 3S (INA219) monitor when it is enabled
#   8. Stop the jukebox service of an existing installation (it makes the
#      installer skip the reader registration)
#   9. Back up the settings and the RFID card database of the existing
#      installation on this machine
#  10. Check the configured RFID reader against the hardware on the Pi
#  11. Upload the application config to /tmp/install_config.env
#  12. Download install-jukebox.sh and run it non-interactively with --config
#  13. Check the reader configuration and the MCP23017
#  14. Merge the backed up cards into the fresh card database and, on request,
#      restore the configuration files and the playback history
#  15. Apply the Jellyfin offline settings and the Web App display configuration
#  16. Enable the battery display in the application configuration
#  17. Check the Jellyfin configuration, the Web App display, the UPS 3S, its
#      monitor and the battery display
#  18. optionally: reboot the Raspberry Pi (--reboot); a detected PowerBlock
#      turns this into a shutdown
#
# Configuration is split into two files:
#   - .env               the script's OWN settings: SSH connection data
#                        (PI_HOST, SSH_USER, SSH_PASSWORD) and the optional
#                        GitHub source URL (SOURCE_URL). This file contains
#                        credentials and is NEVER uploaded to the Pi.
#   - phoniebox.config   the APPLICATION config: all installer options
#                        (GIT_USER, GIT_BRANCH, ENABLE_*, ...), the PowerBlock
#                        switch and the Jellyfin settings. It can contain the
#                        Jellyfin password and is transferred to the installer
#                        on the Pi; keep it private.
#
# Command line arguments override values from .env.
#
# Prerequisites on the machine that runs the installation:
#   - ssh (OpenSSH client)
#   - sshpass (only for password authentication)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_CONFIG="${SCRIPT_DIR}/phoniebox.config"
DEFAULT_SETUP_CONFIG="${SCRIPT_DIR}/.env"

# Canonical reader names and the RFID reader check
RFID_HELPER="${SCRIPT_DIR}/rfid_reader.sh"
if [[ ! -f "$RFID_HELPER" ]]; then
    echo "ERROR: RFID reader helper not found: $RFID_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$RFID_HELPER"

# MCP23017 settings and the expander check
MCP23017_HELPER="${SCRIPT_DIR}/mcp23017.sh"
if [[ ! -f "$MCP23017_HELPER" ]]; then
    echo "ERROR: MCP23017 helper not found: $MCP23017_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$MCP23017_HELPER"

# Waveshare UPS Module 3S (INA219) settings, installer and check
UPS3S_HELPER="${SCRIPT_DIR}/ups3s.sh"
if [[ ! -f "$UPS3S_HELPER" ]]; then
    echo "ERROR: UPS 3S helper not found: $UPS3S_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$UPS3S_HELPER"

# PowerBlock driver installation and status
POWERBLOCK_HELPER="${SCRIPT_DIR}/powerblock.sh"
if [[ ! -f "$POWERBLOCK_HELPER" ]]; then
    echo "ERROR: PowerBlock helper not found: $POWERBLOCK_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$POWERBLOCK_HELPER"

# Jellyfin settings, validation and installation check
JELLYFIN_HELPER="${SCRIPT_DIR}/jellyfin.sh"
if [[ ! -f "$JELLYFIN_HELPER" ]]; then
    echo "ERROR: Jellyfin helper not found: $JELLYFIN_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$JELLYFIN_HELPER"

# Web App display settings, applied to the installed configuration
WEBAPP_HELPER="${SCRIPT_DIR}/webapp.sh"
if [[ ! -f "$WEBAPP_HELPER" ]]; then
    echo "ERROR: Web App helper not found: $WEBAPP_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$WEBAPP_HELPER"

# Backup and restore of the settings and the RFID card database
BACKUP_HELPER="${SCRIPT_DIR}/backup.sh"
if [[ ! -f "$BACKUP_HELPER" ]]; then
    echo "ERROR: Backup helper not found: $BACKUP_HELPER" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$BACKUP_HELPER"

# Reader settings of the effective configuration, filled by
# build_effective_config() and used by check_rfid_reader().
RFID_EFFECTIVE_ENABLE="true"
RFID_EFFECTIVE_MODULE=""
RFID_EFFECTIVE_PARAMS=""
RFID_EFFECTIVE_DEPS="auto"

CONFIG_FILE="$DEFAULT_CONFIG"
CONFIG_FILE_CLI=""
SETUP_CONFIG_FILE="$DEFAULT_SETUP_CONFIG"
SOURCE_URL_ARG=""
RFID_READER_ARG=""
DO_REBOOT="false"
VERIFY_HOST_KEY="false"
SHOW_LOG="false"
BACKUP_ENABLE="true"
BACKUP_RESTORE="true"
BACKUP_RESTORE_CONFIG="false"
BACKUP_ROOT=""
BACKUP_CLI_SET="false"
RESTORE_CLI_SET="false"
RESTORE_CONFIG_CLI_SET="false"
BACKUP_DIR_CLI_SET="false"
POWERBLOCK_CLI_SET="false"
INSTALL_POWERBLOCK="false"
EFFECTIVE_CONFIG=""
REMOTE_INSTALL_CONFIG_UPLOADED="false"

# Removes the temporary local config and the uploaded config on the Pi. The
# uploaded file can contain the Jellyfin password and must not survive with
# readable permissions. A stopped jukebox service is started again.
cleanup_setup() {
    local status=$?

    if [[ -n "${EFFECTIVE_CONFIG:-}" ]]; then
        rm -f "${EFFECTIVE_CONFIG}" || true
    fi
    if [[ "${REMOTE_INSTALL_CONFIG_UPLOADED:-false}" == "true" ]]; then
        if declare -F run_remote > /dev/null 2>&1; then
            run_remote 'rm -f /tmp/install_config.env' > /dev/null 2>&1 || true
        fi
    fi
    if declare -F start_jukebox_service > /dev/null 2>&1; then
        start_jukebox_service || true
    fi
    return "${status}"
}

trap cleanup_setup EXIT

usage() {
    cat <<EOF
Usage: $(basename "$0") [<IP> <USER> <PASSWORD>] [options]

Installs RPi-Jukebox-RFID (Phoniebox future3) NON-INTERACTIVELY on a
Raspberry Pi over SSH. The installation options come from a flat KEY=VALUE
application config (default: phoniebox.config).

The script's own settings — the SSH connection (IP, user, password) and the
optional GitHub source URL — are read from .env (default) or can
be passed as arguments. The setup config is NEVER uploaded to the Pi; only
the application config is transferred to the installer.

Arguments (optional, override .env):
  <IP>        IP address or hostname of the Raspberry Pi
  <USER>      SSH username on the Pi
  <PASSWORD>  SSH password (leave empty if SSH keys are set up)

Options:
  --setup-config <file>  Script configuration (SSH connection, source URL)
                         (default: ${DEFAULT_SETUP_CONFIG})
  -s, --source <url>     GitHub URL with repository/branch used for the
                         installation (overrides SOURCE_URL from .env).
                         Accepted forms:
                           https://github.com/<user>/RPi-Jukebox-RFID/tree/<branch>
                           https://raw.githubusercontent.com/<user>/RPi-Jukebox-RFID/<branch>/installation/install-jukebox.sh
                         The branch may contain slashes; a leading
                         'refs/heads/' is removed.
  --rfid-reader <mod>    RFID reader module for the installation: technical
                         module name (e.g. pn532_i2c_py532) or canonical
                         display name (e.g. "PN532 reader via I2C using py532
                         library"). Overrides RFID_READER_MODULE from the config.
  -c, --config <file>    Application config file (default: ${DEFAULT_CONFIG})
  -r, --reboot           Reboot the Raspberry Pi after a successful installation
  --verify-host-key      Verify the SSH host key against ~/.ssh/known_hosts
                         (accept-new: a new host is added automatically, a
                         CHANGED key aborts — fix: ssh-keygen -R <IP>).
                         Default: off (host key is not verified).
  --show-log             Show the detailed installation log
                         (~/INSTALL-<timestamp>.log) LIVE while the
                         installation runs — a parallel SSH session tails the
                         log file on the Pi until the installation finishes.
                         Default: off (only the installer's console output).
  --no-backup            Do not back up the settings and the RFID card
                         database of an existing installation, and do not
                         restore the cards afterwards.
  --no-restore           Back up the existing installation, but do not restore
                         the registered cards after the installation.
  --restore-config       Also restore the configuration files and the playback
                         history of the backup. The card database and the
                         reader configuration are handled separately; device
                         settings come from the application config.
  --backup-dir <dir>     Local directory for the backups
                         (default: ${BACKUP_DEFAULT_DIR})
  --powerblock           Install the PowerBlock driver for this run
  --no-powerblock        Skip the PowerBlock driver installation
  --keep-powerblock      Leave an installed PowerBlock driver untouched
  --powerblock-url <url> Installer script used for the PowerBlock driver
                         (default: ${DEFAULT_POWERBLOCK_URL})
  -h, --help             Show this help

Backup: before the installation, the settings directory of an existing
installation is copied to this machine, because the installation removes it.
After the installation the registered cards are merged back into the fresh
card database. '--restore-config' also restores the configuration files and the
playback history. The music library is not part of the backup.

Examples:
  $(basename "$0")                            # everything from .env
  $(basename "$0") 192.168.1.50 pi            # password from .env
  $(basename "$0") 192.168.1.50 pi myPassword --reboot
  $(basename "$0") --source https://github.com/weo-soft/RPi-Jukebox-RFID/tree/future3/feature/installer-noninteractive-plugins

MCP23017: the I2C GPIO expander is installed by the application installer
when ENABLE_MCP23017=true in the application config. The keys are passed
through, so the installer enables I2C, adds the device-tree overlay "mcp23017"
(default address 0x20 on I2C bus 1) and creates the application settings. The
PowerBlock uses GPIO 17/18 and has no I2C address, so both boards can share the
40-pin header.

PowerBlock: the driver is installed when ENABLE_POWERBLOCK=true in the
application config; --powerblock and --no-powerblock override that value for
one run. The driver uses GPIO 17 for the running status and GPIO 18 for the
power button. On a box with a PowerBlock the shutdown releases the power
latch, so a software reboot also switches the power off.

UPS 3S: the Waveshare module's INA219 is read by a monitor service when
ENABLE_UPS3S=true (address 0x41 on I2C bus 1). It also uses only the I2C bus,
not a free GPIO line. The service writes /run/ups3s/status.json; the setup
enables the battery plugin of the application on that file, so the Web App
shows the charge level and the application evaluates the thresholds.

Jellyfin: ENABLE_JELLYFIN=true together with JELLYFIN_HOST, JELLYFIN_USERNAME
and JELLYFIN_PASSWORD configures the player backend. JELLYFIN_FALLBACK_HOST
names an optional second address. The password is stored by the application
installer in the owner-only secret store. JELLYFIN_OFFLINE_TARGET
(internal or usb:<uuid>) and JELLYFIN_OFFLINE_AUTO_SYNC are applied after the
installation by this setup script.

Web App: WEBAPP_SHOW_COVERS=true shows cover art in the Web App.
WEBAPP_LIBRARY_PAGE_SIZE sets how many library entries a page renders (one of
25, 50, 100, 200 or 500). Both values are written after the installation and
after a configuration restore, then checked against the installed application
configuration.

Security: keep .env private (chmod 600). Prefer storing the
password there instead of passing it on the command line.

Prerequisites on this machine: ssh, sshpass (only for password auth)
EOF
}

# --- Parse command line arguments ---------------------------------------------
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --setup-config)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --setup-config requires a file name." >&2
                exit 2
            fi
            SETUP_CONFIG_FILE="$2"
            shift 2
            ;;
        -s|--source)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --source requires a GitHub URL." >&2
                exit 2
            fi
            SOURCE_URL_ARG="$2"
            shift 2
            ;;
        --rfid-reader)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --rfid-reader requires a value." >&2
                exit 2
            fi
            RFID_READER_ARG="$2"
            shift 2
            ;;
        -c|--config)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --config requires a file name." >&2
                exit 2
            fi
            CONFIG_FILE="$2"
            CONFIG_FILE_CLI="$2"
            shift 2
            ;;
        -r|--reboot)
            DO_REBOOT="true"
            shift
            ;;
        --verify-host-key)
            VERIFY_HOST_KEY="true"
            shift
            ;;
        --show-log)
            SHOW_LOG="true"
            shift
            ;;
        --no-backup)
            BACKUP_ENABLE="false"
            BACKUP_RESTORE="false"
            BACKUP_CLI_SET="true"
            RESTORE_CLI_SET="true"
            shift
            ;;
        --no-restore)
            BACKUP_RESTORE="false"
            RESTORE_CLI_SET="true"
            shift
            ;;
        --restore-config)
            BACKUP_RESTORE_CONFIG="true"
            RESTORE_CONFIG_CLI_SET="true"
            shift
            ;;
        --backup-dir)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --backup-dir requires a directory." >&2
                exit 2
            fi
            BACKUP_ROOT="$2"
            BACKUP_DIR_CLI_SET="true"
            shift 2
            ;;
        --powerblock)
            INSTALL_POWERBLOCK="true"
            POWERBLOCK_CLI_SET="true"
            shift
            ;;
        --no-powerblock)
            INSTALL_POWERBLOCK="false"
            POWERBLOCK_CLI_SET="true"
            shift
            ;;
        --keep-powerblock)
            KEEP_POWERBLOCK="true"
            shift
            ;;
        --powerblock-url)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --powerblock-url requires a URL." >&2
                exit 2
            fi
            POWERBLOCK_URL="$2"
            shift 2
            ;;
        -*)
            echo "ERROR: Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

# --- Read the script configuration (.env) -------------------------
# .env holds the script's own settings: SSH connection data and
# the optional source URL. It contains credentials and is NEVER uploaded to
# the Pi — only the application config is transferred. Command line
# arguments take precedence over values from this file.
get_value_from() {
    local file="$1" key="$2"
    local value=""
    if [[ -f "$file" ]]; then
        value="$(grep -E "^[[:space:]]*${key}=" "$file" \
            | tail -n 1 | cut -d= -f2- \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
    fi
    printf '%s' "$value"
}

PI_HOST="$(get_value_from "$SETUP_CONFIG_FILE" PI_HOST)"
SETUP_SSH_USER="$(get_value_from "$SETUP_CONFIG_FILE" SSH_USER)"
SETUP_SSH_PASSWORD="$(get_value_from "$SETUP_CONFIG_FILE" SSH_PASSWORD)"
SETUP_SOURCE_URL="$(get_value_from "$SETUP_CONFIG_FILE" SOURCE_URL)"
SETUP_APP_CONFIG="$(get_value_from "$SETUP_CONFIG_FILE" APP_CONFIG)"
SETUP_REBOOT="$(get_value_from "$SETUP_CONFIG_FILE" REBOOT)"
SETUP_VERIFY_HOST_KEY="$(get_value_from "$SETUP_CONFIG_FILE" VERIFY_HOST_KEY)"
SETUP_SHOW_LOG="$(get_value_from "$SETUP_CONFIG_FILE" SHOW_LOG)"

# Resolve the SSH connection: command line arguments win over .env
IP="${PI_HOST:-}"
SSH_USER="${SETUP_SSH_USER:-}"
PASSWORD="${SETUP_SSH_PASSWORD:-}"
if [[ ${#POSITIONAL[@]} -ge 1 ]]; then IP="${POSITIONAL[0]}"; fi
if [[ ${#POSITIONAL[@]} -ge 2 ]]; then SSH_USER="${POSITIONAL[1]}"; fi
if [[ ${#POSITIONAL[@]} -ge 3 ]]; then PASSWORD="${POSITIONAL[2]}"; fi

# Application config path and reboot flag from .env (unless the
# command line already set them)
if [[ -z "$CONFIG_FILE_CLI" && -n "$SETUP_APP_CONFIG" ]]; then
    if [[ "$SETUP_APP_CONFIG" == /* ]]; then
        CONFIG_FILE="$SETUP_APP_CONFIG"
    else
        CONFIG_FILE="$(dirname "$SETUP_CONFIG_FILE")/$SETUP_APP_CONFIG"
    fi
fi
[[ "$SETUP_REBOOT" == "true" ]] && DO_REBOOT="true"
[[ "$SETUP_VERIFY_HOST_KEY" == "true" ]] && VERIFY_HOST_KEY="true"
[[ "$SETUP_SHOW_LOG" == "true" ]] && SHOW_LOG="true"

# Backup settings: BACKUP, RESTORE, RESTORE_CONFIG and BACKUP_DIR from the
# setup configuration. Values from the command line win over the file.
backup_load_settings "$SETUP_CONFIG_FILE" \
    "$BACKUP_CLI_SET" "$RESTORE_CLI_SET" "$RESTORE_CONFIG_CLI_SET" "$BACKUP_DIR_CLI_SET"

# --- Validate arguments -------------------------------------------------------
if [[ -z "$IP" || -z "$SSH_USER" ]]; then
    echo "ERROR: IP address and SSH user are required." >&2
    echo "Provide them as arguments or set PI_HOST/SSH_USER in $SETUP_CONFIG_FILE." >&2
    usage >&2
    exit 2
fi
if [[ "$IP" == *" "* ]]; then
    echo "ERROR: '$IP' is not a valid IP address/hostname." >&2
    exit 2
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Application config file not found: $CONFIG_FILE" >&2
    exit 1
fi

# --- Determine source (repository/branch) -------------------------------------
# Reads GIT_USER/GIT_BRANCH from the application config (defaults like the
# official installer: MiczFlor / future3/main). Alternatively the complete
# source can be given as a GitHub URL (--source <url> or SOURCE_URL in
# .env), e.g.:
#   https://github.com/weo-soft/RPi-Jukebox-RFID/tree/future3/feature/installer-noninteractive-plugins
# The URL is split into GIT_USER and GIT_BRANCH — this way both this script
# and the official installer on the Pi fetch the correct source.
# Priority: --source (CLI) > SOURCE_URL (.env) >
#           GIT_USER/GIT_BRANCH (application config)
get_config_value() {
    get_value_from "$CONFIG_FILE" "$1"
}

# Reduces a branch reference to its branch name. Addresses copied from a
# GitHub branch view carry the fully qualified ref ('refs/heads/<branch>'),
# while the installer on the Pi resolves the branch as 'refs/heads/<value>'
# and would look for 'refs/heads/refs/heads/<branch>'.
normalize_branch() {
    local branch="$1"

    while [[ "$branch" == "refs/heads/"* ]]; do
        branch="${branch#refs/heads/}"
    done
    branch="${branch#/}"
    branch="${branch%/}"

    printf '%s' "$branch"
}

# Splits a GitHub URL into GIT_USER and GIT_BRANCH. Accepted forms:
#   https://github.com/<user>/RPi-Jukebox-RFID/tree/<branch>
#   https://raw.githubusercontent.com/<user>/RPi-Jukebox-RFID/<branch>/installation/install-jukebox.sh
# The branch may contain slashes (e.g. future3/feature/xyz).
parse_source_url() {
    local url="$1"
    local rest user_repo user repo branch

    if [[ "$url" == *"raw.githubusercontent.com/"* ]]; then
        # File URL of the installer script: the branch is everything between
        # the repository name and the path of the script.
        rest="${url#*raw.githubusercontent.com/}"
        rest="${rest%%\?*}"   # drop a query string if present
        rest="${rest%/}"
        if [[ "$rest" != *"/installation/install-jukebox.sh" ]]; then
            echo "ERROR: Invalid GitHub URL: $url" >&2
            echo "        Expected format: https://raw.githubusercontent.com/<user>/<repo>/<branch>/installation/install-jukebox.sh" >&2
            return 1
        fi
        rest="${rest%/installation/install-jukebox.sh}"
        # rest is <user>/<repo>/<branch>; the branch may contain slashes
        user="${rest%%/*}"
        rest="${rest#*/}"
        repo="${rest%%/*}"
        branch="${rest#*/}"
    else
        # Strip the protocol and the github.com prefix (also works for
        # "github.com/...", "www.github.com/..." or "http(s)://...")
        rest="${url#*github.com/}"
        if [[ "$rest" == "$url" ]]; then
            echo "ERROR: Invalid GitHub URL: $url" >&2
            echo "        Expected format: https://github.com/<user>/<repo>/tree/<branch>" >&2
            echo "        or:              https://raw.githubusercontent.com/<user>/<repo>/<branch>/installation/install-jukebox.sh" >&2
            return 1
        fi
        rest="${rest%/}"   # remove a trailing slash if present

        if [[ "$rest" != *"/tree/"* ]]; then
            echo "ERROR: Invalid GitHub URL (missing /tree/): $url" >&2
            echo "        Expected format: https://github.com/<user>/<repo>/tree/<branch>" >&2
            return 1
        fi

        user_repo="${rest%%/tree/*}"
        branch="${rest#*/tree/}"
        user="${user_repo%%/*}"
        repo="${user_repo#*/}"
    fi

    branch="$(normalize_branch "$branch")"

    if [[ -z "$user" || -z "$repo" || -z "$branch" ]]; then
        echo "ERROR: Could not parse GitHub URL: $url" >&2
        return 1
    fi
    if [[ "$repo" != "RPi-Jukebox-RFID" ]]; then
        echo "ERROR: The repository must be named 'RPi-Jukebox-RFID' (found: '$repo')." >&2
        echo "        The official installer only supports forks with this name." >&2
        return 1
    fi

    GIT_USER="$user"
    GIT_BRANCH="$branch"
    return 0
}

SOURCE_ORIGIN=""
SOURCE_URL="${SOURCE_URL_ARG:-${SETUP_SOURCE_URL:-}}"
if [[ -n "$SOURCE_URL" ]]; then
    if [[ -n "$SOURCE_URL_ARG" ]]; then
        SOURCE_ORIGIN="--source"
    else
        SOURCE_ORIGIN="SOURCE_URL in $SETUP_CONFIG_FILE"
    fi
    parse_source_url "$SOURCE_URL"
else
    GIT_USER="$(get_config_value GIT_USER)"
    GIT_BRANCH="$(normalize_branch "$(get_config_value GIT_BRANCH)")"
    GIT_USER="${GIT_USER:-MiczFlor}"
    GIT_BRANCH="${GIT_BRANCH:-future3/main}"
    SOURCE_ORIGIN="$CONFIG_FILE"
fi

# URL of the installer script: it is fetched from raw.githubusercontent.com by
# the verification below and by the installation on the Pi.
INSTALLER_URL="https://raw.githubusercontent.com/${GIT_USER}/RPi-Jukebox-RFID/${GIT_BRANCH}/installation/install-jukebox.sh"

# --- RFID reader module: canonical names vs. technical module names ----------
# The official installer understands the TECHNICAL module names (e.g.
# pn532_i2c_py532). This script accepts both the technical module names and the
# human-readable CANONICAL display names (e.g. "PN532 reader via I2C using
# py532 library"). RFID_READER_CANONICAL_NAMES and resolve_rfid_reader_module()
# live in rfid_reader.sh, together with the RFID reader check.

# Build the effective config: remove GIT_USER/GIT_BRANCH (and the RFID reader
# module) from the original application config and append the resolved values.
# This way the official installer on the Pi installs exactly the source this
# script shows — also when --source/SOURCE_URL overrides the config values —
# and the RFID reader module is always written in its technical form. Only
# the application config goes into this file; the setup config (with
# credentials) never does.
EFFECTIVE_CONFIG="$(mktemp /tmp/install_config.XXXXXX.env)"

build_effective_config() {
    local rfid_module enable_rfid resolved_module=""
    rfid_module="${RFID_READER_ARG:-$(get_config_value RFID_READER_MODULE)}"

    # Mirror the official installer's validation: with an enabled reader the
    # module must be set (ENABLE_RFID_READER defaults to true).
    enable_rfid="$(get_config_value ENABLE_RFID_READER)"
    [[ -z "$enable_rfid" ]] && enable_rfid="true"
    if [[ "$enable_rfid" == "true" && -z "$rfid_module" ]]; then
        echo "ERROR: RFID reader is enabled (ENABLE_RFID_READER=true) but no" >&2
        echo "       RFID_READER_MODULE is set." >&2
        echo "Set RFID_READER_MODULE in $CONFIG_FILE to a technical module name" >&2
        echo "or a canonical reader name, or disable the reader with" >&2
        echo "ENABLE_RFID_READER=false." >&2
        exit 1
    fi

    # The reader module, the UPS 3S keys, the PowerBlock switch, the Web App
    # display value and the Jellyfin offline options are handled by this script
    # and are not options of the upstream installer. ENABLE_MCP23017,
    # MCP23017_ADDRESS and MCP23017_I2C_BUS are passed through: the installer
    # enables I2C, adds the overlay and creates the application settings.
    # shellcheck disable=SC2016
    grep -v -E '^[[:space:]]*(GIT_USER|GIT_BRANCH|SOURCE_URL|RFID_READER_MODULE|ENABLE_UPS3S|UPS3S_[A-Z0-9_]+|ENABLE_POWERBLOCK|WEBAPP_SHOW_COVERS|WEBAPP_LIBRARY_PAGE_SIZE|JELLYFIN_OFFLINE_[A-Z0-9_]+)=' \
        "$CONFIG_FILE" > "$EFFECTIVE_CONFIG" || true

    if [[ -n "$rfid_module" ]]; then
        resolved_module="$(resolve_rfid_reader_module "$rfid_module")" || exit 1
        printf "RFID_READER_MODULE='%s'\n" "$resolved_module" >> "$EFFECTIVE_CONFIG"
    fi
    printf "GIT_USER='%s'\nGIT_BRANCH='%s'\n" "$GIT_USER" "$GIT_BRANCH" >> "$EFFECTIVE_CONFIG"

    # Reader settings as they reach the installer, for the reader check
    RFID_EFFECTIVE_ENABLE="$enable_rfid"
    RFID_EFFECTIVE_MODULE="$resolved_module"
    RFID_EFFECTIVE_PARAMS="$(get_config_value RFID_READER_PARAMS)"
    RFID_EFFECTIVE_DEPS="$(get_config_value RFID_READER_DEPS)"
    if [[ -z "$RFID_EFFECTIVE_DEPS" ]]; then
        RFID_EFFECTIVE_DEPS="auto"
    fi
}
build_effective_config

# Safety: the file uploaded to the Pi must NEVER contain SSH credentials or
# other connection data. Abort if the application config contains such keys.
if grep -qE '^[[:space:]]*(SSH_PASSWORD|SSH_USER|PI_HOST|PI_IP|SSHPASS)=' "$EFFECTIVE_CONFIG"; then
    echo "ERROR: The application config ($CONFIG_FILE) contains SSH connection" >&2
    echo "       credentials (SSH_PASSWORD/SSH_USER/PI_HOST/...)." >&2
    echo "       Those belong in $SETUP_CONFIG_FILE and are never uploaded." >&2
    exit 1
fi

# Warn if the setup config (which may contain the SSH password) is readable
# by other users.
if [[ -f "$SETUP_CONFIG_FILE" && -n "$PASSWORD" ]]; then
    perm="$(stat -c '%a' "$SETUP_CONFIG_FILE" 2>/dev/null || true)"
    if [[ -n "$perm" && "$perm" != "600" && "$perm" != "400" && "$perm" != "000" ]]; then
        echo "WARNING: $SETUP_CONFIG_FILE contains credentials but is not restricted" >&2
        echo "         (mode $perm). Consider: chmod 600 $SETUP_CONFIG_FILE" >&2
    fi
fi

# The application config can contain the Jellyfin password. It is uploaded to
# the Pi and is listed in .gitignore; keep it private as well.
if [[ -n "$(get_config_value JELLYFIN_PASSWORD)" ]]; then
    perm="$(stat -c '%a' "$CONFIG_FILE" 2>/dev/null || true)"
    if [[ -n "$perm" && "$perm" != "600" && "$perm" != "400" && "$perm" != "000" ]]; then
        echo "WARNING: $CONFIG_FILE contains a Jellyfin password but is not" >&2
        echo "         restricted (mode $perm). Consider: chmod 600 $CONFIG_FILE" >&2
    fi
fi

# --- Check local prerequisites -------------------------------------------------
if ! command -v ssh >/dev/null 2>&1; then
    echo "ERROR: 'ssh' is not installed (OpenSSH client required)." >&2
    exit 1
fi
if [[ -n "$PASSWORD" ]] && ! command -v sshpass >/dev/null 2>&1; then
    echo "ERROR: 'sshpass' is not installed but is required for" >&2
    echo "        password authentication." >&2
    echo "        Install it e.g. with: sudo apt install sshpass" >&2
    echo "                            or: sudo pacman -S sshpass" >&2
    exit 1
fi

# --- SSH helpers -----------------------------------------------------------------
# Host key handling:
#   VERIFY_HOST_KEY=false (default): the host key is NOT verified. The real
#     known_hosts file is ignored (UserKnownHostsFile=/dev/null) — a differing
#     fingerprint is neither detected nor blocks the connection. This keeps
#     the script working across reimaged Pis, but offers no protection
#     against man-in-the-middle attacks.
#   VERIFY_HOST_KEY=true: the host key is verified against ~/.ssh/known_hosts
#     with StrictHostKeyChecking=accept-new — an unknown host is added
#     silently (no prompt), but a CHANGED key aborts the connection (the
#     script prints a hint: ssh-keygen -R <IP>).
KNOWN_HOSTS_FILE="${HOME}/.ssh/known_hosts"
SSH_OPTS=(
    -o LogLevel=ERROR
    -o ConnectTimeout=15
    -o ServerAliveInterval=60
    -o ServerAliveCountMax=10
)
if [[ "$VERIFY_HOST_KEY" == "true" ]]; then
    mkdir -p "$(dirname "$KNOWN_HOSTS_FILE")"
    touch "$KNOWN_HOSTS_FILE"
    SSH_OPTS+=(-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS_FILE")
else
    SSH_OPTS+=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
fi
SSH_TARGET="${SSH_USER}@${IP}"

# Runs a command remotely. The password is passed via the SSHPASS environment
# variable (not via argv — no problems with special characters and not
# visible in 'ps').
run_remote() {
    local cmd="$1"
    if [[ -n "$PASSWORD" ]]; then
        SSHPASS="$PASSWORD" sshpass -e ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$cmd"
    else
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$cmd"
    fi
}

# Runs a shell snippet on the Pi as root. With a password, sudo reads it from
# stdin; without one, passwordless sudo is required (the official installer
# needs that as well). The snippet must not contain single quotes.
run_remote_sudo() {
    local snippet="$1"
    if [[ -n "$PASSWORD" ]]; then
        printf '%s\n' "$PASSWORD" | SSHPASS="$PASSWORD" sshpass -e ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo -S -p '' bash -c '${snippet}'"
    else
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo -n bash -c '${snippet}'"
    fi
}

# Copies a local file to the Pi through the SSH connection. The destination is
# a plain path chosen by the caller (for example /tmp/ups3s_monitor.py).
run_remote_upload() {
    local source="$1" destination="$2"
    if [[ -n "$PASSWORD" ]]; then
        SSHPASS="$PASSWORD" sshpass -e ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "cat > '${destination}'" < "$source"
    else
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "cat > '${destination}'" < "$source"
    fi
}

print_banner() {
    echo "==============================================================="
    echo "  Phoniebox (RPi-Jukebox-RFID) — Non-interactive Installation"
    echo "==============================================================="
    echo " Target         : ${SSH_TARGET}"
    echo " Config         : ${CONFIG_FILE}"
    if [[ -f "$SETUP_CONFIG_FILE" ]]; then
        echo " Setup config   : ${SETUP_CONFIG_FILE}"
    fi
    if [[ -n "$SOURCE_URL" ]]; then
        echo " Source (URL)   : ${SOURCE_URL}"
    fi
    echo " Source         : ${GIT_USER}/RPi-Jukebox-RFID @ ${GIT_BRANCH}"
    if ! mcp23017_load_settings "$CONFIG_FILE" > /dev/null 2>&1; then
        echo " MCP23017       : invalid configuration"
    elif [[ "$MCP23017_ENABLE" == "true" ]]; then
        echo " MCP23017       : ${MCP23017_ADDRESS} on I2C bus ${MCP23017_BUS}"
    else
        echo " MCP23017       : disabled"
    fi
    if ! ups3s_load_settings "$CONFIG_FILE" > /dev/null 2>&1; then
        echo " UPS 3S         : invalid configuration"
    elif [[ "$UPS3S_ENABLE" == "true" ]]; then
        echo " UPS 3S         : INA219 ${UPS3S_ADDRESS} on I2C bus ${UPS3S_BUS}"
    else
        echo " UPS 3S         : disabled"
    fi
    if [[ "$INSTALL_POWERBLOCK" == "true" && "$KEEP_POWERBLOCK" == "true" ]]; then
        echo " PowerBlock     : install (keep an existing driver)"
    elif [[ "$INSTALL_POWERBLOCK" == "true" ]]; then
        echo " PowerBlock     : install (replace an existing driver)"
    else
        echo " PowerBlock     : disabled"
    fi
    if [[ "$JELLYFIN_ENABLE" == "true" ]]; then
        echo " Jellyfin       : ${JELLYFIN_HOST}"
    else
        echo " Jellyfin       : disabled"
    fi
    if [[ -n "$WEBAPP_SHOW_COVERS" ]]; then
        echo " Cover display  : ${WEBAPP_SHOW_COVERS}"
    else
        echo " Cover display  : unchanged"
    fi
    if [[ -n "$WEBAPP_LIBRARY_PAGE_SIZE" ]]; then
        echo " Library page   : ${WEBAPP_LIBRARY_PAGE_SIZE}"
    else
        echo " Library page   : unchanged"
    fi
    echo " Reboot         : $([ "$DO_REBOOT" = "true" ] && echo "yes (after success)" || echo "no")"
    echo " Host key check : $([ "$VERIFY_HOST_KEY" = "true" ] && echo "yes (accept-new, ${KNOWN_HOSTS_FILE})" || echo "no (not verified)")"
    echo " Detailed log   : $([ "$SHOW_LOG" = "true" ] && echo "yes (live tail of INSTALL-<id>.log)" || echo "no")"
    if [[ "$BACKUP_ENABLE" == "true" ]]; then
        echo " Backup         : settings and cards of an existing installation"
        echo "                  ${BACKUP_ROOT}"
        if [[ "$BACKUP_RESTORE" != "true" ]]; then
            echo " Restore        : none"
        elif [[ "$BACKUP_RESTORE_CONFIG" == "true" ]]; then
            echo " Restore        : cards and configuration files"
        else
            echo " Restore        : registered cards"
        fi
    else
        echo " Backup         : disabled"
    fi
    echo "---------------------------------------------------------------"
}

# --- Test the SSH connection --------------------------------------------------
test_connection() {
    echo ">>> Checking SSH connection to ${SSH_TARGET} ..."
    local out
    if ! out="$(run_remote 'echo "OK: connected to $(hostname) ($(uname -m))"' 2>&1)"; then
        echo "ERROR: SSH connection to ${SSH_TARGET} failed." >&2
        if [[ "$VERIFY_HOST_KEY" == "true" ]] \
            && [[ "$out" == *"REMOTE HOST IDENTIFICATION"* || "$out" == *"Host key verification failed"* ]]; then
            echo "Hint: The host key of ${IP} does not match the entry in ${KNOWN_HOSTS_FILE}." >&2
            echo "      This happens e.g. after reimaging the Pi. Remove the old key:" >&2
            echo "      ssh-keygen -R ${IP}" >&2
        fi
        exit 1
    fi
    echo "    $out"
}

# --- Pre-flight checks on the Pi ----------------------------------------------
preflight() {
    echo ">>> Running pre-flight checks on the Pi ..."
    local preflight_cmd
    preflight_cmd='
        if [ -r /etc/os-release ]; then
            . /etc/os-release
            echo "OS             : ${PRETTY_NAME:-unknown}"
        fi
        echo "Architecture   : $(uname -m)"
        echo "Kernel         : $(uname -r)"
        if command -v python3 >/dev/null 2>&1; then
            python3 --version
        else
            echo "python3        : NOT found"
        fi
        if command -v wget >/dev/null 2>&1; then
            echo "wget           : present"
        else
            echo "wget           : MISSING"
        fi
        if command -v curl >/dev/null 2>&1; then
            echo "curl           : present"
        else
            echo "curl           : MISSING"
        fi
        if command -v apt-get >/dev/null 2>&1; then
            echo "apt-get        : present (Debian/Raspberry Pi OS OK)"
        else
            echo "ERROR: apt-get is missing — the target is not a Debian/Raspberry Pi OS system."
            exit 1
        fi
    '
    run_remote "$preflight_cmd"
}

# --- The jukebox service of an existing installation --------------------------------
# The reader registration of the installer (run_register_rfid_reader.py) exits
# without configuring anything while a jukebox service is active: no reader is
# written to shared/settings/rfid.yaml and no reader dependency is installed.
# An installation over an existing installation finds that service running, so it
# is stopped for the installation and started again afterwards.
JUKEBOX_SERVICE_STOPPED="false"

jukebox_service_state() {
    run_remote 'export XDG_RUNTIME_DIR="/run/user/$(id -u)"; systemctl --user is-active jukebox-daemon 2> /dev/null || true'
}

stop_jukebox_service() {
    local note="${1:-The installer skips the reader registration while the service runs.}"
    local state

    state="$(jukebox_service_state)"
    if [[ "$state" != "active" ]]; then
        return 0
    fi

    echo ">>> Stopping the jukebox service"
    echo "    ${note}"
    if run_remote 'export XDG_RUNTIME_DIR="/run/user/$(id -u)"; systemctl --user stop jukebox-daemon'; then
        JUKEBOX_SERVICE_STOPPED="true"
        echo "    Stopped - the service is started again after the installation."
    else
        echo "WARNING: The jukebox service could not be stopped. The installation" >&2
        echo "         finishes without a reader configuration in that case." >&2
        echo "         Stop it on the Pi and run the setup again:" >&2
        echo "             systemctl --user stop jukebox-daemon" >&2
    fi
}

start_jukebox_service() {
    if [[ "$JUKEBOX_SERVICE_STOPPED" != "true" ]]; then
        return 0
    fi

    echo ""
    echo ">>> Starting the jukebox service again"
    if run_remote 'export XDG_RUNTIME_DIR="/run/user/$(id -u)"; systemctl --user start jukebox-daemon'; then
        JUKEBOX_SERVICE_STOPPED="false"
        echo "    Started."
    else
        echo "WARNING: The jukebox service could not be started again." >&2
        echo "         Start it on the Pi with: systemctl --user start jukebox-daemon" >&2
    fi
    return 0
}

# --- Verify the installation source ----------------------------------------------
# The installer script is fetched from raw.githubusercontent.com on the Pi. This
# check runs before the installer changes anything there, so a branch that does
# not exist is reported together with the setting the value came from.
check_source() {
    echo ">>> Verifying the installation source on the Pi ..."
    echo "    ${INSTALLER_URL}"
    echo "    Source: ${SOURCE_ORIGIN}"

    local response=""
    if response="$(run_remote "wget -O /dev/null --server-response '${INSTALLER_URL}' 2>&1")"; then
        echo "    Source is available: ${GIT_USER}/RPi-Jukebox-RFID @ ${GIT_BRANCH}"
        return 0
    fi

    if [[ "$response" == *"404"* || "$response" == *"Not Found"* ]]; then
        echo "ERROR: The source is not available on GitHub: ${GIT_USER}/RPi-Jukebox-RFID @ ${GIT_BRANCH}" >&2
        echo "       Check the branch name in ${SOURCE_ORIGIN}." >&2
        echo "       The branch may contain slashes (future3/feature/xyz); a leading" >&2
        echo "       'refs/heads/' is removed automatically." >&2
        exit 1
    fi

    if [[ "$response" == *"command not found"* ]]; then
        echo "ERROR: 'wget' is missing on the Pi, so no source can be downloaded there." >&2
        echo "       Install it with: sudo apt install wget" >&2
        exit 1
    fi

    echo "WARNING: The source could not be verified on the Pi." >&2
    echo "         This is a network problem or a rate limit of GitHub for" >&2
    echo "         unauthenticated requests. The installation starts anyway and" >&2
    echo "         downloads the same URL; the installer log names the reason." >&2
    return 0
}

# --- MCP23017 I2C GPIO expander ---------------------------------------------
# The expander is installed by the application installer: the keys
# ENABLE_MCP23017, MCP23017_ADDRESS and MCP23017_I2C_BUS are passed through
# the --config file. This pre-flight step validates them, so an invalid
# address never reaches the boot configuration.
validate_mcp23017() {
    echo ">>> Validating the I2C GPIO expander (MCP23017) settings"
    if ! mcp23017_load_settings "$CONFIG_FILE"; then
        echo "ERROR: Invalid MCP23017 settings in $CONFIG_FILE." >&2
        exit 1
    fi
    if [[ "$MCP23017_ENABLE" == "true" ]]; then
        echo "    ${MCP23017_ADDRESS} on I2C bus ${MCP23017_BUS}; the installer enables I2C and the overlay."
    else
        echo "    Disabled (ENABLE_MCP23017=false)."
    fi
    return 0
}

check_mcp23017() {
    echo ">>> Checking the I2C GPIO expander (MCP23017)"
    if ! mcp23017_load_settings "$CONFIG_FILE"; then
        MCP23017_CHECK_STATUS="invalid configuration"
        return 0
    fi
    if [[ "$MCP23017_ENABLE" != "true" ]]; then
        echo "    Disabled (ENABLE_MCP23017=false)."
        MCP23017_CHECK_STATUS="disabled"
        return 0
    fi
    mcp23017_check || true
}

# --- Waveshare UPS Module 3S (INA219) ---------------------------------------
# The monitor service reads the UPS over I2C; it is installed before the
# application, because it does not depend on it. The application then gets the
# battery block in its configuration, so the Web App shows the charge level.
configure_ups3s() {
    echo ">>> Configuring the Waveshare UPS Module 3S (INA219)"
    if ! ups3s_load_settings "$CONFIG_FILE"; then
        echo "WARNING: Invalid UPS 3S settings; the monitor is not configured." >&2
        UPS3S_CHECK_STATUS="invalid configuration"
        return 0
    fi
    if [[ "$UPS3S_ENABLE" != "true" ]]; then
        echo "    Disabled (ENABLE_UPS3S=false)."
        ups3s_disable || true
        UPS3S_CHECK_STATUS="disabled"
        return 0
    fi
    if ! ups3s_install "$CONFIG_FILE"; then
        echo "WARNING: The UPS 3S configuration failed; the installation continues." >&2
    fi
    return 0
}

check_ups3s() {
    echo ">>> Checking the Waveshare UPS Module 3S (INA219)"
    if ! ups3s_load_settings "$CONFIG_FILE"; then
        UPS3S_CHECK_STATUS="invalid configuration"
        return 0
    fi
    if [[ "$UPS3S_ENABLE" != "true" ]]; then
        echo "    Disabled (ENABLE_UPS3S=false)."
        UPS3S_CHECK_STATUS="disabled"
        return 0
    fi
    ups3s_check || true
}

# Enables the battery display of the application after the installation. The
# configuration is written only once the application directory exists.
configure_ups3s_app() {
    echo ">>> Enabling the battery display in the application"
    if ! ups3s_load_settings "$CONFIG_FILE"; then
        echo "WARNING: Invalid UPS 3S settings; the display is not configured." >&2
        UPS3S_APP_STATUS="invalid configuration"
        return 0
    fi
    if [[ "$UPS3S_ENABLE" != "true" ]]; then
        echo "    Disabled (ENABLE_UPS3S=false)."
        ups3s_remove_app || true
    elif ! ups3s_configure_app "$CONFIG_FILE"; then
        echo "WARNING: The battery display could not be configured; the installation continues." >&2
        return 0
    fi
    if ! ups3s_restart_app; then
        echo "WARNING: Restart the jukebox service to load the battery configuration." >&2
    fi
    return 0
}

# --- Backup and restore of the settings and the card database -----------------
# The installation removes the directory of an existing installation, including
# its card database and its configuration. The backup runs before that step and
# keeps a copy on this machine; the restore merges the cards back afterwards.
backup_existing_installation() {
    echo ""
    echo ">>> Backing up the settings and the cards of an existing installation"

    if [[ "$BACKUP_ENABLE" != "true" ]]; then
        echo "    Disabled."
        BACKUP_STATUS="disabled"
        return 0
    fi

    backup_prepare "$IP"
    if ! backup_collect; then
        echo "ERROR: The settings of the existing installation could not be backed up." >&2
        echo "       Nothing was changed on the Pi. Fix the problem and run the script" >&2
        echo "       again, or install without a backup with '--no-backup'." >&2
        exit 1
    fi

    if [[ "$BACKUP_STATUS" == "created" ]]; then
        echo "    directory : ${BACKUP_RUN_DIR}"
        echo "    revision  : ${BACKUP_REVISION:-unknown}"
        echo "    files     : ${BACKUP_FILE_COUNT} in ${BACKUP_APP_DIR}/${BACKUP_SETTINGS_DIR}"
        echo "    cards     : ${BACKUP_CARD_COUNT} registered card(s)"
        return 0
    fi
    if [[ "$BACKUP_STATUS" == "no existing installation" ]]; then
        echo "    No existing installation on the Pi - nothing to back up."
        return 0
    fi

    echo "ERROR: The settings of the existing installation could not be backed up (${BACKUP_STATUS})." >&2
    echo "       Nothing was changed on the Pi. Fix the problem and run the script" >&2
    echo "       again, or install without a backup with '--no-backup'." >&2
    exit 1
}

# Re-applies the expander settings of the application config after the
# configuration files were restored: the installer derived them from the
# application config, and the restored files may carry older values.
reapply_mcp23017_settings() {
    local script result

    if [[ "$BACKUP_RESTORE_CONFIG" != "true" ]]; then
        return 0
    fi
    if ! mcp23017_load_settings "$CONFIG_FILE" > /dev/null 2>&1; then
        return 0
    fi
    if [[ "$MCP23017_ENABLE" != "true" ]]; then
        return 0
    fi

    script="$(cat <<'SCRIPT'
#!/bin/bash
bus="$1"
address="$2"
app="$HOME/RPi-Jukebox-RFID"
helper="$app/installation/helpers/mcp23017_settings.py"

if [ ! -f "$helper" ]; then
    echo "helper=missing"
    exit 0
fi
python="$app/.venv/bin/python"
if [ ! -x "$python" ]; then
    python=/usr/bin/python3
fi
if ! "$python" "$helper" module "$app/shared/settings/jukebox.yaml" > /dev/null 2>&1; then
    echo "module=failed"
    exit 0
fi
if ! "$python" "$helper" device "$app/shared/settings/mcp23017.yaml" "$bus" "$address" > /dev/null 2>&1; then
    echo "device=failed"
    exit 0
fi
echo "applied"
SCRIPT
)"

    result="$(backup_run_remote_script "$script" "$MCP23017_BUS" "$MCP23017_ADDRESS")" || true
    case "$result" in
        applied)
            echo "    expander  : ${MCP23017_ADDRESS} on I2C bus ${MCP23017_BUS} re-applied to the restored configuration"
            ;;
        helper=missing)
            echo "    expander  : the installation has no helper to re-apply the settings; check them manually"
            ;;
        *)
            echo "WARNING: The MCP23017 settings could not be re-applied to the restored configuration." >&2
            ;;
    esac
    return 0
}

# Restores the card database (and, on request, the configuration files) after
# the installation. The jukebox service is stopped during the restore: it
# writes its card database back on exit, which would overwrite the restored
# file.
restore_backup() {
    echo ""
    echo ">>> Restoring the backup"

    if [[ "$BACKUP_AVAILABLE" != "true" ]]; then
        echo "    Nothing to restore (${BACKUP_STATUS})."
        return 0
    fi
    if [[ "$BACKUP_RESTORE" != "true" ]]; then
        RESTORE_CARDS_STATUS="disabled"
        RESTORE_CONFIG_STATUS="disabled"
        echo "    Disabled. The backup stays in ${BACKUP_RUN_DIR}."
        return 0
    fi

    if [[ "$(jukebox_service_state)" == "active" ]]; then
        stop_jukebox_service "The backup is restored while the service is stopped."
    fi

    if [[ "$BACKUP_RESTORE_CONFIG" == "true" ]]; then
        backup_restore_config
        echo "    configuration : ${RESTORE_CONFIG_STATUS} (${RESTORE_CONFIG_COUNT} file(s))"
        reapply_mcp23017_settings
    else
        echo "    configuration : not restored (--restore-config enables this)"
    fi

    backup_restore_cards
    echo "    cards         : ${RESTORE_CARDS_STATUS}"
    if [[ "$RESTORE_CARDS_STATUS" == "restored" ]]; then
        echo "                    ${RESTORE_CARD_COUNT} card(s) in the database, ${RESTORE_CARD_ADDED} added from the backup"
    fi
    return 0
}

# --- Check the RFID reader --------------------------------------------------------
# Compares the RFID reader of the application config with the hardware on the Pi.
# 'pre' runs before the installation, so a wrong reader module can still be
# corrected for this run. 'post' runs after the installation and compares the
# reader configuration the installer wrote with the settings of this setup.
# Both stages only warn; the installation itself stays unchanged.
check_rfid_reader() {
    local stage="$1"

    echo ">>> Checking the RFID reader configuration ($stage)"
    RFID_CHECK_CONFIG_FILE="$CONFIG_FILE"
    RFID_CHECK_STAGE="$stage"
    RFID_CHECK_ENABLE="$RFID_EFFECTIVE_ENABLE"
    RFID_CHECK_MODULE="$RFID_EFFECTIVE_MODULE"
    RFID_CHECK_PARAMS="$RFID_EFFECTIVE_PARAMS"
    RFID_CHECK_DEPS="$RFID_EFFECTIVE_DEPS"
    rfid_check_prepare
    rfid_check_hardware
    rfid_check_configured_reader
    if [[ "$stage" == "post" ]]; then
        rfid_check_installed_configuration
    fi
    rfid_check_summary
}

# --- Upload the configuration ---------------------------------------------------
upload_config() {
    echo ">>> Uploading config to /tmp/install_config.env ..."
    REMOTE_INSTALL_CONFIG_UPLOADED="true"
    if [[ -n "$PASSWORD" ]]; then
        SSHPASS="$PASSWORD" sshpass -e ssh "${SSH_OPTS[@]}" "$SSH_TARGET" \
            "umask 077; cat > /tmp/install_config.env && chmod 600 /tmp/install_config.env" \
            < "$EFFECTIVE_CONFIG"
    else
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" \
            "umask 077; cat > /tmp/install_config.env && chmod 600 /tmp/install_config.env" \
            < "$EFFECTIVE_CONFIG"
    fi
    echo "    Config uploaded ($(wc -l < "$EFFECTIVE_CONFIG") lines)."
}

# --- Run the installer ------------------------------------------------------------
# Streams the installer's console output and, once the installer announces its
# detailed log file (INSTALLATION_LOGFILE=...), tails that log LIVE in a
# parallel SSH session until the installation finishes (--show-log).
run_installer_with_log() {
    local install_cmd="$1"
    local log_file="" tail_pid=""

    # shellcheck disable=SC2031
    if ! run_remote "$install_cmd" | {
        while IFS= read -r line; do
            echo "$line"
            if [[ -z "$log_file" && "$line" == INSTALLATION_LOGFILE=* ]]; then
                log_file="${line#INSTALLATION_LOGFILE=}"
                echo ""
                echo ">>> Detailed install log: ${log_file}"
                echo ">>> (live tail — ends when the installation finishes)"
                echo ""
                # stdin </dev/null is essential: the background ssh must NOT
                # inherit the pipeline as its stdin. OpenSSH sets its stdin to
                # non-blocking, which would make the shared pipe non-blocking
                # too — our 'while read' loop would then fail with
                # "read: 0: read error: Resource temporarily unavailable" and
                # the tail would steal installer output from the pipe.
                run_remote "tail -n +1 -f '${log_file}'" < /dev/null &
                tail_pid=$!
            fi
        done
        # Stop the log tail once the installer's output stream has ended.
        if [[ -n "$tail_pid" ]]; then
            kill "$tail_pid" 2>/dev/null || true
            wait "$tail_pid" 2>/dev/null || true
        fi
    }; then
        return 1
    fi
    return 0
}

run_installer() {
    local install_cmd
    # TERM=dumb silences the installer's 'clear' calls (no TTY over SSH) —
    # otherwise it prints "TERM environment variable not set." repeatedly.
    install_cmd="export TERM=dumb; wget -qO /tmp/install-jukebox.sh \
        ${INSTALLER_URL} \
        && bash /tmp/install-jukebox.sh --config /tmp/install_config.env"
    echo ">>> Starting installation (non-interactive, --config) ..."
    echo "    Duration: approx. 20-60 minutes. Do not interrupt the connection!"
    if [[ "$SHOW_LOG" == "true" ]]; then
        echo "    Detailed log (~/INSTALL-<id>.log) will be shown as soon as it is created."
    fi
    echo "---------------------------------------------------------------"
    if [[ "$SHOW_LOG" == "true" ]]; then
        if ! run_installer_with_log "$install_cmd"; then
            echo "---------------------------------------------------------------" >&2
            echo "ERROR: The installation failed." >&2
            echo "The installation log on the Pi (INSTALL-<id>.log) contains details." >&2
            exit 1
        fi
    elif ! run_remote "$install_cmd"; then
        echo "---------------------------------------------------------------" >&2
        echo "ERROR: The installation failed." >&2
        echo "The installation log on the Pi (INSTALL-<id>.log) contains details." >&2
        exit 1
    fi
    echo "---------------------------------------------------------------"
}

# --- Optional: reboot ---------------------------------------------------------------
reboot_pi() {
    if [[ "$(detect_powerblock)" == "yes" ]]; then
        echo ">>> PowerBlock detected: shutting the Raspberry Pi down"
        echo "    A software reboot would release the power latch and switch the Pi off."
        if run_remote_sudo "systemctl poweroff"; then
            echo "    Shutdown triggered. Start the Pi again with the PowerBlock button."
        else
            echo "WARNING: Could not trigger the shutdown automatically" >&2
            echo "         (sudo password required?). Shut the Pi down manually." >&2
        fi
        print_powerblock_boot_note
        return 0
    fi
    echo ">>> Rebooting the Raspberry Pi ..."
    if run_remote "sudo -n reboot"; then
        echo "    Reboot triggered. The Pi will be reachable again shortly."
    else
        echo "WARNING: Could not trigger the reboot automatically" >&2
        echo "         (sudo password required?)." >&2
        echo "         Please reboot the Pi manually: sudo reboot" >&2
    fi
}

# The USB storage service is installed by the application installer. This check
# is informational: a missing service never fails the installation.
check_usb_storage() {
    local enabled service_state status_state

    enabled="$(get_config_value ENABLE_USB_STORAGE)"
    if [[ -z "${enabled}" ]]; then
        enabled="true"
    fi
    if [[ "${enabled}" != "true" ]]; then
        echo ">>> USB storage: disabled in the configuration, skipping the check"
        USB_STORAGE_CHECK_STATUS="disabled"
        return 0
    fi

    echo ">>> Checking the USB storage service ..."
    service_state="$(run_remote 'systemctl is-active phoniebox-usb-storage.service 2>/dev/null || true')"
    status_state="$(run_remote 'test -r /run/phoniebox-usb-storage.json && echo readable || echo missing')"
    if [[ "${service_state}" == "active" && "${status_state}" == "readable" ]]; then
        echo "    Service active, status file readable."
        USB_STORAGE_CHECK_STATUS="active"
    else
        echo "WARNING: USB storage service is '${service_state}', status file is ${status_state}." >&2
        echo "         Check on the Pi: systemctl status phoniebox-usb-storage.service" >&2
        USB_STORAGE_CHECK_STATUS="warning"
    fi
    return 0
}

# =============================================================================
# Main flow
# =============================================================================
if ! powerblock_load_settings "$CONFIG_FILE"; then
    exit 1
fi
if [[ "$POWERBLOCK_CLI_SET" != "true" ]]; then
    INSTALL_POWERBLOCK="$POWERBLOCK_ENABLE"
fi
if ! jellyfin_load_settings "$CONFIG_FILE"; then
    exit 1
fi
if ! webapp_load_settings "$CONFIG_FILE"; then
    exit 1
fi
print_banner
test_connection
preflight
check_source
validate_mcp23017
if [[ "$INSTALL_POWERBLOCK" == "true" ]]; then
    install_powerblock
else
    echo ">>> PowerBlock driver: disabled in the configuration, skipping the installation"
fi
configure_ups3s
stop_jukebox_service
backup_existing_installation
check_rfid_reader pre
upload_config
run_installer
check_rfid_reader post
check_usb_storage
check_mcp23017
restore_backup
if [[ "$BACKUP_RESTORE_CONFIG" == "true" && "$BACKUP_AVAILABLE" == "true" ]]; then
    jellyfin_restore_connection
fi
webapp_apply_settings
configure_ups3s_app
configure_jellyfin_offline
start_jukebox_service
check_jellyfin
check_webapp
check_ups3s

echo ""
echo "==============================================================="
echo "  Installation completed successfully!"
echo "==============================================================="
echo " The installation log is on the Pi at ~/INSTALL-<id>.log"
echo " (the path was printed during the installation: INSTALLATION_LOGFILE=...)."
echo ""
echo " RFID reader    : ${RFID_CHECK_STATUS:-${RFID_EFFECTIVE_MODULE:-not configured}}"
if [[ "${RFID_CHECK_WARNINGS:-0}" -gt 0 ]]; then
    echo "                  ${RFID_CHECK_WARNINGS} warning(s) - see the reader check above"
fi
echo " MCP23017       : ${MCP23017_CHECK_STATUS:-not checked}"
if [[ "${MCP23017_CHECK_WARNINGS:-0}" -gt 0 ]]; then
    echo "                  ${MCP23017_CHECK_WARNINGS} warning(s) - see the expander check above"
fi
echo " UPS 3S         : ${UPS3S_CHECK_STATUS:-not checked}"
if [[ "${UPS3S_CHECK_WARNINGS:-0}" -gt 0 ]]; then
    echo "                  ${UPS3S_CHECK_WARNINGS} warning(s) - see the UPS check above"
fi
echo " USB storage    : ${USB_STORAGE_CHECK_STATUS:-not checked}"
echo " Battery display: ${UPS3S_APP_STATUS:-not configured}"
if [[ "$INSTALL_POWERBLOCK" == "true" ]]; then
    echo " PowerBlock     : installed (see above)"
else
    echo " PowerBlock     : disabled"
fi
echo " Jellyfin       : ${JELLYFIN_CHECK_STATUS:-not checked}"
if [[ "${JELLYFIN_CHECK_WARNINGS:-0}" -gt 0 ]]; then
    echo "                  ${JELLYFIN_CHECK_WARNINGS} warning(s) - see the Jellyfin check above"
fi
echo " Cover display  : ${WEBAPP_CHECK_STATUS:-not checked}"
if [[ "${WEBAPP_CHECK_WARNINGS:-0}" -gt 0 ]]; then
    echo "                  ${WEBAPP_CHECK_WARNINGS} warning(s) - see the cover check above"
fi
echo " Library page   : ${WEBAPP_CHECK_STATUS:-not checked}"
if [[ "$BACKUP_STATUS" == "created" ]]; then
    echo " Backup         : ${BACKUP_RUN_DIR}"
elif [[ "$BACKUP_STATUS" == "no existing installation" ]]; then
    echo " Backup         : no existing installation"
elif [[ "$BACKUP_STATUS" == "disabled" ]]; then
    echo " Backup         : disabled"
else
    echo " Backup         : ${BACKUP_STATUS}"
fi
if [[ "$BACKUP_STATUS" == "created" ]]; then
    if [[ "$RESTORE_CARDS_STATUS" == "restored" ]]; then
        echo " Cards          : ${RESTORE_CARD_COUNT} card(s) in the database (${RESTORE_CARD_ADDED} from the backup)"
    else
        echo " Cards          : ${RESTORE_CARDS_STATUS}"
    fi
    if [[ "$BACKUP_RESTORE_CONFIG" == "true" ]]; then
        echo " Configuration  : ${RESTORE_CONFIG_STATUS} (${RESTORE_CONFIG_COUNT} file(s))"
    fi
fi
echo ""
echo " Continue with the configuration:"
echo "   https://github.com/${GIT_USER}/RPi-Jukebox-RFID/blob/${GIT_BRANCH}/documentation/builders/configuration.md"
echo ""
if [[ "$DO_REBOOT" == "true" ]]; then
    reboot_pi
else
    echo " Note: The Raspberry Pi should now be rebooted"
    echo "          (e.g. with --reboot or manually 'sudo reboot')."
    if [[ "$(detect_powerblock)" == "yes" ]]; then
        print_powerblock_boot_note
    fi
fi
echo "==============================================================="
