#!/usr/bin/env bash
# =============================================================================
# backup.sh
# -----------------------------------------------------------------------------
# Backup and restore of the application settings and the RFID card database.
#
# The helper is sourced by setup-phoniebox.sh and by quick-setup.sh. Before the
# installation removes an existing installation, it copies the settings
# directory of that installation to this machine. After the installation it
# merges the registered cards back into the fresh card database and, on
# request, restores the configuration files and the playback history as well.
#
# The caller provides:
#   run_remote <command>               runs a shell command on the Pi
#   run_remote_upload <source> <dest>  copies a local file to the Pi
#
# Entry points:
#   backup_load_settings <config> <backup cli> <restore cli> <config cli> <dir cli>
#   backup_prepare <host>              names this run's backup directory
#   backup_collect                     downloads the settings of the installation
#   backup_restore_config              restores the configuration files
#   backup_restore_cards               merges the card database back
#   backup_merge_cards <backup> <current> <output>
#
# The backup stays on the machine that runs the setup:
#   <backup dir>/<host>-<timestamp>/shared/settings/...
#   <backup dir>/<host>-<timestamp>/settings.tar.gz
#   <backup dir>/<host>-<timestamp>/backup-info.txt
#
# Only the settings directory is copied. The music library is not part of the
# backup.
# =============================================================================

BACKUP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DEFAULT_DIR="${BACKUP_SCRIPT_DIR}/backups"

# Paths of the application on the Pi, relative to the home directory of the
# SSH user.
BACKUP_APP_DIR="${BACKUP_APP_DIR:-RPi-Jukebox-RFID}"
BACKUP_SETTINGS_DIR="${BACKUP_SETTINGS_DIR:-shared/settings}"

# Name of the card database inside the settings directory.
BACKUP_CARDS_FILENAME="cards.yaml"

# Playback history database inside the settings directory.
BACKUP_HISTORY_FILENAME="playback_history.sqlite"

# State of the last backup and restore, used by the callers for their reports.
BACKUP_ENABLE="${BACKUP_ENABLE:-true}"
BACKUP_RESTORE="${BACKUP_RESTORE:-true}"
BACKUP_RESTORE_CONFIG="${BACKUP_RESTORE_CONFIG:-false}"
BACKUP_ROOT="${BACKUP_ROOT:-}"
BACKUP_HOST=""
BACKUP_RUN_DIR=""
BACKUP_REMOTE_HOME=""
BACKUP_STATUS="not checked"
BACKUP_AVAILABLE="false"
BACKUP_REVISION=""
BACKUP_FILE_COUNT=0
BACKUP_CARD_COUNT=0
BACKUP_CARD_FILE=""
BACKUP_WARNINGS=0
RESTORE_CARDS_STATUS="not checked"
RESTORE_CARD_COUNT=0
RESTORE_CARD_ADDED=0
RESTORE_CONFIG_STATUS="not checked"
RESTORE_CONFIG_COUNT=0

backup_warn() {
    echo "WARNING: $*" >&2
    BACKUP_WARNINGS=$(( BACKUP_WARNINGS + 1 ))
}

# Reads a KEY=VALUE entry from a flat configuration file.
backup_config_value() {
    local file="$1" key="$2" value=""

    if [[ -f "$file" ]]; then
        value="$(grep -E "^[[:space:]]*${key}=" "$file" \
            | tail -n 1 | cut -d= -f2- \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
    fi
    printf '%s' "$value"
}

# Applies BACKUP, RESTORE, RESTORE_CONFIG and BACKUP_DIR from the setup
# configuration. The arguments tell whether the command line already set the
# corresponding value ('true'); a value from the command line wins over the
# configuration file.
backup_load_settings() {
    local config="$1"
    local backup_cli="${2:-false}" restore_cli="${3:-false}"
    local restore_config_cli="${4:-false}" dir_cli="${5:-false}"
    local value config_dir

    if [[ "$backup_cli" != "true" ]]; then
        value="$(backup_config_value "$config" BACKUP)"
        case "$value" in
            true) BACKUP_ENABLE="true" ;;
            false) BACKUP_ENABLE="false" ;;
            "") ;;
            *) backup_warn "Ignoring invalid BACKUP value in ${config}: '${value}' (expected true or false)." ;;
        esac
    fi

    if [[ "$restore_cli" != "true" ]]; then
        value="$(backup_config_value "$config" RESTORE)"
        case "$value" in
            true) BACKUP_RESTORE="true" ;;
            false) BACKUP_RESTORE="false" ;;
            "") ;;
            *) backup_warn "Ignoring invalid RESTORE value in ${config}: '${value}' (expected true or false)." ;;
        esac
    fi

    if [[ "$restore_config_cli" != "true" ]]; then
        value="$(backup_config_value "$config" RESTORE_CONFIG)"
        case "$value" in
            true) BACKUP_RESTORE_CONFIG="true" ;;
            false) BACKUP_RESTORE_CONFIG="false" ;;
            "") ;;
            *) backup_warn "Ignoring invalid RESTORE_CONFIG value in ${config}: '${value}' (expected true or false)." ;;
        esac
    fi

    if [[ "$dir_cli" != "true" ]]; then
        value="$(backup_config_value "$config" BACKUP_DIR)"
        if [[ -n "$value" ]]; then
            if [[ "$value" == /* ]]; then
                BACKUP_ROOT="$value"
            else
                config_dir="$(cd "$(dirname "$config")" && pwd)"
                BACKUP_ROOT="${config_dir}/${value}"
            fi
        fi
    fi

    if [[ -z "$BACKUP_ROOT" ]]; then
        BACKUP_ROOT="$BACKUP_DEFAULT_DIR"
    fi
    return 0
}

# Names the directory of this run. The directory is created by
# backup_collect(), and only when an installation exists.
backup_prepare() {
    local host="$1" safe stamp candidate

    safe="$(printf '%s' "$host" | sed 's/[^A-Za-z0-9._-]/_/g')"
    if [[ -z "$safe" ]]; then
        safe="phoniebox"
    fi
    stamp="$(date +%Y%m%d-%H%M%S)"
    candidate="${BACKUP_ROOT%/}/${safe}-${stamp}"
    if [[ -e "$candidate" ]]; then
        candidate="${candidate}-$$"
    fi

    BACKUP_HOST="$host"
    BACKUP_RUN_DIR="$candidate"
    BACKUP_STATUS="not collected"
    BACKUP_AVAILABLE="false"
    return 0
}

# Runs a base64-encoded script on the Pi. Arguments are restricted to values
# that need no shell quoting.
backup_run_remote_script() {
    local script="$1" encoded args="" arg

    if ! declare -F run_remote > /dev/null; then
        echo "ERROR: run_remote() is not defined." >&2
        return 1
    fi

    shift
    encoded="$(printf '%s' "$script" | base64 | tr -d '\n')"
    for arg in "$@"; do
        if [[ ! "$arg" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
            echo "ERROR: unsafe argument for a remote script: $arg" >&2
            return 1
        fi
        args+=" ${arg}"
    done

    run_remote "echo ${encoded} | base64 -d | bash -s --${args}"
}

# Reads the installation state and the home directory on the Pi.
backup_probe() {
    local script

    script="$(cat <<'PROBE'
#!/bin/bash
app="$1"
settings="$2"
base="$HOME/$app"

printf 'home=%s\n' "$HOME"
if [ ! -d "$base/$settings" ]; then
    echo 'installation=missing'
    exit 0
fi
echo 'installation=present'
printf 'revision=%s\n' "$(git -C "$base" rev-parse --short HEAD 2>/dev/null || echo unknown)"
PROBE
)"

    backup_run_remote_script "$script" "$BACKUP_APP_DIR" "$BACKUP_SETTINGS_DIR"
}

backup_probe_value() {
    local state="$1" key="$2"

    printf '%s\n' "$state" | sed -n "s/^${key}=//p" | tail -n 1
}

# Counts the top-level entries of a card database. '{}' and document markers
# do not count.
backup_count_cards() {
    local file="$1"

    awk '
        function iskey(line,   trimmed) {
            trimmed = line
            gsub(/^[ \t]+|[ \t]+$/, "", trimmed)
            if (trimmed == "" || substr(trimmed, 1, 1) == "#") return 0
            if (trimmed == "---" || trimmed == "...") return 0
            if (trimmed ~ /^[%[{]/) return 0
            if (line !~ /^[^ \t]/) return 0
            if (line !~ /:/) return 0
            return 1
        }
        iskey($0) { count++ }
        END { print count + 0 }
    ' "$file"
}

# Merges the card entries of a backup into the current card database: entries
# of the current database win, entries that only exist in the backup are
# appended. Comments and the YAML structure of the current file are kept.
backup_merge_cards() {
    local source="$1" current="$2" output="$3"
    local program temporary_current=""

    if [[ ! -f "$current" ]]; then
        temporary_current="$(mktemp)"
        current="$temporary_current"
    fi

    program="$(cat <<'AWK'
function iskey(line,   trimmed) {
    trimmed = line
    gsub(/^[ \t]+|[ \t]+$/, "", trimmed)
    if (trimmed == "" || substr(trimmed, 1, 1) == "#") return 0
    if (trimmed == "---" || trimmed == "...") return 0
    if (trimmed ~ /^[%[{]/) return 0
    if (line !~ /^[^ \t]/) return 0
    if (line !~ /:/) return 0
    return 1
}
function normkey(line,   key) {
    key = line
    sub(/[ \t]*:.*$/, "", key)
    gsub(/^[ \t]+|[ \t]+$/, "", key)
    if (key ~ /^".*"$/ || key ~ /^'\''.*'\''$/) {
        key = substr(key, 2, length(key) - 2)
    }
    return key
}
function flush( ) {
    if (!started) return
    if (!(key in current)) {
        if (printed > 0) print ""
        printf "%s", block
        printed++
        added++
    }
    started = 0
    block = ""
    key = ""
}
FILENAME == current_file {
    line = $0
    trimmed = line
    gsub(/^[ \t]+|[ \t]+$/, "", trimmed)
    if (trimmed == "{}") { empty = 1; next }
    if (iskey(line)) current[normkey(line)] = 1
    print line
    printed++
    next
}
{
    line = $0
    trimmed = line
    gsub(/^[ \t]+|[ \t]+$/, "", trimmed)
    if (trimmed == "{}" || trimmed == "---" || trimmed == "...") next
    if (trimmed == "" || substr(trimmed, 1, 1) == "#") {
        if (!started) { pending = pending line "\n"; next }
        block = block line "\n"
        next
    }
    if (iskey(line)) {
        flush()
        started = 1
        key = normkey(line)
        block = pending line "\n"
        pending = ""
        next
    }
    if (started) { block = block line "\n"; next }
}
END {
    flush()
}
AWK
)"

    if ! awk -v current_file="$current" "$program" "$current" "$source" > "$output"; then
        [[ -n "$temporary_current" ]] && rm -f "$temporary_current"
        return 1
    fi
    [[ -n "$temporary_current" ]] && rm -f "$temporary_current"
    return 0
}

# Writes the metadata next to the collected settings.
backup_write_info() {
    {
        printf 'host=%s\n' "$BACKUP_HOST"
        printf 'date=%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
        printf 'revision=%s\n' "${BACKUP_REVISION:-unknown}"
        printf 'settings=%s/%s\n' "$BACKUP_APP_DIR" "$BACKUP_SETTINGS_DIR"
        printf 'files=%s\n' "$BACKUP_FILE_COUNT"
        printf 'cards=%s\n' "$BACKUP_CARD_COUNT"
    } > "${BACKUP_RUN_DIR}/backup-info.txt"
}

# Downloads the settings directory of an existing installation into this run's
# backup directory. Sets BACKUP_STATUS and BACKUP_AVAILABLE.
backup_collect() {
    local state installation remote_home archive

    BACKUP_AVAILABLE="false"
    if [[ "$BACKUP_ENABLE" != "true" ]]; then
        BACKUP_STATUS="disabled"
        return 0
    fi

    if ! state="$(backup_probe)"; then
        BACKUP_STATUS="probe failed"
        backup_warn "Could not read the installation state on the Pi."
        return 1
    fi

    installation="$(backup_probe_value "$state" installation)"
    if [[ "$installation" != "present" ]]; then
        BACKUP_STATUS="no existing installation"
        return 0
    fi

    remote_home="$(backup_probe_value "$state" home)"
    if [[ "$remote_home" != /* ]]; then
        BACKUP_STATUS="probe failed"
        backup_warn "Could not determine the home directory on the Pi."
        return 1
    fi
    BACKUP_REMOTE_HOME="$remote_home"
    BACKUP_REVISION="$(backup_probe_value "$state" revision)"

    if ! mkdir -p -m 700 "$BACKUP_RUN_DIR"; then
        BACKUP_STATUS="backup directory failed"
        backup_warn "Cannot create the backup directory: ${BACKUP_RUN_DIR}"
        return 1
    fi

    archive="${BACKUP_RUN_DIR}/settings.tar.gz"
    if ! run_remote "tar -czf - -C \"\$HOME/${BACKUP_APP_DIR}\" ${BACKUP_SETTINGS_DIR}" \
            < /dev/null > "$archive"; then
        BACKUP_STATUS="download failed"
        backup_warn "Could not download ${BACKUP_APP_DIR}/${BACKUP_SETTINGS_DIR} from the Pi."
        return 1
    fi
    if ! tar -tzf "$archive" | awk -v prefix="${BACKUP_SETTINGS_DIR}/" '
            BEGIN { ok = 1 }
            {
                if ($0 != substr(prefix, 1, length(prefix) - 1) && index($0, prefix) != 1) ok = 0
                if ($0 ~ /(^|\/)\.\.(\/|$)/) ok = 0
            }
            END { exit !ok }
        '; then
        BACKUP_STATUS="extract failed"
        backup_warn "The downloaded backup archive contains unexpected paths."
        return 1
    fi
    if ! tar -xzf "$archive" -C "$BACKUP_RUN_DIR"; then
        BACKUP_STATUS="extract failed"
        backup_warn "The downloaded backup archive is not a valid tar archive."
        return 1
    fi
    if [[ ! -d "${BACKUP_RUN_DIR}/${BACKUP_SETTINGS_DIR}" ]]; then
        BACKUP_STATUS="extract failed"
        backup_warn "The downloaded backup does not contain ${BACKUP_SETTINGS_DIR}."
        return 1
    fi

    BACKUP_FILE_COUNT="$(find "${BACKUP_RUN_DIR}/${BACKUP_SETTINGS_DIR}" -maxdepth 1 -type f | wc -l)"
    BACKUP_FILE_COUNT="${BACKUP_FILE_COUNT//[[:space:]]/}"
    BACKUP_CARD_FILE="${BACKUP_RUN_DIR}/${BACKUP_SETTINGS_DIR}/${BACKUP_CARDS_FILENAME}"
    if [[ -f "$BACKUP_CARD_FILE" ]]; then
        BACKUP_CARD_COUNT="$(backup_count_cards "$BACKUP_CARD_FILE")"
    else
        BACKUP_CARD_COUNT=0
    fi

    backup_write_info
    BACKUP_AVAILABLE="true"
    BACKUP_STATUS="created"
    return 0
}

# Restores the configuration files and the playback history from the backup.
# The card database and the reader configuration are not part of this step:
# the cards are merged separately, and the reader is configured from the
# application config.
backup_restore_config() {
    local settings file files=() failed=0 count=0
    local settings_parent settings_name backup_archive

    RESTORE_CONFIG_STATUS="not checked"
    RESTORE_CONFIG_COUNT=0

    if [[ "$BACKUP_RESTORE_CONFIG" != "true" ]]; then
        RESTORE_CONFIG_STATUS="disabled"
        return 0
    fi
    if [[ "$BACKUP_AVAILABLE" != "true" ]]; then
        RESTORE_CONFIG_STATUS="no backup"
        return 0
    fi

    settings="${BACKUP_RUN_DIR}/${BACKUP_SETTINGS_DIR}"
    if [[ ! -d "$settings" ]]; then
        RESTORE_CONFIG_STATUS="no backup"
        return 0
    fi

    mapfile -t files < <(find "$settings" -maxdepth 1 -type f \
        \( -name '*.yaml' -o -name '*.yml' \
           -o -name "$BACKUP_HISTORY_FILENAME" \) \
        ! -name "$BACKUP_CARDS_FILENAME" ! -name 'rfid.yaml' | sort)
    if [[ ${#files[@]} -eq 0 ]]; then
        RESTORE_CONFIG_STATUS="nothing to restore"
        return 0
    fi

    # Keep the configuration the installer wrote before it is replaced.
    settings_parent="$(dirname "$BACKUP_SETTINGS_DIR")"
    settings_name="$(basename "$BACKUP_SETTINGS_DIR")"
    backup_archive="${BACKUP_APP_DIR}/${settings_parent}/settings.pre-restore.tar.gz"
    if ! run_remote "tar -czf \"\$HOME/${backup_archive}\" -C \"\$HOME/${BACKUP_APP_DIR}/${settings_parent}\" ${settings_name}" \
            < /dev/null > /dev/null 2>&1; then
        backup_warn "Could not keep a copy of the installed configuration on the Pi."
    fi

    for file in "${files[@]}"; do
        if ! run_remote_upload "$file" \
                "${BACKUP_REMOTE_HOME}/${BACKUP_APP_DIR}/${BACKUP_SETTINGS_DIR}/$(basename "$file")"; then
            backup_warn "Could not restore $(basename "$file") on the Pi."
            failed=$(( failed + 1 ))
            continue
        fi
        count=$(( count + 1 ))
    done

    RESTORE_CONFIG_COUNT="$count"
    if (( failed > 0 )); then
        RESTORE_CONFIG_STATUS="partly restored"
    elif (( count > 0 )); then
        RESTORE_CONFIG_STATUS="restored"
    else
        RESTORE_CONFIG_STATUS="nothing to restore"
    fi
    return 0
}

# Script that installs the merged card database on the Pi.
backup_restore_cards_script() {
    cat <<'SCRIPT'
#!/bin/bash
app="$1"
settings="$2"
source_file="$3"
cards_file="$4"

target="$HOME/$app/$settings/$cards_file"
if [ ! -s "$source_file" ]; then
    echo "error: the card database to restore is empty"
    exit 1
fi

python="$HOME/$app/.venv/bin/python"
if [ -x "$python" ] && "$python" -c 'import yaml' > /dev/null 2>&1; then
    if ! "$python" -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$source_file" > /dev/null 2>&1; then
        echo "error: the card database to restore is not valid YAML"
        exit 1
    fi
fi

mode=644
if [ -f "$target" ]; then
    mode="$(stat -c '%a' "$target" 2>/dev/null || echo 644)"
fi
mkdir -p "$(dirname "$target")"
cp "$source_file" "$target"
chmod "$mode" "$target"
rm -f "$source_file"
echo "restored=$target"
SCRIPT
}

# Merges the backed up card database into the card database of the fresh
# installation. Sets RESTORE_CARDS_STATUS, RESTORE_CARD_COUNT and
# RESTORE_CARD_ADDED.
backup_restore_cards() {
    local current merged current_count merged_count added remote_tmp

    RESTORE_CARDS_STATUS="not checked"
    RESTORE_CARD_COUNT=0
    RESTORE_CARD_ADDED=0

    if [[ "$BACKUP_RESTORE" != "true" ]]; then
        RESTORE_CARDS_STATUS="disabled"
        return 0
    fi
    if [[ "$BACKUP_AVAILABLE" != "true" || -z "$BACKUP_CARD_FILE" || ! -f "$BACKUP_CARD_FILE" ]]; then
        RESTORE_CARDS_STATUS="no backup"
        return 0
    fi
    if (( BACKUP_CARD_COUNT == 0 )); then
        RESTORE_CARDS_STATUS="no cards in the backup"
        return 0
    fi

    current="${BACKUP_RUN_DIR}/cards-current.yaml"
    if ! run_remote "cat \"\$HOME/${BACKUP_APP_DIR}/${BACKUP_SETTINGS_DIR}/${BACKUP_CARDS_FILENAME}\"" \
            < /dev/null > "$current" 2> /dev/null; then
        : > "$current"
    fi
    current_count="$(backup_count_cards "$current")"

    merged="${BACKUP_RUN_DIR}/cards-restored.yaml"
    if ! backup_merge_cards "$BACKUP_CARD_FILE" "$current" "$merged"; then
        RESTORE_CARDS_STATUS="merge failed"
        backup_warn "Could not merge the backed up card database."
        return 1
    fi
    merged_count="$(backup_count_cards "$merged")"
    added=$(( merged_count - current_count ))
    if (( added < 0 )); then
        added=0
    fi

    remote_tmp="/tmp/quick-setup-cards-$$.yaml"
    if ! run_remote_upload "$merged" "$remote_tmp"; then
        RESTORE_CARDS_STATUS="upload failed"
        backup_warn "Could not upload the restored card database to the Pi."
        return 1
    fi
    if ! backup_run_remote_script "$(backup_restore_cards_script)" \
            "$BACKUP_APP_DIR" "$BACKUP_SETTINGS_DIR" "$remote_tmp" "$BACKUP_CARDS_FILENAME"; then
        RESTORE_CARDS_STATUS="restore failed"
        backup_warn "Could not install the restored card database on the Pi."
        return 1
    fi

    RESTORE_CARD_COUNT="$merged_count"
    RESTORE_CARD_ADDED="$added"
    RESTORE_CARDS_STATUS="restored"
    return 0
}
