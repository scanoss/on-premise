#!/bin/bash
# Don't use set -e: we handle errors per function to avoid killing the whole
# interactive menu when a single component fails.

# cron runs jobs with PATH=/usr/bin:/bin; ldconfig and useradd are in sbin.
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# Import configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

# Non-interactive mode (-y): never read from stdin. Only valid with -a all,
# which runs the "Install everything" sequence and exits. Meant for scheduled
# jobs (e.g. cron) that keep an installation up to date automatically.
NON_INTERACTIVE=""
ACTION=""
CLI_SFTP_HOST=""
CLI_SFTP_PORT=""
CLI_KB_FORMAT=""
# Decoration services to update with -a all (-s). Empty = none.
DECORATION_SELECTED=()

# Set by install_everything(): install functions skip a component whose package
# is identical to the one recorded at its last successful install.
SKIP_UNCHANGED=""
# One file per component holding the sha256 of the last installed package.
# Kept outside the download folders, which `mirror -e` keeps in sync with SFTP.
INSTALLED_DIR="$APP_DIR/.installed"
# Dry run: remote file names of each component, listed instead of downloaded.
declare -A REMOTE_FILES=()

# Applied to every SFTP connection (same values as kb-download.sh): password
# login only, and bounded timeouts/retries so an unreachable server (or a full
# disk) makes the script fail instead of hanging.
LFTP_SETTINGS="set sftp:auto-confirm yes; set sftp:connect-program \"ssh -a -x -oPubkeyAuthentication=no -oPreferredAuthentications=password,keyboard-interactive\"; set net:timeout 15; set net:max-retries 3; set net:reconnect-interval-base 5; set net:reconnect-interval-multiplier 1; set xfer:disk-full-fatal true;"

usage() {
    echo "Usage: $0 [-n] [-y] [-a all] [-F format] [-s services] [-h host] [-P port] [-u user] [-p password]"
    echo
    echo "Without options the interactive menu is shown."
    echo
    echo "  -a    Action to run without the menu. Only 'all' is supported:"
    echo "        dependencies + SFTP check + download + install core components."
    echo "        Components whose package did not change since their last"
    echo "        install are skipped."
    echo "  -F    KB format of the binaries: ${KB_FORMATS[*]}. Default: the format of"
    echo "        the KB installed in ${KB_DEFAULT_DIR}, or ${KB_FORMAT_DEFAULT} when there is none."
    echo "        Without -F the menu asks for it."
    echo "  -s    With -a all, also download/install decoration services: 'all' or a"
    echo "        comma-separated list of: ${DECORATION_SERVICES[*]}"
    echo "        (default: none)"
    echo "  -h    SFTP host (default: ${SFTP_HOST})"
    echo "  -P    SFTP port (default: ${SFTP_PORT})"
    echo "  -u    SFTP username"
    echo "  -p    SFTP password"
    echo "  -n    Dry run: run every step (checks, SFTP connection, remote listings)"
    echo "        without downloading, installing or changing anything. Does not"
    echo "        need root."
    echo "  -y    Don't prompt (requires -a all). Credentials are taken from -u/-p,"
    echo "        or from ~/.scanoss_sftp saved by a previous run."
    echo "  -?    Show this help"
    echo
    echo "Versions are taken from config.sh."
    exit 0
}

parse_args() {
    local services=""
    while getopts "a:F:s:h:P:u:p:ny?" opt; do
        case $opt in
            a) ACTION="$OPTARG" ;;
            F) CLI_KB_FORMAT="$OPTARG" ;;
            s) services="$OPTARG" ;;
            h) CLI_SFTP_HOST="$OPTARG" ;;
            P) CLI_SFTP_PORT="$OPTARG" ;;
            u) SFTP_USER="$OPTARG" ;;
            p) SFTP_PASSWORD="$OPTARG" ;;
            n) enable_dry_run ;;
            y) NON_INTERACTIVE=1 ;;
            ?) usage ;;
        esac
    done

    if [[ -n "$ACTION" && "$ACTION" != "all" ]]; then
        echo "Error: invalid action '$ACTION'. Only '-a all' is supported."
        exit 1
    fi
    if [[ -n "$CLI_KB_FORMAT" && " ${KB_FORMATS[*]} " != *" $CLI_KB_FORMAT "* ]]; then
        echo "Error: invalid KB format '$CLI_KB_FORMAT'. Valid: ${KB_FORMATS[*]}"
        exit 1
    fi
    if [[ -n "$NON_INTERACTIVE" && -z "$ACTION" ]]; then
        echo "Error: -y requires -a all."
        exit 1
    fi
    if [[ -n "$services" ]]; then
        if [[ -z "$ACTION" ]]; then
            echo "Error: -s requires -a all."
            exit 1
        fi
        if [[ "$services" == "all" ]]; then
            DECORATION_SELECTED=("${DECORATION_SERVICES[@]}")
        else
            local svc
            IFS=',' read -ra DECORATION_SELECTED <<< "$services"
            for svc in "${DECORATION_SELECTED[@]}"; do
                if [[ " ${DECORATION_SERVICES[*]} " != *" $svc "* ]]; then
                    echo "Error: unknown decoration service '$svc'. Valid: all, ${DECORATION_SERVICES[*]}"
                    exit 1
                fi
            done
        fi
    fi
    [[ -n "$CLI_SFTP_HOST" ]] && SFTP_HOST="$CLI_SFTP_HOST"
    [[ -n "$CLI_SFTP_PORT" ]] && SFTP_PORT="$CLI_SFTP_PORT"
    if [[ -n "$NON_INTERACTIVE" ]]; then
        export DEBIAN_FRONTEND=noninteractive
    fi
}

# ─── OS Detection ───────────────────────────────────────────────────────────

detect_os() {
    if [ -f /etc/debian_version ]; then
        echo "Debian"
    elif [ -f /etc/redhat-release ] || [ -f /etc/centos-release ]; then
        echo "CentOS"
    else
        echo "Unsupported OS. Supported: Debian 11/12/13, CentOS/RHEL."
        exit 1
    fi
}

# ─── User & Directory Setup ─────────────────────────────────────────────────

create_scanoss_user() {
    if getent passwd "$RUNTIME_USER" > /dev/null 2>&1; then
        log "User $RUNTIME_USER already exists."
    else
        if [[ -n "$DRY_RUN" ]]; then dry_note "Would create system user: $RUNTIME_USER"; return 0; fi
        log "Creating system user: $RUNTIME_USER"
        useradd --system --shell /bin/false "$RUNTIME_USER"
    fi
}

create_directories() {
    if [[ -n "$DRY_RUN" ]]; then
        dry_note "Would create $APP_DIR $LDB_LOCATION /var/log/$APP_NAME /usr/local/etc/$APP_NAME"
        return 0
    fi
    log "Creating directories..."
    mkdir -p "$APP_DIR" "$LDB_LOCATION" "/var/log/$APP_NAME" "/usr/local/etc/$APP_NAME"
    chown -R "$RUNTIME_USER:$RUNTIME_USER" "/var/log/$APP_NAME" "/usr/local/etc/$APP_NAME"
}

# ─── Dependencies ───────────────────────────────────────────────────────────

install_dependencies() {
    log "Installing system dependencies..."

    # findutils: find locates the downloaded packages (missing on minimal EL8 images)
    local common_packages=(gzip tar lftp findutils)

    case "$OS" in
        Debian)
            if [[ -z "$DRY_RUN" ]]; then
            apt-get update -qq || { log "Error: apt-get update failed."; return 1; }
            # Finish any package left half-configured by a previous failed install
            # (e.g. by dpkg -i), otherwise apt refuses to install anything
            apt-get install -f -y -qq || { log "Error: could not repair broken packages."; return 1; }
            fi

            # Detect libsodium package name from available packages
            local libsodium_pkg
            libsodium_pkg=$(apt-cache search '^libsodium[0-9]' 2>/dev/null | awk '{print $1}' | head -1)
            if [[ -z "$libsodium_pkg" ]]; then
                libsodium_pkg="libsodium23"
                log "Warning: could not detect libsodium package, falling back to $libsodium_pkg"
            fi

            local deb_packages=(curl sshpass openssh-client "$libsodium_pkg" libgcrypt20)
            if [[ -n "$DRY_RUN" ]]; then
                dry_note "Would run apt-get update and install: ${common_packages[*]} ${deb_packages[*]}"
                return 0
            fi

            apt-get install -y -qq "${common_packages[@]}" "${deb_packages[@]}" \
                || { log "Error: package installation failed."; return 1; }
            ;;
        CentOS)
            local rpm_packages=(openssh-clients libgcrypt)
            # Minimal EL9+ images ship curl-minimal, which conflicts with the curl package
            command -v curl &>/dev/null || rpm_packages+=(curl)
            if [[ -n "$DRY_RUN" ]]; then
                dry_note "Would install with dnf: ${common_packages[*]} ${rpm_packages[*]} epel-release libsodium sshpass"
                return 0
            fi

            dnf install -y "${common_packages[@]}" "${rpm_packages[@]}" \
                || { log "Error: package installation failed."; return 1; }

            # libsodium (needed by scanoss-encoder) and sshpass (needed by
            # kb-download.sh) come from EPEL, so they get security updates via dnf
            dnf install -y epel-release \
                || log "Warning: could not install epel-release (on RHEL, enable EPEL manually)."
            dnf install -y libsodium sshpass \
                || log "Warning: could not install libsodium/sshpass (enable EPEL and install them manually)."
            ;;
    esac

    log "Dependencies installed."
}

# ─── SFTP Setup ─────────────────────────────────────────────────────────────

# Runs lftp commands on the SFTP server.
sftp_lftp() {
    lftp -u "$SFTP_USER","$SFTP_PASSWORD" -p "$SFTP_PORT" "sftp://$SFTP_HOST" -e "$LFTP_SETTINGS $1; exit"
}

setup_sftp() {
    # Check lftp is installed
    if ! command -v lftp &>/dev/null; then
        echo "Error: lftp is not installed. Run option 2 (Install dependencies) first."
        return 1
    fi

    echo ""
    echo "SFTP Credentials"
    echo "──────────────────"

    # Credentials are written to ~/.scanoss_sftp unless they were read from it.
    local save_creds=1

    if [[ -n "$NON_INTERACTIVE" ]]; then
        if [[ -z "$SFTP_USER" && -z "$SFTP_PASSWORD" && -f ~/.scanoss_sftp ]]; then
            source ~/.scanoss_sftp
            # -h/-P still override the saved host/port.
            [[ -n "$CLI_SFTP_HOST" ]] && SFTP_HOST="$CLI_SFTP_HOST"
            [[ -n "$CLI_SFTP_PORT" ]] && SFTP_PORT="$CLI_SFTP_PORT"
            save_creds=""
            echo "Using saved credentials from ~/.scanoss_sftp"
        fi
    else
        read -rp "SFTP host [$SFTP_HOST]: " input_host
        SFTP_HOST="${input_host:-$SFTP_HOST}"

        read -rp "SFTP port [$SFTP_PORT]: " input_port
        SFTP_PORT="${input_port:-$SFTP_PORT}"

        read -rp "SFTP username: " SFTP_USER
        read -rsp "SFTP password: " SFTP_PASSWORD
        echo ""
    fi

    if [[ -z "$SFTP_USER" || -z "$SFTP_PASSWORD" ]]; then
        if [[ -n "$NON_INTERACTIVE" ]]; then
            echo "Error: username and password are required (-u/-p, or ~/.scanoss_sftp)."
        else
            echo "Error: username and password are required."
        fi
        exit 1
    fi

    # Test connection
    echo "Testing connection..."
    if sftp_lftp "ls" &>/dev/null; then
        echo "Connection successful."
    else
        echo "Error: Could not connect to SFTP server."
        exit 1
    fi

    [[ -z "$save_creds" ]] && return 0
    if [[ -n "$DRY_RUN" ]]; then dry_note "Would save the SFTP credentials to ~/.scanoss_sftp"; return 0; fi

    # Save credentials for later use. Values are shell-quoted (%q) because the
    # file is sourced: a password with spaces, quotes or $ must load unchanged.
    (umask 077; printf 'SFTP_USER=%q\nSFTP_PASSWORD=%q\nSFTP_HOST=%q\nSFTP_PORT=%q\n' \
        "$SFTP_USER" "$SFTP_PASSWORD" "$SFTP_HOST" "$SFTP_PORT" > ~/.scanoss_sftp)
    chmod 600 ~/.scanoss_sftp

    log "SFTP credentials saved to ~/.scanoss_sftp"
}

load_sftp_creds() {
    # Already set by setup_sftp in this run.
    [[ -n "$SFTP_USER" && -n "$SFTP_PASSWORD" ]] && return 0

    if [[ -f ~/.scanoss_sftp ]]; then
        source ~/.scanoss_sftp
    else
        echo "No saved SFTP credentials found. Run 'Setup SFTP Credentials' first."
        return 1
    fi
}

# ─── Download ───────────────────────────────────────────────────────────────

# Local folder for the core binaries of the selected format, so that md5 and
# crc64 downloads never overwrite each other.
binaries_dir() {
    [[ "$KB_FORMAT" == "md5" ]] && echo "$APP_DIR" || echo "$APP_DIR/$KB_FORMAT"
}

# download_component <component> <version> [remote base] [remote folder] [local root] [exclude]
# Downloads <remote base>/<remote folder>/<version> to <local root>/<component>/<version>.
# [exclude] is a regex of file names that are not downloaded (lftp mirror -x).
download_component() {
    local component="$1"
    local version="$2"
    local remote_base="${3:-$BINARIES_REMOTE_BASE}"
    local remote_name="${4:-$component}"
    local local_root="${5:-$(binaries_dir)}"
    local exclude="${6:-}"

    if ! command -v lftp &>/dev/null; then
        echo "Error: lftp is not installed. Run option 2 (Install dependencies) first."
        return 1
    fi

    load_sftp_creds || return 1

    local remote_path="$remote_base/$remote_name/$version"
    local local_path="$local_root/$component/$version"

    if [[ -n "$DRY_RUN" ]]; then
        # The listing proves the remote folder exists, and lets the install
        # step check its package name against the real files.
        local files
        files=$(sftp_lftp "cls -1 $remote_path/" 2>/dev/null | sed 's|.*/||; /^$/d')
        [[ -n "$exclude" ]] && files=$(grep -vE "$exclude" <<< "$files")
        if [[ -z "$files" ]]; then
            echo "Error: $remote_path not found or empty on SFTP."
            return 1
        fi
        REMOTE_FILES[$component]="$files"
        dry_note "Would download $remote_path to $local_path:"
        sed 's/^/            /' <<< "$files"
        return 0
    fi

    echo "Downloading $component ($version) from SFTP..."
    mkdir -p "$local_path"

    # Check lftp's exit status too: on a failed mirror the previous version's
    # files are still in $local_path, so a non-empty directory proves nothing.
    if sftp_lftp "mirror -c -e -P 5 ${exclude:+-x '$exclude' }$remote_path $local_path" 2>/dev/null \
        && [[ -d "$local_path" ]] && ls "$local_path"/* &>/dev/null; then
        log "Downloaded $component $version to $local_path"
        echo "$component $version downloaded successfully."
    else
        echo "Error: Download of $component $version failed or directory is empty."
        return 1
    fi
}

download_all() {
    echo ""
    echo "Downloading SCANOSS components"
    echo "──────────────────────────────"
    echo "KB format: $KB_FORMAT"
    echo "Versions: $(versions_summary)"
    echo ""

    local rc=0
    download_component "engine" "$ENGINE_VERSION" || rc=1
    download_component "ldb" "$LDB_VERSION" || rc=1
    download_component "api" "$API_VERSION" "$BINARIES_REMOTE_BASE" "$API_REMOTE_NAME" "" "$API_EXCLUDE" || rc=1
    if [[ -n "$WITH_ENCODER" ]]; then
        download_component "scanoss-encoder" "$ENCODER_VERSION" || rc=1
    fi
    return $rc
}

# ─── Install ────────────────────────────────────────────────────────────────

# Returns 0 (skip) when SKIP_UNCHANGED is set and $pkg is the same file that
# was recorded at the last successful install of $component.
skip_if_unchanged() {
    local component="$1" pkg="$2"
    [[ -n "$SKIP_UNCHANGED" && -f "$INSTALLED_DIR/$component" ]] || return 1
    if [[ "$(cat "$INSTALLED_DIR/$component")" == "$(sha256sum "$pkg" | cut -d' ' -f1)" ]]; then
        log "$component: $(basename "$pkg") already installed, skipping."
        return 0
    fi
    return 1
}

# Runs a package's env-setup.sh from its scripts dir. Under -y it never waits
# for input: the package's "skip prompts" flag is passed (the packages don't
# agree on one: getopts based ones take -y, the others -f) and stdin is
# /dev/null, so any prompt the flag does not cover takes its default answer.
run_env_setup() {
    local dir="$1" flag=""
    if [[ -z "$NON_INTERACTIVE" ]]; then
        (cd "$dir" && ./env-setup.sh)
        return
    fi
    if grep -qE 'getopts "[^"]*y' "$dir/env-setup.sh"; then
        flag="-y"
    elif grep -qE '"-f"|-f[|)]' "$dir/env-setup.sh"; then
        flag="-f"
    fi
    (cd "$dir" && ./env-setup.sh $flag </dev/null)
}

# find_pkg <component> <pkg_dir> <pattern>...: the first package matching a
# pattern. In a dry run, nothing was downloaded: the names come from the
# remote listing taken by download_component (or, when the download step did
# not run, from what is already in pkg_dir).
find_pkg() {
    local component="$1" pkg_dir="$2" name pat
    shift 2
    if [[ -n "$DRY_RUN" && -n "${REMOTE_FILES[$component]:-}" ]]; then
        while IFS= read -r name; do
            for pat in "$@"; do
                # shellcheck disable=SC2053
                [[ "$name" == $pat ]] && { echo "$pkg_dir/$name"; return 0; }
            done
        done <<< "${REMOTE_FILES[$component]}"
        return 0
    fi
    local args=() first=1
    for pat in "$@"; do
        [[ -z "$first" ]] && args+=(-o)
        args+=(-name "$pat"); first=""
    done
    find "$pkg_dir" \( "${args[@]}" \) 2>/dev/null | head -1
}

# In a dry run, prints what would be installed and returns 0 (skip the real
# install); otherwise returns 1.
dry_install() {
    [[ -n "$DRY_RUN" ]] || return 1
    dry_note "Would install $1 from $(basename "$2") ($3)"
    return 0
}

mark_installed() {
    local component="$1" pkg="$2"
    mkdir -p "$INSTALLED_DIR"
    sha256sum "$pkg" | cut -d' ' -f1 > "$INSTALLED_DIR/$component"
}

# Installs a local .deb with apt, so its declared dependencies are pulled in
# (dpkg -i would leave the package half-configured if any is missing).
# --reinstall/--allow-downgrades keep dpkg -i's behaviour for the same or an
# older (pinned) version.
install_local_deb() {
    apt-get install -y --reinstall --allow-downgrades "$1"
}

install_engine() {
    local version="${ENGINE_VERSION}"
    local pkg_dir="$(binaries_dir)/engine/$version"

    case "$OS" in
        Debian)
            local deb
            deb=$(find_pkg engine "$pkg_dir" "scanoss_*_amd64.deb")
            if [[ -z "$deb" ]]; then
                echo "Error: No engine .deb package found in $pkg_dir"
                return 1
            fi
            dry_install engine "$deb" "apt-get install" && return 0
            skip_if_unchanged engine "$deb" && return 0
            log "Installing engine from $deb"
            install_local_deb "$deb" || return 1
            mark_installed engine "$deb"
            ;;
        CentOS)
            local rpm
            rpm=$(find_pkg engine "$pkg_dir" "scanoss*.rpm")
            if [[ -z "$rpm" ]]; then
                echo "Error: No engine .rpm package found in $pkg_dir"
                return 1
            fi
            dry_install engine "$rpm" "dnf install" && return 0
            skip_if_unchanged engine "$rpm" && return 0
            log "Installing engine from $rpm"
            dnf -y install "$rpm" || return 1
            mark_installed engine "$rpm"
            ;;
    esac
}

install_ldb() {
    local version="${LDB_VERSION}"
    local pkg_dir="$(binaries_dir)/ldb/$version"

    case "$OS" in
        Debian)
            local deb
            deb=$(find_pkg ldb "$pkg_dir" "ldb_*_amd64.deb")
            if [[ -z "$deb" ]]; then
                echo "Error: No ldb .deb package found in $pkg_dir"
                return 1
            fi
            dry_install ldb "$deb" "apt-get install" && return 0
            skip_if_unchanged ldb "$deb" && return 0
            log "Installing ldb from $deb"
            install_local_deb "$deb" || return 1
            mark_installed ldb "$deb"
            ;;
        CentOS)
            local rpm
            rpm=$(find_pkg ldb "$pkg_dir" "ldb*.rpm")
            if [[ -z "$rpm" ]]; then
                echo "Error: No ldb .rpm package found in $pkg_dir"
                return 1
            fi
            dry_install ldb "$rpm" "dnf install" && return 0
            skip_if_unchanged ldb "$rpm" && return 0
            log "Installing ldb from $rpm"
            dnf -y install "$rpm" || return 1
            mark_installed ldb "$rpm"
            ;;
    esac
}

# Scan-only config of the crc64 API: no serving_db, so it serves the scan
# endpoints (through the engine) and the health probes.
write_services_api_config() {
    mkdir -p "$(dirname "$SERVICES_API_CONF")" || return 1
    cat > "$SERVICES_API_CONF" <<CONF
# scanoss-services-api configuration, written by install-scanoss.sh.
# Scan-only node: no serving_db, so it serves the scan endpoints through the
# engine and the health probes. Reference: config.example.yaml in
# https://github.com/scanoss/scanoss.api
server:
  host: 0.0.0.0
  port: ${SERVICES_API_PORT}

scan:
  engine_path: /usr/bin/scanoss
CONF
    chown -R "$RUNTIME_USER:$RUNTIME_USER" "$(dirname "$SERVICES_API_CONF")"
}

write_services_api_unit() {
    cat > "/etc/systemd/system/${SERVICES_API_NAME}.service" <<UNIT
[Unit]
Description=SCANOSS Services API
After=network.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${RUNTIME_USER}
ExecStart=/usr/local/bin/${SERVICES_API_NAME} -config ${SERVICES_API_CONF}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
}

# crc64 API: the linux binary of the on-prem bundle
# (scanoss-services-api-onprem-vX.Y.Z.tar.gz). The bundle is checked against
# its .sha256 and the binary against the bundle's bin/checksums.txt. Then the
# config (only when missing) and the systemd unit are written and the service
# is enabled and (re)started, like env-setup.sh does for the md5 API.
install_services_api() {
    local version="${API_VERSION}"
    local pkg_dir="$(binaries_dir)/api/$version"
    local conf_note="keep $SERVICES_API_CONF"
    [[ -f "$SERVICES_API_CONF" ]] || conf_note="write $SERVICES_API_CONF (scan-only, port $SERVICES_API_PORT)"

    local tgz
    tgz=$(find_pkg api "$pkg_dir" "${SERVICES_API_NAME}-onprem-v*.tar.gz")
    if [[ -z "$tgz" ]]; then
        echo "Error: no ${SERVICES_API_NAME}-onprem-v*.tar.gz bundle found in $pkg_dir"
        return 1
    fi
    if [[ -n "$DRY_RUN" ]]; then
        dry_note "Would install API from $(basename "$tgz") (bin/${SERVICES_API_NAME}-linux-amd64) to /usr/local/bin/$SERVICES_API_NAME,"
        dry_note "  $conf_note, write /etc/systemd/system/${SERVICES_API_NAME}.service and (re)start it"
        return 0
    fi
    skip_if_unchanged api "$tgz" && return 0

    if [[ ! -f "${tgz}.sha256" ]] || ! (cd "$pkg_dir" && sha256sum -c --quiet "$(basename "$tgz").sha256"); then
        echo "Error: $tgz does not match ${tgz}.sha256 (or the file is missing)."
        return 1
    fi

    log "Installing API from $tgz"
    local tmpdir top bin
    tmpdir=$(mktemp -d)
    top=$(basename "$tgz" .tar.gz)
    bin="$tmpdir/$top/bin/${SERVICES_API_NAME}-linux-amd64"
    if ! tar -xzf "$tgz" -C "$tmpdir" "$top/bin/${SERVICES_API_NAME}-linux-amd64" "$top/bin/checksums.txt"; then
        echo "Error: $tgz does not hold $top/bin/${SERVICES_API_NAME}-linux-amd64."
        rm -rf "$tmpdir"
        return 1
    fi
    if ! (cd "$tmpdir/$top/bin" && grep -E "[[:space:]]\*?${SERVICES_API_NAME}-linux-amd64\$" checksums.txt | sha256sum -c --quiet -); then
        echo "Error: ${SERVICES_API_NAME}-linux-amd64 does not match the bundle's bin/checksums.txt."
        rm -rf "$tmpdir"
        return 1
    fi

    # Copied next to the target and renamed over it: a running binary cannot
    # be overwritten in place.
    install -m 0755 "$bin" "/usr/local/bin/.${SERVICES_API_NAME}.new" \
        && mv -f "/usr/local/bin/.${SERVICES_API_NAME}.new" "/usr/local/bin/$SERVICES_API_NAME" \
        || { echo "Error: could not install /usr/local/bin/$SERVICES_API_NAME"; rm -rf "$tmpdir"; return 1; }
    rm -rf "$tmpdir"

    if [[ ! -f "$SERVICES_API_CONF" ]]; then
        write_services_api_config || { echo "Error: could not write $SERVICES_API_CONF"; return 1; }
        log "Wrote $SERVICES_API_CONF"
    fi
    write_services_api_unit || { echo "Error: could not write the ${SERVICES_API_NAME} unit"; return 1; }
    systemctl daemon-reload
    systemctl enable "$SERVICES_API_NAME" >/dev/null 2>&1
    if ! systemctl restart "$SERVICES_API_NAME"; then
        echo "Error: $SERVICES_API_NAME did not start. See: journalctl -u $SERVICES_API_NAME"
        return 1
    fi
    mark_installed api "$tgz"
    log "$SERVICES_API_NAME installed: config $SERVICES_API_CONF, port $SERVICES_API_PORT, logs: journalctl -u $SERVICES_API_NAME"
}

install_api() {
    if [[ "$KB_FORMAT" == "crc64" ]]; then
        install_services_api
        return
    fi
    local version="${API_VERSION}"
    local pkg_dir="$(binaries_dir)/api/$version"

    local tgz
    tgz=$(find_pkg api "$pkg_dir" "scanoss-go_linux-amd64_*.tgz" "scanoss-go-api_*.tgz")
    if [[ -z "$tgz" ]]; then
        echo "Error: No API .tgz package found in $pkg_dir"
        return 1
    fi
    dry_install API "$tgz" "its env-setup.sh" && return 0

    skip_if_unchanged api "$tgz" && return 0
    log "Installing API from $tgz"
    local tmpdir
    tmpdir=$(mktemp -d)
    tar -xzf "$tgz" -C "$tmpdir"

    if [[ -f "$tmpdir/scripts/env-setup.sh" ]]; then
        chmod +x "$tmpdir/scripts/env-setup.sh"
        if ! run_env_setup "$tmpdir/scripts"; then
            echo "Error: API env-setup.sh failed."
            rm -rf "$tmpdir"
            return 1
        fi
    else
        echo "Error: env-setup.sh not found in the API package."
        rm -rf "$tmpdir"
        return 1
    fi
    rm -rf "$tmpdir"
    mark_installed api "$tgz"
}

install_encoder() {
    if [[ -z "$WITH_ENCODER" ]]; then
        echo "scanoss-encoder is not used with the $KB_FORMAT format, skipping."
        return 0
    fi
    local version="${ENCODER_VERSION}"
    local pkg_dir="$(binaries_dir)/scanoss-encoder/$version"

    local tgz
    if [[ -n "$DRY_RUN" ]]; then
        tgz=$(find_pkg scanoss-encoder "$pkg_dir" "*.tar.gz")
        [[ -n "$tgz" ]] || { echo "Warning: no scanoss-encoder .tar.gz found in $pkg_dir"; return 1; }
        dry_install scanoss-encoder "$tgz" "copy libscanoss_encoder.so to /usr/lib"
        return 0
    fi
    tgz=$(find "$pkg_dir" -maxdepth 1 -name "*.tar.gz" | head -1)
    if [[ -n "$tgz" ]]; then
        skip_if_unchanged encoder "$tgz" && return 0
        log "Extracting encoder from $tgz"
        tar -xzf "$tgz" -C "$pkg_dir"
    fi

    if [[ -f "$pkg_dir/libscanoss_encoder.so" ]]; then
        cp "$pkg_dir/libscanoss_encoder.so" /usr/lib/libscanoss_encoder.so || return 1
        ldconfig
        mark_installed encoder "${tgz:-$pkg_dir/libscanoss_encoder.so}"
        log "scanoss-encoder installed."
    else
        echo "Warning: libscanoss_encoder.so not found in $pkg_dir"
        return 1
    fi
}

fix_ownership() {
    if [[ -n "$DRY_RUN" ]]; then dry_note "Would set the ownership of the SCANOSS directories to $RUNTIME_USER"; return 0; fi
    log "Setting ownership for SCANOSS directories..."
    chown -R "$RUNTIME_USER:$RUNTIME_USER" "/var/log/$APP_NAME" 2>/dev/null || true
    chown -R "$RUNTIME_USER:$RUNTIME_USER" "/usr/local/etc/$APP_NAME" 2>/dev/null || true
    [[ -d /bin/scanoss ]] && chown -R "$RUNTIME_USER:$RUNTIME_USER" /bin/scanoss
    [[ -d /bin/ldb ]] && chown -R "$RUNTIME_USER:$RUNTIME_USER" /bin/ldb
    [[ -f /usr/lib/libscanoss_encoder.so ]] && chown "$RUNTIME_USER:$RUNTIME_USER" /usr/lib/libscanoss_encoder.so
}

# ─── Decoration Services ────────────────────────────────────────────────────

DECORATION_SERVICES=(dependencies components vulnerabilities cryptography geoprovenance licenses folder-hashing-api)

install_decoration_service() {
    local service="$1"
    local version="latest"
    local pkg_dir="$APP_DIR/$service/$version"

    local tgz
    tgz=$(find_pkg "$service" "$pkg_dir" "scanoss-${service}-api_linux-amd64_*.tgz" "scanoss-${service}_linux-amd64_*.tgz")
    if [[ -z "$tgz" ]]; then
        echo "Error: No .tgz package found for $service in $pkg_dir"
        echo "  Run 'Download components from SFTP' first."
        return 1
    fi
    dry_install "$service" "$tgz" "its env-setup.sh" && return 0

    skip_if_unchanged "$service" "$tgz" && return 0
    log "Installing $service from $tgz"
    local tmpdir
    tmpdir=$(mktemp -d)
    tar -xzf "$tgz" -C "$tmpdir"

    if [[ -f "$tmpdir/scripts/env-setup.sh" ]]; then
        chmod +x "$tmpdir/scripts/env-setup.sh"
        if ! run_env_setup "$tmpdir/scripts"; then
            echo "Error: $service env-setup.sh failed."
            rm -rf "$tmpdir"
            return 1
        fi
    else
        echo "Error: env-setup.sh not found in the $service package."
        rm -rf "$tmpdir"
        return 1
    fi
    rm -rf "$tmpdir"
    mark_installed "$service" "$tgz"
}

# Downloads the given services, or all of them when called without arguments.
download_decoration_services() {
    local services=("$@")
    [[ ${#services[@]} -eq 0 ]] && services=("${DECORATION_SERVICES[@]}")

    if ! command -v lftp &>/dev/null; then
        echo "Error: lftp is not installed. Run option 2 (Install dependencies) first."
        return 1
    fi
    load_sftp_creds || return 1

    echo ""
    echo "Downloading decoration services"
    echo "────────────────────────────────"
    local rc=0
    for svc in "${services[@]}"; do
        download_component "$svc" "latest" "$SERVICES_REMOTE_BASE" "$svc" "$APP_DIR" || rc=1
    done
    return $rc
}

install_decoration_select() {
    echo ""
    echo "Select decoration service to install:"
    select svc in "All decoration services" "${DECORATION_SERVICES[@]}" "Back"; do
        case "$svc" in
            "All decoration services")
                for s in "${DECORATION_SERVICES[@]}"; do
                    install_decoration_service "$s"
                done
                break
                ;;
            "Back") break ;;
            *)
                if [[ -n "$svc" ]]; then
                    install_decoration_service "$svc"
                    break
                else
                    echo "Invalid option."
                fi
                ;;
        esac
    done
}

install_all() {
    echo ""
    echo "Installing all SCANOSS components ($KB_FORMAT)"
    echo "──────────────────────────────────"
    local rc=0
    create_scanoss_user
    create_directories
    # ldb first: the engine rpm requires libldb.so, provided by the ldb package
    install_ldb || rc=1
    install_engine || rc=1
    install_api || rc=1
    if [[ -n "$WITH_ENCODER" ]]; then
        install_encoder || rc=1
    fi
    fix_ownership
    echo ""
    if [[ $rc -ne 0 ]]; then
        echo "Error: one or more core components failed to install. See $LOG_FILE"
        return 1
    fi
    if [[ -n "$DRY_RUN" ]]; then
        echo "Core components checked (dry run: nothing was installed)."
        return 0
    fi
    echo "All core components installed. Run the test script to verify:"
    echo "  ./test.sh"
    if [[ -z "$ACTION" ]]; then
        echo ""
        echo "To install decoration services, use menu option 8."
    fi
}

# Menu option 1 / -a all (plus the -s decoration services). Stops before
# installing if the dependencies, SFTP check or any download fail, and returns
# non-zero so scheduled jobs see it.
install_everything() {
    SKIP_UNCHANGED=1
    create_scanoss_user
    create_directories
    install_dependencies || { echo "Error: dependency installation failed."; return 1; }
    setup_sftp || return 1
    local rc=0
    download_all || rc=1
    if [[ ${#DECORATION_SELECTED[@]} -gt 0 ]]; then
        download_decoration_services "${DECORATION_SELECTED[@]}" || rc=1
    fi
    [[ $rc -eq 0 ]] || { echo "Error: download failed, nothing was installed."; return 1; }

    install_all || rc=1
    local svc
    for svc in "${DECORATION_SELECTED[@]}"; do
        install_decoration_service "$svc" || rc=1
    done
    if [[ ${#DECORATION_SELECTED[@]} -gt 0 && $rc -ne 0 ]]; then
        echo "Error: one or more components failed to install. See $LOG_FILE"
    fi
    if [[ -n "$DRY_RUN" && $rc -eq 0 ]]; then
        echo ""
        echo "Dry run finished: nothing was downloaded, installed or changed."
    fi
    return $rc
}

install_select() {
    echo ""
    echo "Select component to install:"
    select app in "All core components" "engine" "ldb" "API" "encoder" "Back"; do
        case "$app" in
            "All core components") install_all; break ;;
            "engine") install_engine; break ;;
            "ldb") install_ldb; break ;;
            "API") install_api; break ;;
            "encoder") install_encoder; break ;;
            "Back") break ;;
            *) echo "Invalid option." ;;
        esac
    done
}

# ─── Version Selection ──────────────────────────────────────────────────────

versions_summary() {
    local v="engine=$ENGINE_VERSION, ldb=$LDB_VERSION, api=$API_VERSION"
    [[ -n "$WITH_ENCODER" ]] && v+=", encoder=$ENCODER_VERSION"
    echo "$v"
}

# Engine and ldb crc64 releases are named <version>-crc64 on SFTP: add the
# suffix for crc64 when missing, and drop it for md5. The API keeps plain
# version numbers in both formats.
format_version() {
    local v="${1%-crc64}"
    [[ "$v" == "latest" ]] && echo "$v" || echo "$v$BINARY_VERSION_SUFFIX"
}

normalize_versions() {
    ENGINE_VERSION=$(format_version "$ENGINE_VERSION")
    LDB_VERSION=$(format_version "$LDB_VERSION")
}

# Selects the KB format: -F, otherwise the format of the installed KB (md5
# when there is none), asked for unless running with -a. Only asked on a
# terminal: menu answers piped to the script (e.g. printf "2\n9\n" | ...)
# must reach the menu, not this prompt. Option 6 changes it later.
select_kb_format() {
    local fmt="$CLI_KB_FORMAT"
    if [[ -z "$fmt" ]]; then
        fmt=$(default_kb_format)
        [[ -z "$ACTION" && -t 0 ]] && fmt=$(prompt_kb_format "$fmt")
    fi
    set_kb_format "$fmt" || exit 1
    normalize_versions
    log "KB format: $KB_FORMAT"
}

# md5 binaries cannot read a crc64 KB. (crc64 binaries read both formats.)
check_binaries_compat() {
    local installed
    installed=$(kb_format_of "$KB_DEFAULT_DIR")
    if [[ "$KB_FORMAT" == "md5" && "$installed" == "crc64" ]]; then
        echo "Error: $KB_DEFAULT_DIR holds a crc64 KB, which md5 binaries cannot read."
        echo "       Use the crc64 format (-F crc64), or remove the crc64 KB first."
        return 1
    fi
    if [[ "$installed" == "mixed" ]]; then
        echo "Warning: $KB_DEFAULT_DIR mixes md5 and crc64 tables; it must be replaced."
    fi
    return 0
}

select_versions() {
    echo ""
    echo "Current KB format: $KB_FORMAT"
    local fmt
    fmt=$(prompt_kb_format "$KB_FORMAT")
    if [[ "$fmt" != "$KB_FORMAT" ]]; then
        local prev="$KB_FORMAT"
        set_kb_format "$fmt"
        if ! check_binaries_compat; then
            set_kb_format "$prev"
            echo "KB format left at $KB_FORMAT."
        fi
        normalize_versions
    fi
    echo ""
    echo "Current versions: $(versions_summary)"
    echo "(\"latest\" uses the most recent release on SFTP)"
    [[ -n "$BINARY_VERSION_SUFFIX" ]] && echo "(engine/ldb versions get the \"$BINARY_VERSION_SUFFIX\" suffix when missing)"
    echo ""
    read -rp "Engine version [$ENGINE_VERSION]: " v
    ENGINE_VERSION="${v:-$ENGINE_VERSION}"
    read -rp "LDB version [$LDB_VERSION]: " v
    LDB_VERSION="${v:-$LDB_VERSION}"
    read -rp "API version [$API_VERSION]: " v
    API_VERSION="${v:-$API_VERSION}"
    if [[ -n "$WITH_ENCODER" ]]; then
        read -rp "Encoder version [$ENCODER_VERSION]: " v
        ENCODER_VERSION="${v:-$ENCODER_VERSION}"
    fi
    normalize_versions
    echo "Versions set ($KB_FORMAT): $(versions_summary)"
}

# ─── Main ───────────────────────────────────────────────────────────────────

parse_args "$@"

echo ""
echo "SCANOSS On-Premise Installer${DRY_RUN:+ (DRY RUN: nothing is downloaded or installed)}"
echo "════════════════════════════"
echo ""

if [[ "$(id -u)" != "0" && -z "$DRY_RUN" ]]; then
    echo "This script must be run as root."
    exit 1
fi

OS=$(detect_os)
log "Detected OS: $OS"

[[ -z "$DRY_RUN" ]] && mkdir -p "$APP_DIR"

select_kb_format
check_binaries_compat || exit 1

if [[ "$ACTION" == "all" ]]; then
    install_everything
    exit $?
fi

while true; do
    echo ""
    echo "Installation Menu"
    echo "─────────────────"
    echo "KB format: $KB_FORMAT"
    echo ""
    echo "1) Install everything (dependencies + download + install core)"
    echo "2) Install system dependencies only"
    echo "3) Setup SFTP credentials"
    echo "4) Download core components from SFTP"
    echo "5) Install core components (from already downloaded files)"
    echo "6) Select KB format and versions (current: $KB_FORMAT; $(versions_summary))"
    echo "7) Download decoration services from SFTP"
    echo "8) Install decoration services"
    echo "9) Quit"
    echo ""
    read -rp "Enter your choice [1-9]: " choice

    case "$choice" in
        1) install_everything ;;
        2) install_dependencies ;;
        3) setup_sftp ;;
        4) download_all ;;
        5) install_select ;;
        6) select_versions ;;
        7) download_decoration_services ;;
        8) install_decoration_select ;;
        9) echo "Exiting."; exit 0 ;;
        *) echo "Invalid option." ;;
    esac
done
