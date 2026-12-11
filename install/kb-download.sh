#!/bin/bash

set -e

###############################################################################
# SCANOSS Knowledge Base Download Script
#
# Downloads the full KB, a KB update, the test KB, a SQLite KB snapshot, an
# HFH KB snapshot, or the cryptography rulesets from the SCANOSS SFTP server,
# and the crc64 full KB, a crc64 KB update or the DuckDB files. Supports both
# lftp (parallel, resumable) and sftp fallback.
#
# Run with -? for the full list of CLI flags.
# All options are optional; any not provided will be prompted interactively
# (unless -y is passed, in which case missing required values are fatal).
###############################################################################

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

LOG_FILE="${HOME}/scanoss_kb_download.log"

# KB formats (md5/crc64): kb_key_len, kb_format_of, check_kb_format. The
# script can also be copied alone to another host: without kb-format.sh it
# works as before, without the md5/crc64 destination checks.
KB_FORMAT_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kb-format.sh"
if [[ -f "$KB_FORMAT_LIB" ]]; then
    source "$KB_FORMAT_LIB"
else
    echo "WARNING: ${KB_FORMAT_LIB} not found: the KB format (md5/crc64) of the destination is not checked." >&2
    KB_DEFAULT_DIR="/var/lib/ldb/oss"
    kb_format_of() { :; }
    check_kb_format() { return 0; }
    existing_dir() {
        local d="$1"
        while [[ ! -d "$d" && "$d" != "/" && "$d" != "." ]]; do d=$(dirname "$d"); done
        echo "$d"
    }
fi

SFTP_HOST=""
SFTP_PORT=""
REMOTE_PATH_FULL="kb/full"
REMOTE_PATH_UPDATE="kb/update"
REMOTE_PATH_TEST="kb/test/oss"
REMOTE_PATH_SQLITE="kb/sqlite"
REMOTE_PATH_HFH="kb/hfh"
REMOTE_PATH_CRYPTO_RULESETS="services/cryptography/rules/dca"
REMOTE_PATH_CRC64_FULL="kb/crc64/full"
REMOTE_PATH_CRC64_UPDATE="kb/crc64/update"
REMOTE_PATH_DUCKDB="kb/duckdb"

MODE=""            # "full", "update", "test", "sqlite", "hfh", "crypto_rulesets",
                   # "crc64_full", "crc64_update", or "duckdb"
DOWNLOAD_TOOL=""   # set during init: "lftp" or "sftp"
SFTP_USER=""
SFTP_PASS=""
LFTP_THREADS="25"
CONNECT_TIMEOUT="15"   # seconds; connect timeout for the pre-flight check and
                       # every sftp/lftp connection. Override with -w.

# Non-interactive mode and per-prompt overrides.
# When NON_INTERACTIVE is set the script never reads from stdin: missing
# required values are fatal, defaults are taken for optional values, and
# all confirmation prompts are auto-accepted (with -f required to override
# the disk-space safety check).
NON_INTERACTIVE=""
DRY_RUN=""           # -n: every step but the download itself
KB_VERSION=""        # full/update version; defaults to LATEST.txt when empty
OSS_DEST=""          # test-mode destination, or full-mode 'oss' destination
REST_DEST=""         # full-mode destination for non-oss items
DOWNLOAD_BASE=""     # update-mode download base directory
FORCE_DISK=""        # continue download when free space < required size
COMPRESS=""          # enable SSH transport compression (-C)

# Set by the disk-space check; consumed by the sftp progress poller. Stays
# empty if metadata.json is missing or has no total_size_bytes field.
REMOTE_SIZE_BYTES=""

# SSH transport compression. Populated by init_compression_settings() when
# -C is given, and spliced into every sftp / lftp invocation. Off by default
# because zlib overhead exceeds the bandwidth saving on fast links carrying
# already-dense payloads (hashes, indexes); useful for slow links.
SSH_COMPRESS_FLAGS=""

# Authentication. Password only: public-key auth is disabled outright so no
# key from ssh-agent or ~/.ssh is ever offered. A rejected key would otherwise
# burn one of the server's allowed auth attempts before the password is sent.
SSH_AUTH_FLAGS="-oPubkeyAuthentication=no -oPreferredAuthentications=password,keyboard-interactive"

# lftp talks to the SFTP server through this ssh command line. Rebuilt by
# init_compression_settings() when -C is given.
LFTP_CONNECT_SETTINGS="set sftp:connect-program \"ssh -a -x ${SSH_AUTH_FLAGS}\";"

# PID of the background progress poller (only used for sftp downloads).
PROGRESS_PID=""

# PID of the lftp mirror run by run_with_disk_watchdog(), and the free space
# (bytes) below which the watchdog stops it: 100 MiB.
WATCHED_PID=""
DISK_FULL_BYTES=$(( 100 * 1024 * 1024 ))

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log() {
    echo "$(date +'%Y-%m-%d %H:%M:%S') - $1" >> "$LOG_FILE"
}

dry_note() {
    echo "[dry-run] $*"
}

# mkdir -p, skipped in a dry run.
make_dir() {
    [[ -n "$DRY_RUN" ]] && return 0
    mkdir -p "$@"
}

dry_run_done() {
    echo
    echo "Dry run finished: nothing was downloaded."
    log "Dry run finished: nothing was downloaded."
}

die() {
    echo "ERROR: $*" >&2
    log "ERROR: $*"
    exit 1
}

usage() {
    echo "Usage: $0 [-n] [-m mode] [-h host] [-P port] [-u user] [-p password]"
    echo "          [-t threads] [-d tool] [-w timeout] [-V version] [-o path]"
    echo "          [-r path] [-D path] [-y] [-f] [-C]"
    echo
    echo "Connection / mode options:"
    echo "  -m    Download mode: full, update, test, sqlite, hfh, crypto_rulesets,"
    echo "        crc64_full, crc64_update, or duckdb"
    echo "  -h    SFTP host"
    echo "  -P    SFTP port"
    echo "  -u    SFTP username"
    echo "  -p    SFTP password"
    echo "  -t    lftp parallel threads (default: ${LFTP_THREADS})"
    echo "  -d    Download tool: lftp or sftp"
    echo "  -w    Connection timeout in seconds (default: ${CONNECT_TIMEOUT}). Applied to the"
    echo "        pre-flight connection check and every sftp/lftp connection."
    echo "  -C    Enable SSH transport compression for the download. Off by"
    echo "        default; useful on slow links. May slow downloads down on"
    echo "        fast links carrying already-dense data (hashes, indexes)."
    echo
    echo "Path / version overrides (skip the matching interactive prompt):"
    echo "  -V    Version (every mode except test); default: latest from LATEST.txt"
    echo "  -o    Destination path:"
    echo "          test mode       -> test-KB destination (default: /var/lib/ldb/oss)"
    echo "          full mode       -> 'oss' folder destination (default: /var/lib/ldb/oss)"
    echo "          crc64_full mode -> 'oss' folder destination (default: /var/lib/ldb/oss)"
    echo "        The KB is not written into a folder holding a KB of the other format"
    echo "        (md5/crc64, told by the key length in the table .cfg files)."
    echo "  -r    full/crc64_full mode: destination for non-oss items"
    echo "        (default: /tmp/scanoss_kb_full_<version>, or"
    echo "         /tmp/scanoss_kb_crc64_full_<version> for crc64_full)"
    echo "  -D    update/crc64_update/sqlite/duckdb/hfh/crypto_rulesets mode: download"
    echo "        base directory (defaults: /tmp/scanoss_kb_update for update,"
    echo "        /tmp/scanoss_kb_crc64_update for crc64_update, cwd for the others."
    echo "         Final path: <D>/<version>, or <D>/<version>.zip for hfh.)"
    echo
    echo "Non-interactive flags:"
    echo "  -n    Dry run: connect, list the versions, check the destination and the"
    echo "        disk space, but download nothing and create no folders"
    echo "  -y    Don't prompt; use defaults for unspecified values, auto-confirm"
    echo "        download. Required values (-m, -h, -P, -u, -p) must be supplied."
    echo "  -f    Force download even if free disk space is below required size"
    echo "        (only meaningful with -y; without -y you are prompted)"
    echo
    echo "  -?    Show this help"
    exit 0
}

# lftp options and sftp connect options applied to every invocation. Both are
# built by init_timeouts() (after parse_args) so they honour the -w override.
#
#   LFTP_SETTINGS    - sftp:auto-confirm accepts unknown host keys instead of
#                      failing with a cryptic error (matches the sftp fallback's
#                      -oStrictHostKeyChecking). The net:* limits bound how long
#                      lftp waits and retries: without net:max-retries lftp
#                      retries a failed connection (e.g. a wrong port) forever,
#                      so the script would hang instead of erroring out.
#                      xfer:disk-full-fatal makes a full disk fail the download;
#                      by default lftp waits for space to be freed, forever.
#   SFTP_CONNECT_OPTS- ConnectTimeout makes a wrong host/port fail in seconds
#                      instead of hanging on the TCP connect; the ServerAlive
#                      settings drop a connection that goes silent mid-transfer
#                      rather than blocking indefinitely.
LFTP_SETTINGS=""
SFTP_CONNECT_OPTS=""

init_timeouts() {
    if ! [[ "$CONNECT_TIMEOUT" =~ ^[0-9]+$ ]] || (( CONNECT_TIMEOUT < 1 )); then
        die "Invalid -w timeout: '${CONNECT_TIMEOUT}'. Must be a positive integer (seconds)."
    fi
    LFTP_SETTINGS="set sftp:auto-confirm yes; set net:timeout ${CONNECT_TIMEOUT}; set net:max-retries 3; set net:reconnect-interval-base 5; set net:reconnect-interval-multiplier 1; set xfer:disk-full-fatal true;"
    SFTP_CONNECT_OPTS="-oConnectTimeout=${CONNECT_TIMEOUT} -oServerAliveInterval=15 -oServerAliveCountMax=4"
}

# Run an SFTP batch command and return stdout.
sftp_cmd() {
    local cmd="$1"
    sshpass -p "$SFTP_PASS" \
        sftp -P "$SFTP_PORT" -oBatchMode=no -oStrictHostKeyChecking=accept-new $SFTP_CONNECT_OPTS $SSH_AUTH_FLAGS $SSH_COMPRESS_FLAGS \
        "$SFTP_USER@$SFTP_HOST" <<< "$cmd" 2>/dev/null
}

# Run an lftp command and return stdout.
lftp_cmd() {
    local cmd="$1"
    lftp -u "$SFTP_USER","$SFTP_PASS" \
        -e "${LFTP_CONNECT_SETTINGS} ${LFTP_SETTINGS} $cmd; exit" \
        "sftp://${SFTP_HOST}:${SFTP_PORT}" 2>/dev/null
}

# Opt-in compression setup. Called after parse_args. No-op unless -C was given.
init_compression_settings() {
    if [[ -n "$COMPRESS" ]]; then
        SSH_COMPRESS_FLAGS="-oCompression=yes"
        LFTP_CONNECT_SETTINGS="set sftp:connect-program \"ssh -a -x ${SSH_AUTH_FLAGS} -C\";"
        echo "SSH transport compression enabled (-C)."
    fi
}

# Format a duration in seconds as a compact string (e.g. "45s", "2m31s", "1h23m").
format_duration() {
    local s="$1"
    if (( s >= 3600 )); then
        printf "%dh%02dm" $(( s / 3600 )) $(( (s % 3600) / 60 ))
    elif (( s >= 60 )); then
        printf "%dm%02ds" $(( s / 60 )) $(( s % 60 ))
    else
        printf "%ds" "$s"
    fi
}

# Background progress poller for sftp downloads. lftp prints its own per-file
# progress; sftp does not show an aggregate. Polls $dest size against
# $REMOTE_SIZE_BYTES every 3s and rewrites a single \r-terminated line with
# bytes / total / pct, average rate (since download start), elapsed, and ETA.
progress_monitor() {
    local dest="$1" expected="$2"
    # $SECONDS resets to 0 in this background subshell, so it tracks elapsed
    # time since the download started rather than since script start.
    while sleep 3; do
        # Accept either a directory or a single file (hfh mode downloads a .zip).
        [[ -e "$dest" ]] || continue
        local current
        current=$(du -sb "$dest" 2>/dev/null | awk '{print $1}')
        [[ -z "$current" || "$current" -eq 0 ]] && continue
        local elapsed=$SECONDS
        (( elapsed < 1 )) && elapsed=1
        local rate=$(( current / elapsed ))
        local rate_hr="$(numfmt --to=iec "$rate")/s"
        local elapsed_hr="$(format_duration "$elapsed")"
        if [[ -n "$expected" && "$expected" -gt 0 ]]; then
            local pct=$(( current * 100 / expected ))
            local remaining=$(( expected - current ))
            local eta_hr="?"
            if (( remaining <= 0 )); then
                eta_hr="0s"
            elif (( rate > 0 )); then
                eta_hr="$(format_duration $(( remaining / rate )))"
            fi
            printf "\r  progress: %s / %s (%d%%)  %s  elapsed %s  ETA %s   " \
                "$(numfmt --to=iec "$current")" \
                "$(numfmt --to=iec "$expected")" \
                "$pct" \
                "$rate_hr" \
                "$elapsed_hr" \
                "$eta_hr"
        else
            printf "\r  progress: %s  %s  elapsed %s   " \
                "$(numfmt --to=iec "$current")" \
                "$rate_hr" \
                "$elapsed_hr"
        fi
    done
}

start_progress() {
    local dest="$1"
    [[ "$DOWNLOAD_TOOL" != "sftp" ]] && return
    progress_monitor "$dest" "$REMOTE_SIZE_BYTES" &
    PROGRESS_PID=$!
}

stop_progress() {
    [[ -z "$PROGRESS_PID" ]] && return
    kill "$PROGRESS_PID" 2>/dev/null || true
    wait "$PROGRESS_PID" 2>/dev/null || true
    PROGRESS_PID=""
    echo  # finalize the \r line with a newline
}

# Runs a download command, stopping it when the disk holding $1 runs full.
# Needed for lftp's mirror: with xfer:disk-full-fatal each file fails at once,
# but mirror still tries every remaining file (tens of thousands in a full KB)
# before it exits. The limit is above 0 because ext4 keeps space for root and
# XFS keeps a reserve, so a full disk does not always show 0 free.
run_with_disk_watchdog() {
    local dir="$1" full="" rc=0
    shift
    "$@" &
    WATCHED_PID=$!
    while kill -0 "$WATCHED_PID" 2>/dev/null; do
        if (( $(df -B1 --output=avail "$dir" | tail -n1) < DISK_FULL_BYTES )); then
            full=1
            kill "$WATCHED_PID" 2>/dev/null || true
            break
        fi
        sleep 2
    done
    wait "$WATCHED_PID" || rc=$?
    WATCHED_PID=""
    [[ -n "$full" ]] && die "The disk holding ${dir} is full (less than 100 MiB free); download stopped."
    return $rc
}

# Stops the watched download when the script exits. A command started in the
# background ignores Ctrl-C, so it would otherwise keep running on its own.
stop_watched() {
    [[ -z "$WATCHED_PID" ]] && return
    kill "$WATCHED_PID" 2>/dev/null || true
    WATCHED_PID=""
}

# List directories under a remote path, returning just the basenames.
# Note: on SFTP servers that don't chroot, `ls -l <path>` prefixes each entry
# with the path; the trailing `sed` normalizes the output to bare basenames.
# `sed 's|.*/||'` is a no-op on already-bare names, so the chrooted case is
# unaffected.
list_remote_dirs() {
    local remote_path="$1"
    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        lftp_cmd "ls \"$remote_path\"" | awk '/^d/ {print $NF}' | grep -v '^\.\.*$' | sort
    else
        sftp_cmd "ls -l \"$remote_path\"" | awk '/^d/ {print $NF}' | sed 's|.*/||' | grep -v '^\.\.*$' | sort
    fi
}

# Read a remote file's content (e.g. LATEST.txt).
read_remote_file() {
    local remote_path="$1"
    local tmpfile
    tmpfile=$(mktemp)
    rm -f "$tmpfile"
    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        lftp -u "$SFTP_USER","$SFTP_PASS" \
            -e "${LFTP_CONNECT_SETTINGS} ${LFTP_SETTINGS} get \"$remote_path\" -o \"$tmpfile\"; exit" \
            "sftp://${SFTP_HOST}:${SFTP_PORT}" &>/dev/null
    else
        sftp_cmd "get \"$remote_path\" \"$tmpfile\"" >/dev/null 2>&1
    fi
    cat "$tmpfile"
    rm -f "$tmpfile"
}

# List all top-level items (files and dirs) under a remote path. See
# list_remote_dirs above for why the sftp branch needs the trailing sed.
list_remote_items() {
    local remote_path="$1"
    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        lftp_cmd "ls \"$remote_path\"" | awk '/^[-dl]/ {print $NF}' | grep -v '^\.\.*$' | sort
    else
        sftp_cmd "ls -l \"$remote_path\"" | awk '/^[-dl]/ {print $NF}' | sed 's|.*/||' | grep -v '^\.\.*$' | sort
    fi
}

# Download a remote directory or file to a local path. Writes the contents
# of $remote_path into $local_path (matches lftp mirror semantics on both
# branches, even when the user-supplied basename differs from the remote).
download_path() {
    local remote_path="$1"
    local local_path="$2"

    # A symlinked destination (e.g. /var/lib/ldb/oss -> /data/oss) is resolved
    # first: lftp's mirror and the sftp rename below would replace the link
    # with a real folder, putting the data on the link's filesystem instead.
    [[ -L "$local_path" ]] && local_path=$(readlink -f "$local_path")

    if [[ -n "$DRY_RUN" ]]; then
        dry_note "Would download ${remote_path} to ${local_path} (${DOWNLOAD_TOOL})"
        return 0
    fi

    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        mkdir -p "$local_path"
        echo "Downloading ${remote_path} with lftp (${LFTP_THREADS} parallel threads, resumable)..."
        run_with_disk_watchdog "$local_path" lftp -u "$SFTP_USER","$SFTP_PASS" \
            -e "${LFTP_CONNECT_SETTINGS} ${LFTP_SETTINGS} mirror -c -P ${LFTP_THREADS} \"$remote_path\" \"$local_path\"; exit" \
            "sftp://${SFTP_HOST}:${SFTP_PORT}"
    else
        echo "Downloading ${remote_path} with sftp..."
        # sftp -r always writes to $parent_dir/$(basename $remote_path), so
        # download into the parent and rename if the user's destination has
        # a different basename.
        local parent_dir remote_base local_base
        parent_dir=$(dirname "$local_path")
        remote_base=$(basename "$remote_path")
        local_base=$(basename "$local_path")
        mkdir -p "$parent_dir"

        # Watch the in-flight directory ($parent_dir/$remote_base) since the
        # final rename only happens after sftp returns.
        # Run sftp from inside $parent_dir with `.` as the local arg:
        # OpenSSH sftp's single-shot CLI re-splits the local arg on whitespace
        # even when bash passes one quoted arg, so a $parent_dir containing
        # spaces would silently land in the wrong directory.
        start_progress "$parent_dir/$remote_base"
        ( cd "$parent_dir" && sshpass -p "$SFTP_PASS" \
            sftp -P "$SFTP_PORT" -oBatchMode=no -oStrictHostKeyChecking=accept-new $SFTP_CONNECT_OPTS $SSH_AUTH_FLAGS $SSH_COMPRESS_FLAGS \
            -r "$SFTP_USER@$SFTP_HOST:$remote_path" . )
        stop_progress

        if [[ "$remote_base" != "$local_base" ]]; then
            rm -rf "$local_path"
            mv "$parent_dir/$remote_base" "$local_path"
        fi
    fi
}

# Download a single remote file to a local file path (hfh mode). lftp uses
# pget for parallel chunks of the same file; sftp uses a single-stream get.
download_file() {
    local remote_path="$1"
    local local_path="$2"

    if [[ -n "$DRY_RUN" ]]; then
        dry_note "Would download ${remote_path} to ${local_path} (${DOWNLOAD_TOOL})"
        return 0
    fi

    mkdir -p "$(dirname "$local_path")"

    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        echo "Downloading ${remote_path} with lftp (${LFTP_THREADS} parallel chunks, resumable)..."
        lftp -u "$SFTP_USER","$SFTP_PASS" \
            -e "${LFTP_CONNECT_SETTINGS} ${LFTP_SETTINGS} pget -c -n ${LFTP_THREADS} \"$remote_path\" -o \"$local_path\"; exit" \
            "sftp://${SFTP_HOST}:${SFTP_PORT}"
    else
        echo "Downloading ${remote_path} with sftp..."
        local local_dir local_base
        local_dir=$(dirname "$local_path")
        local_base=$(basename "$local_path")
        # See download_path for why we cd first instead of passing $local_path
        # directly: OpenSSH sftp's CLI re-splits the local arg on whitespace.
        start_progress "$local_path"
        ( cd "$local_dir" && sshpass -p "$SFTP_PASS" \
            sftp -P "$SFTP_PORT" -oBatchMode=no -oStrictHostKeyChecking=accept-new $SFTP_CONNECT_OPTS $SSH_AUTH_FLAGS $SSH_COMPRESS_FLAGS \
            "$SFTP_USER@$SFTP_HOST:$remote_path" "$local_base" )
        stop_progress
    fi
}

# Return the size in bytes of a single remote file. Used by hfh mode where
# the KB ships a flat .zip with no metadata.json; the size comes from the
# 5th column of an `ls -l`-style listing. Note: lftp's `ls -l <file>` is
# server-passthrough and refuses a non-directory argument, so use `cls -l`
# (lftp's own client-side listing) instead. Output is empty on failure.
get_remote_file_size() {
    local remote_path="$1"
    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        lftp_cmd "cls -l \"$remote_path\"" | awk '/^-/ {print $5; exit}'
    else
        sftp_cmd "ls -l \"$remote_path\"" | awk '/^-/ {print $5; exit}'
    fi
}

# Download the full KB with split destinations:
#   - the "oss" subfolder goes to oss_dest
#   - everything else goes to rest_dest
download_full_kb() {
    local remote_version_path="$1"   # e.g., kb/full/26.03
    local oss_dest="$2"               # e.g., /var/lib/ldb/oss
    local rest_dest="$3"              # e.g., /tmp/scanoss_kb_full_26.03

    # 1) Download oss folder
    echo
    echo "Downloading 'oss' folder to ${oss_dest} ..."
    download_path "${remote_version_path}/oss" "$oss_dest"

    # 2) Download all other top-level items
    echo
    echo "Downloading remaining items to ${rest_dest} ..."
    make_dir "$rest_dest"

    local items dirs
    items=$(list_remote_items "$remote_version_path")
    dirs=$(list_remote_dirs "$remote_version_path")

    # lftp's mirror only takes directories, so plain files (README.md,
    # metadata.json, ...) are fetched with download_file.
    while IFS= read -r item; do
        item=$(echo "$item" | tr -d '[:space:]')
        [[ -z "$item" || "$item" == "oss" ]] && continue
        if grep -qxF "$item" <<< "$dirs"; then
            download_path "${remote_version_path}/${item}" "${rest_dest}/${item}"
        else
            download_file "${remote_version_path}/${item}" "${rest_dest}/${item}"
        fi
    done <<< "$items"
}

# Check a downloaded cryptography ruleset: its dca-<version>.tar.gz against
# the checksum_sha256 of its manifest.json.
verify_crypto_ruleset() {
    local dir="$1" version="$2" sum
    sum=$(grep -oE '"checksum_sha256":[[:space:]]*"[0-9a-f]{64}"' "${dir}/manifest.json" 2>/dev/null | grep -oE '[0-9a-f]{64}' || true)
    [[ -n "$sum" ]] || die "No checksum_sha256 in ${dir}/manifest.json: the download is incomplete. Remove ${dir} and run the script again."
    echo "${sum}  ${dir}/dca-${version}.tar.gz" | sha256sum -c --quiet - >/dev/null 2>&1 \
        || die "Checksum mismatch for ${dir}/dca-${version}.tar.gz. Remove ${dir} and run the script again."
    echo "Checksum OK (sha256 from manifest.json)."
    log "Cryptography ruleset ${version} checksum OK"
}

# Check each downloaded NAME.duckdb against the sha256 in its NAME.duckdb.sha256
# ("<hash>  NAME.duckdb"). A mismatching file is removed by the user and
# downloaded again: the other files are kept, as the download resumes.
verify_duckdb() {
    local dir="$1" db sum n=0
    for db in "$dir"/*.duckdb; do
        [[ -e "$db" ]] || continue
        sum=$(grep -oE '^[0-9a-f]{64}' "${db}.sha256" 2>/dev/null | head -n1 || true)
        [[ -n "$sum" ]] || die "No checksum in ${db}.sha256: the download is incomplete. Run the script again."
        echo "Verifying $(basename "$db") ..."
        echo "${sum}  ${db}" | sha256sum -c --quiet - >/dev/null 2>&1 \
            || die "Checksum mismatch for ${db}. Remove it and run the script again."
        n=$(( n + 1 ))
    done
    (( n > 0 )) || die "No .duckdb file in ${dir}: the download is incomplete. Run the script again."
    echo "Checksums OK (${n} DuckDB file(s), sha256)."
    log "DuckDB checksums OK in ${dir} (${n} file(s))"
}

# ---------------------------------------------------------------------------
# Initialization
# ---------------------------------------------------------------------------

parse_args() {
    while getopts "m:h:P:u:p:t:d:V:o:r:D:w:nyfC?" opt; do
        case $opt in
            m) MODE="$OPTARG" ;;
            h) SFTP_HOST="$OPTARG" ;;
            P) SFTP_PORT="$OPTARG" ;;
            u) SFTP_USER="$OPTARG" ;;
            p) SFTP_PASS="$OPTARG" ;;
            t) LFTP_THREADS="$OPTARG" ;;
            d) DOWNLOAD_TOOL="$OPTARG" ;;
            w) CONNECT_TIMEOUT="$OPTARG" ;;
            V) KB_VERSION="$OPTARG" ;;
            o) OSS_DEST="$OPTARG" ;;
            r) REST_DEST="$OPTARG" ;;
            D) DOWNLOAD_BASE="$OPTARG" ;;
            n) DRY_RUN=1 ;;
            y) NON_INTERACTIVE=1 ;;
            f) FORCE_DISK=1 ;;
            C) COMPRESS=1 ;;
            ?) usage ;;
        esac
    done
}

check_sshpass() {
    if ! command -v sshpass &>/dev/null; then
        die "sshpass is required but not installed. Install it with: apt install sshpass"
    fi
}

init_download_tool() {
    # If already set via -d flag, validate and return
    if [[ -n "$DOWNLOAD_TOOL" ]]; then
        case "$DOWNLOAD_TOOL" in
            lftp) command -v lftp &>/dev/null || die "lftp was requested but is not installed." ;;
            sftp) ;; # always available
            *)    die "Unknown download tool: ${DOWNLOAD_TOOL}. Use lftp or sftp." ;;
        esac
        echo "Using ${DOWNLOAD_TOOL} for downloads."
        return
    fi

    # Auto-detect: prefer lftp; if missing, fall back to sftp automatically
    # under -y, or ask the user otherwise.
    if command -v lftp &>/dev/null; then
        DOWNLOAD_TOOL="lftp"
        echo "Using lftp for downloads (parallel, resumable)."
    elif [[ -n "$NON_INTERACTIVE" ]]; then
        DOWNLOAD_TOOL="sftp"
        echo "lftp is not installed; falling back to sftp (-y)."
    else
        echo
        echo "lftp is not installed. lftp provides faster parallel downloads."
        echo "You can install it with: apt install lftp"
        echo
        while true; do
            read -p "Continue with sftp instead? (y/n) " yn
            case $yn in
                [Yy]*)
                    DOWNLOAD_TOOL="sftp"
                    echo "Using sftp for downloads."
                    break
                    ;;
                [Nn]*)
                    echo "Install lftp and re-run this script."
                    exit 0
                    ;;
                *)
                    echo "Please answer yes (y) or no (n)."
                    ;;
            esac
        done
    fi
}

prompt_missing_mode() {
    if [[ -n "$MODE" ]]; then
        case "$MODE" in
            full|update|test|sqlite|hfh|crypto_rulesets|crc64_full|crc64_update|duckdb) ;;
            *) die "Invalid mode: ${MODE}. Use 'full', 'update', 'test', 'sqlite', 'hfh', 'crypto_rulesets', 'crc64_full', 'crc64_update', or 'duckdb'." ;;
        esac
        return
    fi

    if [[ -n "$NON_INTERACTIVE" ]]; then
        die "Mode is required in non-interactive mode. Pass -m full|update|test|sqlite|hfh|crypto_rulesets|crc64_full|crc64_update|duckdb."
    fi

    echo
    echo "What do you want to download?"
    echo "  1) Full KB"
    echo "  2) KB update"
    echo "  3) Test KB"
    echo "  4) SQLite KB"
    echo "  5) HFH KB"
    echo "  6) Cryptography rulesets"
    echo "  7) Full KB (crc64)"
    echo "  8) KB update (crc64)"
    echo "  9) DuckDB KB"
    echo
    while true; do
        read -p "Select [1-9]: " choice
        case $choice in
            1) MODE="full"; break ;;
            2) MODE="update"; break ;;
            3) MODE="test"; break ;;
            4) MODE="sqlite"; break ;;
            5) MODE="hfh"; break ;;
            6) MODE="crypto_rulesets"; break ;;
            7) MODE="crc64_full"; break ;;
            8) MODE="crc64_update"; break ;;
            9) MODE="duckdb"; break ;;
            *) echo "Please enter a number from 1 to 9." ;;
        esac
    done
}

# Key length of the LDB tables a mode writes into its 'oss' destination
# (16 md5, 8 crc64); empty for the modes that do not write LDB tables. The
# test KB is only published in md5.
mode_key_len() {
    case "$1" in
        full|test) echo 16 ;;
        crc64_full) echo 8 ;;
    esac
}

# md5 and crc64 tables have the same names, so writing one format into a
# folder holding the other would mix them. Refuses that destination.
check_oss_dest() {
    local mode="$1" dest="$2" len
    len=$(mode_key_len "$mode")
    [[ -z "$len" ]] && return 0
    check_kb_format "$dest" "$len" || die "Aborting: ${dest} holds a KB of the other format (md5/crc64). Move or remove it, or choose another destination."
}

# An update is imported into /var/lib/ldb/oss by its ldb-import.sh: warns when
# that KB is of the other format.
warn_update_target() {
    local mode="$1" label="$2" want_len installed_fmt
    want_len=$([[ "$mode" == "update" ]] && echo 16 || echo 8)
    if ! check_kb_format "$KB_DEFAULT_DIR" "$want_len" 2>/dev/null; then
        installed_fmt=$(kb_format_of "$KB_DEFAULT_DIR")
        echo "WARNING: ${KB_DEFAULT_DIR} holds a ${installed_fmt} KB: do not import this ${label} into it."
        log "WARNING: ${KB_DEFAULT_DIR} holds a ${installed_fmt} KB; ${label} must not be imported there."
    fi
}

# Under -y the destination is known before connecting: check it now, so a
# scheduled run fails at once.
check_oss_dest_early() {
    [[ -n "$NON_INTERACTIVE" ]] || return 0
    check_oss_dest "$MODE" "${OSS_DEST:-/var/lib/ldb/oss}"
}

prompt_missing_connection() {
    if [[ -n "$NON_INTERACTIVE" ]]; then
        [[ -n "$SFTP_HOST" ]] || die "SFTP host is required (-h) in non-interactive mode."
        [[ -n "$SFTP_PORT" ]] || die "SFTP port is required (-P) in non-interactive mode."
        [[ -n "$SFTP_USER" ]] || die "SFTP username is required (-u) in non-interactive mode."
        [[ -n "$SFTP_PASS" ]] || die "SFTP password is required (-p) in non-interactive mode."
        return
    fi

    echo
    if [[ -z "$SFTP_HOST" ]]; then
        read -p "SFTP host: " SFTP_HOST
    fi
    if [[ -z "$SFTP_PORT" ]]; then
        read -p "SFTP port: " SFTP_PORT
    fi
    if [[ -z "$SFTP_USER" ]]; then
        read -p "SFTP username: " SFTP_USER
    fi
    if [[ -z "$SFTP_PASS" ]]; then
        read -sp "SFTP password: " SFTP_PASS
        echo
    fi
    [[ -n "$SFTP_HOST" ]] || die "SFTP host is required."
    [[ -n "$SFTP_PORT" ]] || die "SFTP port is required."
    [[ -n "$SFTP_USER" && -n "$SFTP_PASS" ]] || die "Username and password are required."
}

# Pre-flight connectivity/auth check. Runs one lightweight remote command with
# a short timeout so a wrong host, port, username or password fails here with a
# clear message, instead of hanging (or silently returning "no versions found")
# later during version discovery.
check_connection() {
    echo
    echo "Verifying connection to ${SFTP_HOST}:${SFTP_PORT} ..."
    log "Verifying connection to ${SFTP_HOST}:${SFTP_PORT} as ${SFTP_USER}"

    local output rc
    if [[ "$DOWNLOAD_TOOL" == "lftp" ]]; then
        output=$(lftp -u "$SFTP_USER","$SFTP_PASS" \
            -e "${LFTP_CONNECT_SETTINGS} ${LFTP_SETTINGS} ls; exit" \
            "sftp://${SFTP_HOST}:${SFTP_PORT}" 2>&1) && rc=0 || rc=$?
    else
        output=$(sshpass -p "$SFTP_PASS" \
            sftp -P "$SFTP_PORT" -oBatchMode=no -oStrictHostKeyChecking=accept-new $SFTP_CONNECT_OPTS $SSH_AUTH_FLAGS $SSH_COMPRESS_FLAGS \
            "$SFTP_USER@$SFTP_HOST" <<< "pwd" 2>&1) && rc=0 || rc=$?
    fi

    if (( rc != 0 )); then
        log "Connection check failed (exit ${rc}): ${output}"
        [[ -n "$output" ]] && echo "$output" >&2
        die "Could not connect to ${SFTP_HOST}:${SFTP_PORT} as '${SFTP_USER}'. Check the host, port, username and password (the SFTP server uses a custom port, not 22)."
    fi

    echo "Connection OK."
    log "Connection check succeeded."
}

# ---------------------------------------------------------------------------
# Download workflow
# ---------------------------------------------------------------------------

kb_download_test() {
    local remote_path="$REMOTE_PATH_TEST"
    local default_dest="/var/lib/ldb/oss"

    # Destination
    local test_dest
    if [[ -n "$OSS_DEST" ]]; then
        test_dest="$OSS_DEST"
    elif [[ -n "$NON_INTERACTIVE" ]]; then
        test_dest="$default_dest"
    else
        echo
        read -p "Destination for test KB [${default_dest}]: " dest_input
        test_dest="${dest_input:-$default_dest}"
    fi
    check_oss_dest test "$test_dest"
    make_dir "$(dirname "$test_dest")"

    # Fetch metadata and check disk space. The test KB is not guaranteed to
    # ship a metadata.json, so treat its absence as expected rather than a
    # warning condition.
    echo
    echo "Fetching test KB metadata..."
    local metadata_content
    metadata_content=$(read_remote_file "${remote_path}/metadata.json" 2>/dev/null || true)

    if [[ -n "$metadata_content" ]]; then
        local remote_size
        remote_size=$(echo "$metadata_content" | grep -oE '"total_size_bytes":[[:space:]]*[0-9]+' | grep -oE '[0-9]+$')
        REMOTE_SIZE_BYTES="$remote_size"

        if [[ -n "$remote_size" && "$remote_size" -gt 0 ]]; then
            local local_free
            local_free=$(df -B1 "$(existing_dir "$(dirname "$test_dest")")" | awk 'NR==2 {print $4}')
            local remote_hr
            remote_hr=$(numfmt --to=iec "$remote_size")
            local local_hr
            local_hr=$(numfmt --to=iec "$local_free")

            echo "Test KB size: ${remote_hr}"
            echo "Free space:   ${local_hr} (on $(df "$(existing_dir "$(dirname "$test_dest")")" | awk 'NR==2 {print $1}'))"

            if (( local_free < remote_size )); then
                echo
                echo "WARNING: Not enough disk space. Need ${remote_hr} but only ${local_hr} available."
                log "Insufficient disk space for test KB: need ${remote_hr}, have ${local_hr}"
                if [[ -n "$NON_INTERACTIVE" ]]; then
                    if [[ -n "$FORCE_DISK" ]]; then
                        echo "Continuing despite low disk space (-f)."
                    else
                        die "Aborting download: low disk space. Re-run with -f to override."
                    fi
                else
                    while true; do
                        read -p "Continue download anyway? [y/N] " yn
                        yn="${yn:-n}"
                        case $yn in
                            [Yy]*) echo "Continuing despite low disk space."; break ;;
                            [Nn]*) echo "Aborting download."; return ;;
                            *)     echo "Please answer yes (y) or no (n)." ;;
                        esac
                    done
                fi
            else
                echo "Disk space OK."
            fi
        fi
    else
        echo "Note: test KB does not include metadata.json; skipping disk space check."
    fi

    # Prompt for thread count if using lftp
    if [[ "$DOWNLOAD_TOOL" == "lftp" && -z "$NON_INTERACTIVE" ]]; then
        read -p "lftp parallel threads [${LFTP_THREADS}]: " threads_input
        LFTP_THREADS="${threads_input:-$LFTP_THREADS}"
    fi

    # Final confirmation (skipped under -y)
    echo
    if [[ -z "$NON_INTERACTIVE" ]]; then
        while true; do
            read -p "Download test KB to ${test_dest}? [Y/n] " yn
            yn="${yn:-y}"
            case $yn in
                [Yy]*) break ;;
                [Nn]*) echo "Skipping download."; return ;;
                *)     echo "Please answer yes (y) or no (n)." ;;
            esac
        done
    fi

    log "Starting download of test KB to ${test_dest}"
    download_path "$remote_path" "$test_dest"
    [[ -n "$DRY_RUN" ]] && { dry_run_done; return; }
    echo
    echo "Test KB downloaded to ${test_dest}"
    log "Test KB downloaded to ${test_dest}"
    echo
    echo "Finished downloading test KB."
}

kb_download() {
    local mode="$1"
    local remote_path label default_download

    case "$mode" in
        full)
            remote_path="$REMOTE_PATH_FULL"
            label="full KB"
            default_download="/tmp/scanoss_kb_full"
            ;;
        update)
            remote_path="$REMOTE_PATH_UPDATE"
            label="update"
            default_download="/tmp/scanoss_kb_update"
            ;;
        sqlite)
            remote_path="$REMOTE_PATH_SQLITE"
            label="sqlite KB"
            default_download="."
            ;;
        hfh)
            remote_path="$REMOTE_PATH_HFH"
            label="hfh KB"
            default_download="."
            ;;
        crypto_rulesets)
            remote_path="$REMOTE_PATH_CRYPTO_RULESETS"
            label="cryptography rulesets"
            default_download="."
            ;;
        crc64_full)
            remote_path="$REMOTE_PATH_CRC64_FULL"
            label="full KB (crc64)"
            ;;
        crc64_update)
            remote_path="$REMOTE_PATH_CRC64_UPDATE"
            label="update (crc64)"
            default_download="/tmp/scanoss_kb_crc64_update"
            ;;
        duckdb)
            remote_path="$REMOTE_PATH_DUCKDB"
            label="DuckDB KB"
            default_download="."
            ;;
    esac

    # Discover available versions. hfh is a flat directory of <version>.zip
    # files; other modes have versioned subdirectories. The ruleset versions
    # (v1.9.0, v1.10.0, ...) are listed in version order, not alphabetically.
    echo
    echo "Fetching available ${label} versions..."
    log "Fetching available ${label} versions from ${SFTP_HOST}:${remote_path}"

    local versions
    if [[ "$mode" == "hfh" ]]; then
        versions=$(list_remote_items "$remote_path" | grep '\.zip$' | sed 's/\.zip$//' | sort)
    elif [[ "$mode" == "crypto_rulesets" ]]; then
        versions=$(list_remote_dirs "$remote_path" | grep '^v[0-9]' | sort -V || true)
    else
        versions=$(list_remote_dirs "$remote_path")
    fi

    # The rulesets, the crc64 KB and the DuckDB files are not part of every
    # subscription: their folders are only there for the accounts that have them.
    if [[ -z "$versions" ]]; then
        case "$mode" in
            crypto_rulesets)
                die "The cryptography rulesets are not available for this account (no ${remote_path} on the server). Contact SCANOSS support to get access." ;;
            crc64_full|crc64_update|duckdb)
                die "The ${label} is not available for this account (no ${remote_path} on the server). Contact SCANOSS support to get access." ;;
        esac
    fi
    if [[ -z "$versions" ]]; then
        echo "No ${label} versions found on the server."
        log "No ${label} versions found on the server."
        return
    fi

    # Read LATEST.txt if available
    local latest=""
    latest=$(read_remote_file "${remote_path}/LATEST.txt" 2>/dev/null || true)
    latest=$(echo "$latest" | tr -d '[:space:]')

    # Display available versions
    echo
    echo "Available ${label} versions:"
    echo "-------------------"
    local i=1
    local version_list=()
    local latest_index=""
    while IFS= read -r ver; do
        ver=$(echo "$ver" | tr -d '[:space:]')
        [[ -z "$ver" ]] && continue
        version_list+=("$ver")
        if [[ "$ver" == "$latest" ]]; then
            printf "  %d) %s  (latest)\n" "$i" "$ver"
            latest_index="$i"
        else
            printf "  %d) %s\n" "$i" "$ver"
        fi
        ((i++))
    done <<< "$versions"
    echo "-------------------"

    if [[ ${#version_list[@]} -eq 0 ]]; then
        echo "No ${label} versions found."
        return
    fi

    # Resolve version: -V wins; otherwise default to latest interactively or under -y.
    local kb_version=""
    if [[ -n "$KB_VERSION" && "$KB_VERSION" != "latest" ]]; then
        # Validate that the requested version is one of the discovered ones.
        local v
        for v in "${version_list[@]}"; do
            if [[ "$v" == "$KB_VERSION" ]]; then
                kb_version="$v"
                break
            fi
        done
        [[ -n "$kb_version" ]] || die "Requested version '${KB_VERSION}' not found among available ${label} versions."
    elif [[ -n "$NON_INTERACTIVE" || "$KB_VERSION" == "latest" ]]; then
        if [[ -n "$latest_index" ]]; then
            kb_version="${version_list[$((latest_index - 1))]}"
        else
            kb_version="${version_list[$(( ${#version_list[@]} - 1 ))]}"
        fi
    else
        echo
        local default_sel="${latest_index:-${#version_list[@]}}"
        local selection
        while true; do
            read -p "Select a ${label} version to download [1-${#version_list[@]}] (default: ${default_sel}): " selection
            selection="${selection:-$default_sel}"
            if [[ "$selection" =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#version_list[@]} )); then
                break
            fi
            echo "Invalid selection. Please enter a number between 1 and ${#version_list[@]}."
        done
        kb_version="${version_list[$((selection - 1))]}"
    fi

    echo
    echo "Selected ${label}: $kb_version"
    log "Selected ${label} version: $kb_version"

    # Download location(s). hfh produces a single .zip file at $hfh_local_file;
    # other non-full modes produce a directory at $download_dir_path.
    local oss_dest="" rest_dest="" download_dir_path="" hfh_local_file="" disk_check_path=""
    if [[ "$mode" == "full" || "$mode" == "crc64_full" ]]; then
        local default_oss_dest="/var/lib/ldb/oss"
        local default_rest_dest="/tmp/scanoss_kb_full_${kb_version}"
        if [[ "$mode" == "crc64_full" ]]; then
            default_rest_dest="/tmp/scanoss_kb_crc64_full_${kb_version}"
        fi

        if [[ -n "$OSS_DEST" ]]; then
            oss_dest="$OSS_DEST"
        elif [[ -n "$NON_INTERACTIVE" ]]; then
            oss_dest="$default_oss_dest"
        else
            echo
            read -p "Destination for 'oss' folder [${default_oss_dest}]: " oss_input
            oss_dest="${oss_input:-$default_oss_dest}"
        fi

        if [[ -n "$REST_DEST" ]]; then
            rest_dest="$REST_DEST"
        elif [[ -n "$NON_INTERACTIVE" ]]; then
            rest_dest="$default_rest_dest"
        else
            read -p "Destination for remaining files/folders [${default_rest_dest}]: " rest_input
            rest_dest="${rest_input:-$default_rest_dest}"
        fi

        check_oss_dest "$mode" "$oss_dest"
        make_dir "$(dirname "$oss_dest")" "$rest_dest"
        disk_check_path="$(dirname "$oss_dest")"
    else
        local download_base
        if [[ -n "$DOWNLOAD_BASE" ]]; then
            download_base="$DOWNLOAD_BASE"
        elif [[ -n "$NON_INTERACTIVE" ]]; then
            download_base="$default_download"
        else
            echo
            read -p "Download directory [${default_download}]: " download_input
            download_base="${download_input:-$default_download}"
        fi
        if [[ "$mode" == "hfh" ]]; then
            hfh_local_file="${download_base}/${kb_version}.zip"
        else
            download_dir_path="${download_base}/${kb_version}"
        fi
        make_dir "$download_base"
        disk_check_path="$download_base"
    fi

    # Fetch metadata and check disk space. hfh has no metadata.json, so its
    # size comes from `ls -l` on the remote .zip file instead. A ruleset is a
    # few MB with no metadata.json: no disk space check.
    echo
    local remote_size=""
    if [[ "$mode" == "crypto_rulesets" ]]; then
        :
    elif [[ "$mode" == "hfh" ]]; then
        echo "Fetching ${label} file size..."
        remote_size=$(get_remote_file_size "${remote_path}/${kb_version}.zip" 2>/dev/null || true)
    else
        echo "Fetching ${label} metadata..."
        local metadata_content
        metadata_content=$(read_remote_file "${remote_path}/${kb_version}/metadata.json" 2>/dev/null || true)
        if [[ -n "$metadata_content" ]]; then
            remote_size=$(echo "$metadata_content" | grep -oE '"total_size_bytes":[[:space:]]*[0-9]+' | grep -oE '[0-9]+$')
        fi
    fi

    if [[ -n "$remote_size" && "$remote_size" -gt 0 ]]; then
        REMOTE_SIZE_BYTES="$remote_size"

        local local_free
        local_free=$(df -B1 "$(existing_dir "$disk_check_path")" | awk 'NR==2 {print $4}')
        local remote_hr
        remote_hr=$(numfmt --to=iec "$remote_size")
        local local_hr
        local_hr=$(numfmt --to=iec "$local_free")

        echo "${label^} size: ${remote_hr}"
        echo "Free space:  ${local_hr} (on $(df "$(existing_dir "$disk_check_path")" | awk 'NR==2 {print $1}'))"

        if (( local_free < remote_size )); then
            echo
            echo "WARNING: Not enough disk space. Need ${remote_hr} but only ${local_hr} available."
            if [[ "$mode" == "full" || "$mode" == "crc64_full" ]]; then
                echo "(Note: for full KB the 'oss' folder and the remaining files may end up on different"
                echo " filesystems. The check above is against ${disk_check_path}.)"
            fi
            log "Insufficient disk space for ${kb_version}: need ${remote_hr}, have ${local_hr}"
            if [[ -n "$NON_INTERACTIVE" ]]; then
                if [[ -n "$FORCE_DISK" ]]; then
                    echo "Continuing despite low disk space (-f)."
                else
                    die "Aborting download: low disk space. Re-run with -f to override."
                fi
            else
                while true; do
                    read -p "Continue download anyway? [y/N] " yn
                    yn="${yn:-n}"
                    case $yn in
                        [Yy]*) echo "Continuing despite low disk space."; break ;;
                        [Nn]*) echo "Aborting download."; return ;;
                        *)     echo "Please answer yes (y) or no (n)." ;;
                    esac
                done
            fi
        else
            echo "Disk space OK."
        fi
    else
        if [[ "$mode" == "hfh" ]]; then
            echo "WARN: could not determine remote file size, skipping disk space check."
        elif [[ "$mode" != "crypto_rulesets" ]]; then
            echo "WARN: metadata.json not found on server, skipping disk space check."
        fi
    fi

    # Prompt for thread count if using lftp (skipped under -y)
    if [[ "$DOWNLOAD_TOOL" == "lftp" && -z "$NON_INTERACTIVE" ]]; then
        read -p "lftp parallel threads [${LFTP_THREADS}]: " threads_input
        LFTP_THREADS="${threads_input:-$LFTP_THREADS}"
    fi

    # Final confirmation (skipped under -y)
    echo
    local prompt_dest
    if [[ "$mode" == "full" || "$mode" == "crc64_full" ]]; then
        prompt_dest="${oss_dest} + ${rest_dest}"
    elif [[ "$mode" == "hfh" ]]; then
        prompt_dest="${hfh_local_file}"
    else
        prompt_dest="${download_dir_path}"
    fi
    if [[ -z "$NON_INTERACTIVE" ]]; then
        while true; do
            read -p "Download ${label} ${kb_version} to ${prompt_dest}? [Y/n] " yn
            yn="${yn:-y}"
            case $yn in
                [Yy]*) break ;;
                [Nn]*) echo "Skipping download."; return ;;
                *)     echo "Please answer yes (y) or no (n)." ;;
            esac
        done
    fi

    log "Starting download of ${label} ${kb_version}"

    if [[ "$mode" == "full" || "$mode" == "crc64_full" ]]; then
        download_full_kb "${remote_path}/${kb_version}" "$oss_dest" "$rest_dest"
        [[ -n "$DRY_RUN" ]] && { dry_run_done; return; }
        echo
        echo "${label^} downloaded:"
        echo "  oss folder:  ${oss_dest}"
        echo "  other files: ${rest_dest}"
        log "${label^} ${kb_version} downloaded: oss=${oss_dest}, rest=${rest_dest}"
        echo
        echo "Finished downloading ${label}."
    elif [[ "$mode" == "hfh" ]]; then
        download_file "${remote_path}/${kb_version}.zip" "$hfh_local_file"
        [[ -n "$DRY_RUN" ]] && { dry_run_done; return; }
        echo
        echo "${label^} downloaded to ${hfh_local_file}"
        log "${label^} ${kb_version} downloaded to ${hfh_local_file}"
        echo
        echo "Finished downloading ${label}."
    else
        download_path "${remote_path}/${kb_version}" "$download_dir_path"
        if [[ -n "$DRY_RUN" ]]; then
            [[ "$mode" == "update" || "$mode" == "crc64_update" ]] && warn_update_target "$mode" "$label"
            dry_run_done
            return
        fi
        [[ "$mode" == "crypto_rulesets" ]] && verify_crypto_ruleset "$download_dir_path" "$kb_version"
        [[ "$mode" == "duckdb" ]] && verify_duckdb "$download_dir_path"
        echo
        echo "${label^} downloaded to ${download_dir_path}"
        log "${label^} downloaded to ${download_dir_path}"
        echo
        if [[ "$mode" == "update" || "$mode" == "crc64_update" ]]; then
            warn_update_target "$mode" "$label"
            echo "Finished downloading ${label}."
            echo "Please run the ldb-import.sh script provided inside the update folder to import into the KB:"
            echo "  ${download_dir_path}/ldb-import.sh"
        else
            echo "Finished downloading ${label}."
        fi
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

parse_args "$@"
init_timeouts

# Make sure any background progress poller or watched download dies with the
# script. INT/TERM exit explicitly so the EXIT trap runs. "|| true": in a trap,
# a bare return (as in stop_progress) returns the script's exit status, and a
# non-zero status would end the trap under set -e before stop_watched runs.
trap 'stop_progress || true; stop_watched' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "SCANOSS Knowledge Base Download${DRY_RUN:+ (DRY RUN: nothing is downloaded)}"
echo "================================"
log "Starting knowledge base download script..."

init_download_tool
[[ "$DOWNLOAD_TOOL" == "sftp" ]] && check_sshpass
prompt_missing_mode
check_oss_dest_early
init_compression_settings
prompt_missing_connection
check_connection

if [[ "$MODE" == "test" ]]; then
    kb_download_test
else
    kb_download "$MODE"
fi
