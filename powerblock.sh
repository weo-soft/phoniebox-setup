#!/usr/bin/env bash
# =============================================================================
# PowerBlock driver support, shared by setup-phoniebox.sh and quick-setup.sh.
# =============================================================================
# The caller provides run_remote() and run_remote_sudo(). The logging helpers
# below are only fallbacks; a caller that defines its own overrides them.
#
# The driver is installed with the official installer from
# https://github.com/petrockblog/PowerBlock. That installer operates on files
# and services, so an existing installation is removed before the current one
# is installed.

DEFAULT_POWERBLOCK_URL="${DEFAULT_POWERBLOCK_URL:-https://raw.githubusercontent.com/petrockblog/PowerBlock/master/install.sh}"
# The work directory deliberately avoids the string "powerblock": the official
# installer looks for a running driver with 'pgrep -f powerblock', which would
# match the shell that runs this setup as well.
POWERBLOCK_WORK_DIR="${POWERBLOCK_WORK_DIR:-/tmp/pb-quick-setup}"
POWERBLOCK_URL="${POWERBLOCK_URL:-${DEFAULT_POWERBLOCK_URL}}"
KEEP_POWERBLOCK="${KEEP_POWERBLOCK:-false}"
POWERBLOCK_ENABLE="${POWERBLOCK_ENABLE:-false}"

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
powerblock_config_value() {
    local file="$1" key="$2" value=""

    if [[ -f "$file" ]]; then
        value="$(grep -E "^[[:space:]]*${key}=" "$file" \
            | tail -n 1 | cut -d= -f2- \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//")"
    fi
    printf '%s' "$value"
}

# Loads ENABLE_POWERBLOCK from the application config into POWERBLOCK_ENABLE.
# The setting is opt-in; an absent entry leaves the driver disabled.
powerblock_load_settings() {
    local config="$1" enable

    POWERBLOCK_CONFIG_FILE="$config"
    enable="$(powerblock_config_value "$config" ENABLE_POWERBLOCK)"
    if [[ -z "$enable" ]]; then
        enable="false"
    fi
    case "$enable" in
        true|false) ;;
        *)
            echo "ERROR: ENABLE_POWERBLOCK must be 'true' or 'false' (got '$enable')." >&2
            return 1
            ;;
    esac
    POWERBLOCK_ENABLE="$enable"
    return 0
}

# Prints the state of the driver on the Pi as 'key=value' lines. Only files,
# the boot configuration and the process list are read, so the SSH user's
# rights are enough.
#
# The process check builds the driver name at runtime: a process is matched by
# its complete command line, and the literal name in this snippet would match
# the shell that runs it as well.
powerblock_probe() {
    run_remote '
        name=powerblock
        name="${name}service"
        daemon="/usr/bin/${name}"
        init="/etc/init.d/powerblock"
        config="/etc/powerblockconfig.cfg"
        switchoff="/etc/powerblockswitchoff.sh"

        files=0
        for path in "${daemon}" "${init}" "${config}" "${switchoff}"; do
            if [ -e "${path}" ]; then files=$(( files + 1 )); fi
        done
        driver=missing
        if [ "${files}" -gt 0 ]; then driver=partial; fi
        if [ -f "${daemon}" ] && [ -f "${init}" ]; then driver=installed; fi
        printf "driver=%s\n" "${driver}"

        instances="$(pgrep -f "${name}" 2> /dev/null | wc -l)"
        printf "instances=%s\n" "${instances}"
        if [ "${instances}" -gt 0 ]; then
            printf "service=%s\n" "running"
        else
            printf "service=%s\n" "stopped"
        fi

        if [ -f "${config}" ]; then
            printf "config=%s\n" "${config}"
        else
            printf "config=%s\n" "missing"
        fi

        boot_file=none
        if [ -f /boot/firmware/config.txt ]; then
            boot_file=/boot/firmware/config.txt
        elif [ -f /boot/config.txt ] \
            && ! grep -q "moved to /boot/firmware/config.txt" /boot/config.txt 2> /dev/null; then
            boot_file=/boot/config.txt
        fi
        printf "boot_file=%s\n" "${boot_file}"

        usb_current=unset
        if [ "${boot_file}" != "none" ] \
            && grep -q "^usb_max_current_enable=1" "${boot_file}" 2> /dev/null; then
            usb_current=set
        fi
        printf "usb_current=%s\n" "${usb_current}"
        exit 0
    '
}

# Reads one value out of a 'key=value' report of powerblock_probe().
powerblock_probe_value() {
    local state="$1" key="$2"
    printf '%s\n' "${state}" | sed -n "s/^${key}=//p" | tail -n 1
}

# Prints the state of the driver on the Pi.
powerblock_show_state() {
    local state="$1"
    local driver instances config boot_file usb_current

    driver="$(powerblock_probe_value "${state}" driver)"
    instances="$(powerblock_probe_value "${state}" instances)"
    config="$(powerblock_probe_value "${state}" config)"
    boot_file="$(powerblock_probe_value "${state}" boot_file)"
    usb_current="$(powerblock_probe_value "${state}" usb_current)"

    echo "    PowerBlock status:"
    case "${driver}" in
        installed) printf "%-16s: %s\n" "driver" "installed" ;;
        partial) printf "%-16s: %s\n" "driver" "INCOMPLETE (leftovers of an installation)" ;;
        *) printf "%-16s: %s\n" "driver" "MISSING" ;;
    esac
    if [ "${instances}" = "1" ]; then
        printf "%-16s: %s\n" "service" "running (1 process)"
    elif [ "${instances}" -gt 1 ]; then
        printf "%-16s: %s\n" "service" "running (${instances} processes)"
    else
        printf "%-16s: %s\n" "service" "NOT running"
    fi
    if [ "${config}" = "missing" ]; then
        printf "%-16s: %s\n" "config" "MISSING"
    else
        printf "%-16s: %s\n" "config" "${config}"
    fi
    if [ "${usb_current}" = "set" ]; then
        printf "%-16s: %s\n" "USB current" "usb_max_current_enable=1 in ${boot_file}"
    elif [ "${boot_file}" = "none" ]; then
        printf "%-16s: %s\n" "USB current" "no boot configuration found"
    else
        printf "%-16s: %s\n" "USB current" "not set in ${boot_file}"
    fi

    if [ "${instances}" -gt 1 ]; then
        warn "More than one PowerBlock process is running on the Pi."
    fi
    if [ "${driver}" = "partial" ]; then
        warn "The PowerBlock installation on the Pi is incomplete."
    fi
}

# Stops and uninstalls the driver that is on the Pi. The official uninstaller
# deregisters the service, everything it leaves behind is removed afterwards.
# The pin configuration is kept in the work directory.
powerblock_remove_previous() {
    local work="${POWERBLOCK_WORK_DIR}"
    local uninstall_url=""
    local snippet

    case "${POWERBLOCK_URL}" in
        */install.sh) uninstall_url="${POWERBLOCK_URL%install.sh}uninstall.sh" ;;
        *)
            warn "Cannot derive the uninstaller URL from '${POWERBLOCK_URL}'."
            warn "The installed files are removed directly instead."
            ;;
    esac

    snippet="
        export DEBIAN_FRONTEND=noninteractive
        rm -rf ${work}
        mkdir -p ${work}

        # Stop the driver before its files are removed: the installer starts the
        # service again afterwards, and a stale instance must not keep running.
        if [ -x /etc/init.d/powerblock ]; then /etc/init.d/powerblock stop > /dev/null 2>&1 || true; fi
        systemctl stop powerblock.service > /dev/null 2>&1 || true
        if command -v start-stop-daemon > /dev/null 2>&1; then
            start-stop-daemon --stop --quiet --oknodo --retry=TERM/10/KILL/2 \
                --exec /usr/bin/powerblockservice > /dev/null 2>&1 || true
        fi

        # Keep the pins of this box: the uninstaller deletes the file and the
        # installer writes the default pins.
        if [ -f /etc/powerblockconfig.cfg ]; then
            cp -a /etc/powerblockconfig.cfg ${work}/powerblockconfig.cfg
        fi
    "

    if [ -n "${uninstall_url}" ]; then
        snippet+="
        # Official uninstallation: it deregisters the service and removes the
        # files of the installation.
        if curl -fsSL \"${uninstall_url}\" -o ${work}/uninstall.sh; then
            bash ${work}/uninstall.sh || true
        else
            echo \"WARNING: the official uninstaller could not be downloaded - removing the files directly.\"
        fi
        "
    fi

    snippet+="
        # Remove what the uninstallation leaves behind, and what an aborted or a
        # manual installation left on the Pi.
        update-rc.d powerblock remove > /dev/null 2>&1 || true
        rm -f /etc/init.d/powerblock /usr/bin/powerblockservice
        rm -f /etc/powerblockconfig.cfg /etc/powerblockswitchoff.sh
        rm -f /var/run/powerblockservice.pid /run/powerblockservice.pid
        systemctl daemon-reload > /dev/null 2>&1 || true
    "

    run_remote_sudo "${snippet}"
}

# Runs the official installer from the work directory on the Pi.
powerblock_run_installer() {
    local work="${POWERBLOCK_WORK_DIR}"
    local snippet

    snippet="export DEBIAN_FRONTEND=noninteractive; mkdir -p ${work} && cd ${work} && apt-get -qq -y update && curl -fsSL \"${POWERBLOCK_URL}\" -o install.sh && bash install.sh"
    run_remote_sudo "${snippet}"
}

# Puts the kept pin configuration back and removes the work directory on the Pi.
powerblock_finish_installation() {
    local work="${POWERBLOCK_WORK_DIR}"

    run_remote_sudo "
        if [ -f ${work}/powerblockconfig.cfg ]; then
            cp -a ${work}/powerblockconfig.cfg /etc/powerblockconfig.cfg
        fi
        rm -rf ${work}
    " > /dev/null 2>&1 || true
}

# The official installer adds usb_max_current_enable=1 to /boot/config.txt when
# that file exists. On current Raspberry Pi OS images that file only points to
# /boot/firmware/config.txt. Keep the setting in the file the firmware reads and
# remove the stale edit from the pointer file.
powerblock_fix_boot_config() {
    run_remote_sudo '
        config=/boot/firmware/config.txt
        if [ ! -f "${config}" ]; then
            config=/boot/config.txt
        fi
        if [ ! -f "${config}" ]; then
            exit 0
        fi
        if ! grep -q "^usb_max_current_enable=1" "${config}" 2> /dev/null; then
            if [ -s "${config}" ] && [ "$(tail -c 1 "${config}")" != "" ]; then
                printf "\n" >> "${config}"
            fi
            printf "usb_max_current_enable=1\n" >> "${config}"
        fi
        notice=/boot/config.txt
        if [ "${config}" != "${notice}" ] && [ -f "${notice}" ] \
            && grep -q "moved to /boot/firmware/config.txt" "${notice}" 2> /dev/null; then
            sed -i "/^usb_max_current_enable=1$/d" "${notice}"
        fi
    '
}

install_powerblock() {
    step "Installing the PowerBlock driver"
    info "installer: ${POWERBLOCK_URL}"
    info "source   : https://github.com/petrockblog/PowerBlock"

    if ! run_remote 'command -v curl > /dev/null 2>&1'; then
        fail "curl is required to download the PowerBlock installer."
    fi

    local state driver
    state="$(powerblock_probe)"
    driver="$(powerblock_probe_value "${state}" driver)"

    if [ "${driver}" = "installed" ] && [ "${KEEP_POWERBLOCK}" = "true" ]; then
        echo ""
        info "the driver is already installed and --keep-powerblock is set:"
        info "the installation on the Pi is left as it is."
        echo ""
        powerblock_show_state "${state}"
        return 0
    fi

    if [ "${driver}" != "missing" ]; then
        echo ""
        powerblock_show_state "${state}"
        echo ""
        if [ "${driver}" = "partial" ]; then
            info "The Pi holds leftovers of a PowerBlock installation."
        else
            info "The PowerBlock driver is already installed on the Pi."
        fi
        if [ "$(powerblock_probe_value "${state}" config)" = "missing" ]; then
            info "It is removed before the current driver is installed."
        else
            info "It is removed before the current driver is installed; the pin"
            info "configuration /etc/powerblockconfig.cfg is kept."
        fi
        echo ""
        if ! powerblock_remove_previous; then
            fail "Could not remove the existing PowerBlock installation on the Pi."
        fi
    fi

    # The official installer installs gpiod with apt-get and relies on an
    # up-to-date package index.
    if ! powerblock_run_installer; then
        powerblock_finish_installation
        fail "The PowerBlock installation failed.
       Run it manually on the Pi to see the full output:
           curl -fsSL ${POWERBLOCK_URL} | sudo bash"
    fi
    powerblock_finish_installation
    powerblock_fix_boot_config

    echo ""
    powerblock_show_state "$(powerblock_probe)"
}

# The PowerBlock driver raises the status pin while the service runs. The init
# script stops the service in runlevel 6 as well, so the power latch is
# released on a reboot too and the PowerBlock cuts the power.
detect_powerblock() {
    local driver
    driver="$(powerblock_probe_value "$(powerblock_probe 2> /dev/null || true)" driver)"

    if [[ "${driver}" == "installed" ]]; then
        echo "yes"
    else
        echo "no"
    fi
}

print_powerblock_boot_note() {
    echo ""
    echo "  The PowerBlock cuts the power while the Pi shuts down, so a software"
    echo "  reboot does not bring the Pi back. Start it again with the power"
    echo "  button of the PowerBlock, or briefly disconnect and reconnect the"
    echo "  power supply."
    echo ""
}
