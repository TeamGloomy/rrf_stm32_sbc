#!/bin/bash
VERSION="0.4.0"

# Scripts up to 0.0.11 re-exec themselves after a self-update with all arguments merged into one
# (e.g. "set-comms usb"), so split a single argument containing whitespace back into words
if [ $# -eq 1 ] && [[ "$1" =~ [[:space:]] ]]; then
    read -r -a SPLIT_ARGS <<< "$1"
    set -- "${SPLIT_ARGS[@]}"
fi

SCRIPT_URL="https://raw.githubusercontent.com/TeamGloomy/rrf_stm32_sbc/master/armbian/userpatches/overlay/rrf_upgrade.sh"
SCRIPT_LOCATION="${BASH_SOURCE[@]}"
SELF_UPDATER_SCRIPT=/tmp/rrf_selfupdater.sh

SRC="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
DSF_CONF=/opt/dsf/conf/config.json

FW_DOWNLOAD_TEMP_DIR="/tmp/teamgloomy_fw_temp"
FW_RELEASES_URL="https://api.github.com/repos/gloomyandy/RepRapFirmware/releases?per_page=100"
FW_ASSET_REGEX='firmware-.*-sbc-.*\.zip|STM32RepRapFirmwareSBC\.zip'
FW_RELEASES=""
FW_TAGS=""

# --- COLORS & STYLING ---
if [ -t 1 ]; then
    C_RED=$'\033[0;31m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[0;34m'; C_CYAN=$'\033[0;36m'; C_BOLD=$'\033[1m'; C_RESET=$'\033[0m'
else
    C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""; C_BOLD=""; C_RESET=""
fi

# --- LOGGING HELPERS ---
header()  { echo -e "\n${C_BOLD}${C_CYAN}=== $* ===${C_RESET}"; }
info()    { echo -e "${C_BLUE}[INFO]${C_RESET} $*"; }
success() { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn()    { echo -e "${C_YELLOW}[WARN]${C_RESET} $*"; }
error()   { echo -e "${C_RED}[ERROR]${C_RESET} $*"; }
die()     { error "$*"; exit 1; }

usage()
{
    echo "Usage: rrf_upgrade                     Interactive menu (choose channel and version)"
    echo "       rrf_upgrade <RRF_version> [--comms spi|usb]. Example: rrf_upgrade 3.4-b7 or rrf_upgrade latest-stable or rrf_upgrade latest-unstable"
    echo "       rrf_upgrade set-comms spi|usb    Switch the SPI/USB communication method without touching installed packages"
    echo "       rrf_upgrade status               Print the installed versions, channel and comms as JSON"
    echo "       rrf_upgrade versions [stable|unstable]  Print the available versions as JSON (switches the apt channel if one is given)"
}

if [ "${EUID}" -ne "0" ]; then
    echo "This script requires root privileges, trying to use sudo" >&2
    sudo "$0" "$@"
    exit $?
fi

ALL_ARGS=("$@")
ACTION="${1:-}"
COMMS_METHOD=""
RRF_VERSION=""
CHANNEL=""
REPO_PREPARED=0

if [ $# -eq 0 ]; then
    ACTION="interactive"
elif [ "${ACTION}" == "status" ]; then
    :
elif [ "${ACTION}" == "versions" ]; then
    CHANNEL="${2:-}"
    if [ -n "${CHANNEL}" ] && [ "${CHANNEL}" != "stable" ] && [ "${CHANNEL}" != "unstable" ]; then
        usage
        exit 1
    fi
elif [ "${ACTION}" == "set-comms" ]; then
    COMMS_METHOD="$2"
    if [ "${COMMS_METHOD}" != "spi" ] && [ "${COMMS_METHOD}" != "usb" ]; then
        usage
        exit 1
    fi
else
    RRF_VERSION="$1"
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --comms)
                COMMS_METHOD="$2"
                if [ "${COMMS_METHOD}" != "spi" ] && [ "${COMMS_METHOD}" != "usb" ]; then
                    usage
                    exit 1
                fi
                shift 2
                ;;
            *)
                usage
                exit 1
                ;;
        esac
    done
fi

main()
{
    header "Installing Duet packages for ${RRF_VERSION}"
#    header "Update and upgrade the SBC system"
    hold_packages
#    apt-get -q update && apt-get -y upgrade
#    success "Upgrade and Update finished"
    if [ "${REPO_PREPARED}" -ne 1 ]; then
        add_duet_repo
        header "Updating packages list"
        apt-get -q update
        success "Updating packages finished"
    fi
    resolve_version
    header "Downloading TeamGloomy firmware"
    get_teamgloomy_fw
    success "Downloading TeamGloomy firmware finished"
    # Backup the config file prior to mess with
    backup_board_conf
    stop_rrf_services
    header "Installing packages"
    unhold_packages
    install_packages
    hold_packages
    success "Installing packages finished"
    restore_board_conf
    restart_rrf_services
}

backup_board_conf()
{
    header "Backup board configuration"
    # Check if configuration has been changed since installation
    INSTALLED_CONF_CHECKSUM=$(cat /var/lib/dpkg/info/duetcontrolserver.md5sums | grep opt/dsf/conf/config.json | awk 'NR==1{print $1}')
    CUR_CONF_CHECKSUM=$(md5sum /opt/dsf/conf/config.json | awk 'NR==1{print $1}')
    DCS_CONF_CHANGED_BY_USER=0; [ "$CUR_CONF_CHECKSUM" != "$INSTALLED_CONF_CHECKSUM" ] && DCS_CONF_CHANGED_BY_USER=1

    cp "$DSF_CONF" "$DSF_CONF.bak"
    SPI_DEVICE="$(grep "^\s\+\"SpiDevice" $DSF_CONF | awk -F': "' '{print $2}')"
    GPIO_CHIP_DEVICE="$(grep "^\s\+\"GpioChipDevice" $DSF_CONF | awk -F': "' '{print $2}')"
    TRANSFER_READY_PIN="$(grep "^\s\+\"TransferReadyPin" $DSF_CONF | awk -F': ' '{print $2}')"
    # Preserve the current CommunicationMethod, unless the user explicitly requested a different one via --comms
    if [ -n "${COMMS_METHOD}" ]; then
        COMMS_METHOD_CONF="${COMMS_METHOD}\","
    else
        COMMS_METHOD_CONF="$(grep "^\s\+\"CommunicationMethod" $DSF_CONF | awk -F': "' '{print $2}')"
    fi
    success "Backup board configuration finished"
}

restore_board_conf()
{
    header "Restore board configuration"
    sed -i -e 's|"SpiDevice": .*,|"SpiDevice": "'"${SPI_DEVICE}"'|g' "$DSF_CONF"
    sed -i -e 's|"GpioChipDevice": .*,|"GpioChipDevice": "'"${GPIO_CHIP_DEVICE}"'|g' "$DSF_CONF"
    sed -i -e 's|"TransferReadyPin": .*,|"TransferReadyPin": '"${TRANSFER_READY_PIN}"'|g' "$DSF_CONF"
    sed -i -e 's|"CommunicationMethod": .*,|"CommunicationMethod": "'"${COMMS_METHOD_CONF}"'|g' "$DSF_CONF"
    [ "${COMMS_METHOD_CONF%%\"*}" == "usb" ] && set_usb_device

    # Update the package checksum as we could check if the configuration file was modified by the user on the next upgrade
    sed -i -e "s%.*opt/dsf/conf/config.json%$(md5sum /opt/dsf/conf/config.json | awk 'NR==1{print $1}')  opt/dsf/conf/config.json%g" /var/lib/dpkg/info/duetcontrolserver.md5sums
    success "Restore board configuration finished"
}

hold_packages()
{
    apt-mark hold \
        duetcontrolserver \
        duetpluginservice \
        duetpimanagementplugin \
        duetruntime \
        duetsd \
        duetsoftwareframework \
        duettools \
        duetwebcontrol \
        duetwebserver \
        reprapfirmware
}

unhold_packages()
{
    apt-mark unhold \
        duetcontrolserver \
        duetpluginservice \
        duetpimanagementplugin \
        duetruntime \
        duetsd \
        duetsoftwareframework \
        duettools \
        duetwebcontrol \
        duetwebserver \
        reprapfirmware
}

add_duet_repo()
{
    if [ -z "${CHANNEL}" ]; then
        if [ "${RRF_VERSION}" == "latest-stable" ]; then CHANNEL="stable"; else CHANNEL="unstable"; fi
    fi
    if [ "${CHANNEL}" == "stable" ];
    then
        header "Switching to the stable branch"
        wget -q https://pkg.duet3d.com/duet3d.gpg -O /etc/apt/trusted.gpg.d/duet3d.gpg
        wget -q https://pkg.duet3d.com/duet3d.list -O /etc/apt/sources.list.d/duet3d.list
        rm -f /etc/apt/sources.list.d/duet3d-unstable.list
        add_preference_file
        success "Switching to the stable branch finished"
    else
        header "Switching to the unstable branch"
        wget -q https://pkg.duet3d.com/duet3d.gpg -O /etc/apt/trusted.gpg.d/duet3d.gpg
        wget -q https://pkg.duet3d.com/duet3d-unstable.list -O /etc/apt/sources.list.d/duet3d-unstable.list
        rm -f /etc/apt/sources.list.d/duet3d.list
        add_preference_file
        success "Switching to the unstable branch finished"
    fi
}

add_preference_file()
{
    # Set priority higher than 1000 for duet package to allow them to be downgraded
    # even if there is a newer version currently installed on the system
    tee /etc/apt/preferences.d/10-duet-teamgloomy > /dev/null << END
# DO NOT EDIT THIS FILE !
# ANY CHANGE WILL BE OVERWRITTEN BY THE rrf_upgrade SCRIPT
# USE ANOTHER FILE WITH HIGHER PRIORITY INSTEAD e.g 00-duet
Package: *
Pin: origin "pkg.duet3d.com"
Pin-Priority: 1001
END
}

install_packages()
{
    apt-get -y install --allow-downgrades -o Dpkg::Options::=--force-confnew \
        duetcontrolserver=${RRF_VERSION} \
        duetpluginservice=${RRF_VERSION} \
        duetpimanagementplugin=${RRF_VERSION} \
        duetruntime=${RRF_VERSION} \
        duetsd=1.1.0 \
        duetsoftwareframework=${RRF_VERSION} \
        duettools=${RRF_VERSION} \
        duetwebcontrol=${RRF_VERSION} \
        duetwebserver=${RRF_VERSION} \
        reprapfirmware=$(latest_rrf_package "${RRF_VERSION}")
}

# Newest package revision of reprapfirmware (e.g. 3.7.0~rc.1-2) for a DSF version
latest_rrf_package()
{
    local package
    package=$(apt-cache madison reprapfirmware 2>/dev/null | awk -v prefix="$1-" 'index($3, prefix) == 1 {print $3}' | sort -V | tail -n1)
    echo "${package:-$1-1}"
}

# Fetch the TeamGloomy releases once, FW_TAGS lists (newest first) those which ship SBC firmware
load_fw_releases()
{
    [ -n "${FW_TAGS}" ] && return 0
    FW_RELEASES=$(curl -s -f "${FW_RELEASES_URL}") || return 1
    FW_TAGS=$(printf '%s' "${FW_RELEASES}" | jq -r --arg assets "${FW_ASSET_REGEX}" \
        '.[] | select(any(.assets[]; .name | test($assets))) | .tag_name' 2>/dev/null | tr -d '\r')
    [ -n "${FW_TAGS}" ]
}

# Print the newest TeamGloomy tag for a DSF version (3.7.0~rc.2 => v3.7.0-rc.2), fail if there is none
# The match must be exact apart from a _N or +N suffix: 3.7.0 must not match 3.7.0-beta.1
fw_tag_for()
{
    local wanted="v${1//\~/-}" tag
    while read -r tag; do
        if [[ "${tag}" == "${wanted}" || "${tag}" == "${wanted}"_* || "${tag}" == "${wanted}"+* ]]; then
            echo "${tag}"
            return 0
        fi
    done <<< "${FW_TAGS}"
    return 1
}

# Turn latest-stable/latest-unstable into a version number and make sure that the version can be installed
# Called before anything is downloaded or stopped, so it is safe to exit here
resolve_version()
{
    load_fw_releases || die "Unable to retrieve the TeamGloomy releases from GitHub, no packages have been changed"
    case "${RRF_VERSION}" in
        latest-stable|latest-unstable|latest_stable|latest_unstable)
            RRF_VERSION=$(list_dsf_versions | head -n1)
            [ -n "${RRF_VERSION}" ] || die "No version with a TeamGloomy release found in the repository, no packages have been changed"
            report_unreleased_versions
            info "Latest version with a TeamGloomy release: ${C_BOLD}${RRF_VERSION}${C_RESET}"
            ;;
        *)
            fw_tag_for "${RRF_VERSION}" > /dev/null \
                || die "There is no TeamGloomy release for ${RRF_VERSION} yet, no packages have been changed"
            list_apt_dsf_versions | grep -qxF "${RRF_VERSION}" \
                || die "${RRF_VERSION} is not available in the Duet repository, no packages have been changed"
            ;;
    esac
}

# Tell the user which versions newer than the newest installable one are being held back
report_unreleased_versions()
{
    local v skipped=()
    while read -r v; do
        fw_tag_for "$v" > /dev/null && break
        skipped+=("$v")
    done < <(list_apt_dsf_versions)
    [ "${#skipped[@]}" -gt 0 ] && warn "Skipping ${skipped[*]}: no TeamGloomy release yet"
    return 0
}

stop_rrf_services()
{
    header "Stopping Duet services"
    # Disable DCS to prevent automatic restart once installed and prior to restore board configuration
    # this way no error will be displayed because of wrong board SPI configuration
    # Check is done in /var/lib/dpkg/info/duetcontrolserver.postinst
    systemctl stop duetcontrolserver
    systemctl disable duetcontrolserver
    success "Stopping Duet services finished"
}

restart_rrf_services()
{
    header "Starting Duet services"
    systemctl enable duetcontrolserver
    systemctl start duetcontrolserver

    systemctl enable duetpluginservice
    systemctl start duetpluginservice

    systemctl enable duetpluginservice-root
    systemctl start duetpluginservice-root

    /opt/dsf/bin/PluginManager -q reload DuetPiManagementPlugin
    /opt/dsf/bin/PluginManager -q start DuetPiManagementPlugin
    success "Starting Duet services finished"
}

set_usb_device()
{
    local USB_DEVICE="/dev/serial/by-id/usb-Duet_3D_Duet-if02"
    if grep -q '"UsbDevice"' "$DSF_CONF"; then
        sed -i -e 's|"UsbDevice": .*,|"UsbDevice": "'"${USB_DEVICE}"'",|g' "$DSF_CONF"
    else
        # Not present in the config: add it right after CommunicationMethod
        sed -i -e '/"CommunicationMethod":/a\  "UsbDevice": "'"${USB_DEVICE}"'",' "$DSF_CONF"
    fi
}

set_comms_method()
{
    header "Setting communication method to ${COMMS_METHOD}"
    stop_rrf_services
    cp "$DSF_CONF" "$DSF_CONF.bak"
    sed -i -e 's|"CommunicationMethod": .*,|"CommunicationMethod": "'"${COMMS_METHOD}"'",|g' "$DSF_CONF"
    [ "${COMMS_METHOD}" == "usb" ] && set_usb_device
    restart_rrf_services
    success "Communication method set to ${COMMS_METHOD}"
}

install_teamgloomy_fw_files()
{
    for FILE in `find "${FW_DOWNLOAD_TEMP_DIR}" -maxdepth 1 -type f`
    do
        FILENAME=$(basename ${FILE})
        if [[ "$FILENAME" =~ firmware-.*-sbc-.*\.bin ]]
        then
            if [ "${RRF_VERSION}" == "3.4.1" ]
            then
                # Rename firmware-mcutype-sbc-version.bin files into firmware-mcutype.bin (Specific to 3.4.1)
                echo "Move ${FW_DOWNLOAD_TEMP_DIR}"/"${FILENAME} to /opt/dsf/sd/firmware/"${FILENAME%-*}.bin""
                mv "${FW_DOWNLOAD_TEMP_DIR}"/"${FILENAME}" /opt/dsf/sd/firmware/"${FILENAME%-*}.bin"
            else
                # Rename firmware-mcutype-sbc-version.bin files into firmware-mcutype-sbc.bin
                echo "Move ${FW_DOWNLOAD_TEMP_DIR}"/"${FILENAME} to /opt/dsf/sd/firmware/"${FILENAME%-*-*}.bin""
                mv "${FW_DOWNLOAD_TEMP_DIR}"/"${FILENAME}" /opt/dsf/sd/firmware/"${FILENAME%-*-*}.bin"
            fi
        else
            echo "Move ${FILE} to /opt/dsf/sd/firmware/"${FILENAME}""
            mv "${FILE}" /opt/dsf/sd/firmware/
        fi
    done
}

get_teamgloomy_fw()
{
    local tag
    tag=$(fw_tag_for "${RRF_VERSION}")
    RELEASE_DATA=$(printf '%s' "${FW_RELEASES}" | jq --arg tag "${tag}" 'first(.[] | select(.tag_name == $tag))')
    if [ -z "${RELEASE_DATA}" ]
    then
        die "Unable to read the TeamGloomy release data for ${RRF_VERSION}, no packages have been changed"
    fi

    # Get SBC related zip files for that release
    # NB: using jq -r to remove quotes for wget to work
    ASSETS_URLS=$(echo -E "${RELEASE_DATA}" | jq -r --arg assets "${FW_ASSET_REGEX}" '.assets[] | select(.name? | test($assets)) | .browser_download_url')

    if [ -z "${ASSETS_URLS}" ]
    then
        warn "No teamgloomy firmware found for ${RRF_VERSION}"
    else
        mkdir -p "${FW_DOWNLOAD_TEMP_DIR}"
        for url in ${ASSETS_URLS}
        do
            echo "Download TeamGloomy firmware archive from ${url}:"
            wget -q --show-progress "${url}" -O teamgloomy_fw.zip
            unzip -o -d "${FW_DOWNLOAD_TEMP_DIR}" teamgloomy_fw.zip
            rm teamgloomy_fw.zip

            chown "dsf:dsf" "${FW_DOWNLOAD_TEMP_DIR}"/*
            install_teamgloomy_fw_files
        done
        rm -rf "${FW_DOWNLOAD_TEMP_DIR}"
    fi
}

self-update()
{
    # Delete previous self-updater script if any
    rm -f "$SELF_UPDATER_SCRIPT"

    TMP_FILE=$(mktemp -p "" "XXXXX.sh")
    if ! curl -s -f -L "$SCRIPT_URL" -o "$TMP_FILE" || [ ! -s "$TMP_FILE" ]
    then
        warn "Unable to download the latest rrf_upgrade script, skipping self-update"
        rm -f "$TMP_FILE"
        return
    fi

    NEW_VER=$(grep "^VERSION" "$TMP_FILE" | awk -F'[="]' '{print $3}')
    ABS_SCRIPT_PATH=$(readlink -f "$SCRIPT_LOCATION")
    if [ -n "$NEW_VER" ] && [ "$VERSION" != "$NEW_VER" ] && [ "$(printf '%s\n%s\n' "$VERSION" "$NEW_VER" | sort -V | tail -n1)" == "$NEW_VER" ]
    then
        echo -e "${C_BOLD}${C_YELLOW}Update Available:${C_RESET} ${C_RED}${VERSION}${C_RESET} -> ${C_GREEN}${NEW_VER}${C_RESET}"
        info "Updating script..."

        echo "cp \"$TMP_FILE\" \"$ABS_SCRIPT_PATH\"" > "$SELF_UPDATER_SCRIPT"
        echo "rm -f \"$TMP_FILE\"" >> "$SELF_UPDATER_SCRIPT"
        echo "echo Running script again: `basename ${BASH_SOURCE[@]}` $@" >> "$SELF_UPDATER_SCRIPT"
        {
            printf 'exec %q' "$ABS_SCRIPT_PATH"
            [ $# -gt 0 ] && printf ' %q' "$@"
            printf '\n'
        } >> "$SELF_UPDATER_SCRIPT"

        chmod +x "$SELF_UPDATER_SCRIPT"
        chmod +x "$TMP_FILE"
        exec "$SELF_UPDATER_SCRIPT"
    else
        rm -f "$TMP_FILE"
    fi
}

# ---------------------------------------------------------------------------
# Interactive UI (used when the script is run without arguments)
# ---------------------------------------------------------------------------

show_banner()
{
    [ -t 1 ] && clear
    echo -e "${C_CYAN}"
    cat << 'END'
  ____   ____   _____
 |  _ \ |  _ \ |  ___|
 | |_) || |_) || |_
 |  _ < |  _ < |  _|
 |_| \_\|_| \_\|_|

END
    echo "  TeamGloomy RRF Upgrade Utility v${VERSION}"
    echo -e "  Installed DSF: ${C_GREEN}$(get_installed_dsf_version || echo "Not Installed")${C_CYAN}"
    echo -e "  Channel: ${C_GREEN}$(get_current_channel)${C_CYAN}   Comms: ${C_GREEN}$(get_current_comms)${C_CYAN}"
    echo -e "${C_RESET}"
}

check_health()
{
    header "Service Health Check"
    info "Waiting for services to settle..."
    sleep 3
    if systemctl is-active --quiet duetcontrolserver; then
        success "DuetControlServer is running."
    else
        echo -e "${C_RED}${C_BOLD}!!! DuetControlServer failed to start !!!${C_RESET}"
        echo -e "${C_YELLOW}Last 20 lines of service log:${C_RESET}"
        echo "---------------------------------------------------"
        systemctl status duetcontrolserver -n 20 --no-pager
        echo "---------------------------------------------------"
        error "Update completed but the service failed to start."
        return 1
    fi
}

get_installed_dsf_version()
{
    dpkg-query -W -f='${Version}' duetsoftwareframework 2>/dev/null
}

get_current_channel()
{
    if [ -f /etc/apt/sources.list.d/duet3d-unstable.list ]; then
        echo "unstable"
    elif [ -f /etc/apt/sources.list.d/duet3d.list ]; then
        echo "stable"
    else
        echo "unknown"
    fi
}

get_current_comms()
{
    grep "^\s\+\"CommunicationMethod" "$DSF_CONF" 2>/dev/null | awk -F': "' '{print $2}' | tr -d '",'
}

# List the duetsoftwareframework versions available in the configured repositories, newest first
# (same source of truth as https://github.com/DanalEstes/DuetVersions)
list_apt_dsf_versions()
{
    apt-cache madison duetsoftwareframework 2>/dev/null | awk '{print $3}' | sort -uV -r
}

# Same list, limited to the versions with a TeamGloomy release (needs load_fw_releases first)
list_dsf_versions()
{
    local v
    while read -r v; do
        fw_tag_for "$v" > /dev/null && echo "$v"
    done < <(list_apt_dsf_versions)
}

# Machine readable output (for frontends such as a DWC plugin): JSON on stdout, nothing else
print_status_json()
{
    local usb_device service="inactive"
    usb_device="$(grep '"UsbDevice"' "$DSF_CONF" 2>/dev/null | awk -F'"' '{print $4}')"
    systemctl is-active --quiet duetcontrolserver && service="active"
    jq -n         --arg script "${VERSION}"         --arg dsf "$(get_installed_dsf_version)"         --arg rrf "$(dpkg-query -W -f='${Version}' reprapfirmware 2>/dev/null)"         --arg dwc "$(dpkg-query -W -f='${Version}' duetwebcontrol 2>/dev/null)"         --arg channel "$(get_current_channel)"         --arg comms "$(get_current_comms)"         --arg usb "${usb_device}"         --arg service "${service}"         '{scriptVersion: $script, dsfVersion: $dsf, rrfVersion: $rrf, dwcVersion: $dwc, channel: $channel,
          communicationMethod: $comms, usbDevice: $usb, duetControlServer: $service}'
}

print_versions_json()
{
    local v
    if [ -n "${CHANNEL}" ]; then
        # Same repository switch the interactive menu does
        add_duet_repo > /dev/null 2>&1
        apt-get -q update > /dev/null 2>&1
    else
        CHANNEL="$(get_current_channel)"
    fi
    if ! load_fw_releases; then
        echo "Unable to retrieve the TeamGloomy releases from GitHub" >&2
        return 1
    fi
    while read -r v; do
        [ -n "$v" ] && jq -n --arg v "$v" --arg d "$(describe_dsf_version "$v")" '{version: $v, description: $d}'
    done < <(list_dsf_versions) | jq -s --arg channel "${CHANNEL}" '{channel: $channel, versions: .}'
}

# Print the reprapfirmware and duetwebcontrol versions a given duetsoftwareframework version depends on
describe_dsf_version()
{
    local depends rrf dwc
    depends=$(apt-cache show "duetsoftwareframework=$1" 2>/dev/null | awk -F': ' '/^Depends:/{print $2; exit}')
    rrf=$(echo "${depends}" | grep -o 'reprapfirmware (= [^)]*)' | sed 's/.*= //;s/)//')
    dwc=$(echo "${depends}" | grep -o 'duetwebcontrol (= [^)]*)' | sed 's/.*= //;s/)//')
    printf "RRF %-12s DWC %s" "${rrf:-?}" "${dwc:-?}"
}

# Sets RRF_VERSION, returns 1 if the user went back or nothing is available
select_version()
{
    local channel="$1" limit=15 versions=() i choice
    header "Fetching Packages"
    info "Refreshing the ${channel} package list..."
    add_duet_repo > /dev/null
    apt-get -q update > /dev/null 2>&1
    REPO_PREPARED=1

    if ! load_fw_releases; then
        error "Unable to retrieve the TeamGloomy releases from GitHub"
        return 1
    fi

    mapfile -t versions < <(list_dsf_versions)
    if [ "${#versions[@]}" -eq 0 ]; then
        error "No version with a TeamGloomy release found in the ${channel} repository"
        return 1
    fi
    success "Found ${#versions[@]} versions in the ${channel} repository with a TeamGloomy release."
    report_unreleased_versions

    header "Select Version"
    echo -e "  0) ${C_GREEN}Latest ${channel}: ${versions[0]}${C_RESET} (Recommended)"
    local shown=0
    while [ "${shown}" -lt "${#versions[@]}" ] && [ "${shown}" -lt "${limit}" ]; do
        printf " %2d) %-14s ${C_CYAN}%s${C_RESET}\n" "$((shown + 1))" "${versions[$shown]}" "$(describe_dsf_version "${versions[$shown]}")"
        ((shown++))
    done
    [ "${#versions[@]}" -gt "${shown}" ] && echo "  a) Show all ${#versions[@]} versions"
    echo "  b) Back"
    echo "  x) Exit"
    echo ""

    while true; do
        read -r -p "Select version to install [0-${shown}, a, b or x]: " choice || exit 1
        case "${choice}" in
            0) RRF_VERSION="${versions[0]}"; break ;;
            a|A)
                limit=${#versions[@]}
                while [ "${shown}" -lt "${limit}" ]; do
                    printf " %2d) %-14s ${C_CYAN}%s${C_RESET}\n" "$((shown + 1))" "${versions[$shown]}" "$(describe_dsf_version "${versions[$shown]}")"
                    ((shown++))
                done
                ;;
            b|B) return 1 ;;
            x|X) info "Exiting..."; exit 0 ;;
            *)
                if [[ "${choice}" =~ ^[0-9]+$ ]] && [ "${choice}" -ge 1 ] && [ "${choice}" -le "${shown}" ]; then
                    RRF_VERSION="${versions[$((choice - 1))]}"
                    break
                fi
                echo -e "${C_RED}Invalid selection.${C_RESET}"
                ;;
        esac
    done
    info "Selected Version: ${C_BOLD}${RRF_VERSION}${C_RESET}"
}

select_comms()
{
    local choice
    header "Communication Method"
    echo "  1) Keep current ($(get_current_comms))"
    echo "  2) SPI"
    echo "  3) USB"
    echo ""
    while true; do
        read -r -p "Enter choice [1-3, default 1]: " choice || exit 1
        case "${choice:-1}" in
            1) COMMS_METHOD=""; break ;;
            2) COMMS_METHOD="spi"; break ;;
            3) COMMS_METHOD="usb"; break ;;
            *) echo -e "${C_RED}Invalid selection.${C_RESET}" ;;
        esac
    done
}

interactive_install()
{
    CHANNEL="$1"
    select_version "${CHANNEL}" || return
    select_comms

    header "Summary"
    info "Channel: ${C_BOLD}${CHANNEL}${C_RESET}"
    info "Version: ${C_BOLD}${RRF_VERSION}${C_RESET}"
    info "Comms:   ${C_BOLD}${COMMS_METHOD:-keep current}${C_RESET}"
    warn "Duet services will be stopped during the upgrade."
    read -p "Proceed with installation? [y/N to Exit] " -n 1 -r || exit 1
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        info "Update cancelled by user."
        exit 0
    fi
    main
    check_health
    header "Complete"
    exit 0
}

interactive_set_comms()
{
    select_comms
    if [ -z "${COMMS_METHOD}" ]; then
        info "Communication method unchanged."
        return
    fi
    read -p "Switch communication method to ${COMMS_METHOD}? [y/N to Exit] " -n 1 -r || exit 1
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        info "Cancelled by user."
        exit 0
    fi
    set_comms_method
    check_health
    header "Complete"
    exit 0
}

show_menu()
{
    show_banner
    header "Configuration"
    echo "Select Release Channel:"
    echo -e "  1) ${C_GREEN}Stable${C_RESET}   (Recommended)"
    echo -e "  2) ${C_YELLOW}Unstable${C_RESET} (Bleeding Edge)"
    echo "  3) Switch SPI/USB Communication"
    echo "  4) Restart Services"
    echo "  5) Exit"
    echo ""
}

interactive_menu()
{
    local choice
    if [ ! -t 0 ]; then
        usage
        exit 1
    fi
    show_menu
    while true; do
        read -r -p "Enter choice [1-5]: " choice || exit 1
        case "${choice}" in
            1) interactive_install stable; show_menu ;;
            2) interactive_install unstable; show_menu ;;
            3) interactive_set_comms; show_menu ;;
            4)
                header "Restarting Services"
                restart_rrf_services
                check_health
                exit $?
                ;;
            5|x|X|q|Q) info "Exiting..."; exit 0 ;;
            *) echo -e "${C_RED}Invalid selection.${C_RESET}" ;;
        esac
    done
}

# Machine readable actions must not print anything else, so they skip the self-update
if [ "${ACTION}" == "status" ]; then
    print_status_json
    exit 0
elif [ "${ACTION}" == "versions" ]; then
    print_versions_json
    exit $?
fi

self-update "${ALL_ARGS[@]}"

if [ "${ACTION}" == "interactive" ]; then
    interactive_menu
elif [ "${ACTION}" == "set-comms" ]; then
    set_comms_method
    check_health
else
    main
    check_health
fi
