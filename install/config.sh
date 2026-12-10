#!/bin/bash
# config.sh — SCANOSS On-Premise Installation Configuration

# Application
APP_NAME="scanoss"
APP_DIR="/opt/$APP_NAME"
LOG_FILE="/var/log/$APP_NAME-install.log"
RUNTIME_USER="scanoss"

# Knowledge base
LDB_LOCATION="/var/lib/ldb"
# Free space (GB) that must remain on the KB filesystem after scanoss-update.sh
# deploys a full KB. The deployment is refused if it would leave less.
KB_MIN_FREE_GB=50

# KB format (md5 or crc64): selected at run time (-F, prompt, or the format of
# the installed KB; md5 by default). set_kb_format sets the SFTP paths of the
# binaries and the KB for the selected format.
source "$(dirname "${BASH_SOURCE[0]}")/kb-format.sh"

# SFTP defaults
SFTP_HOST="sftp.scanoss.com"
SFTP_PORT="49322"
SFTP_USER=""
SFTP_PASSWORD=""

# Decoration services are format independent: /binaries/<service>.
SERVICES_REMOTE_BASE="/binaries"

# Versions — "latest" follows the symlink on SFTP, or specify e.g. "5.4.25".
# With the crc64 format, engine and ldb versions get the "-crc64" suffix when
# missing (e.g. 5.4.25 -> 5.4.25-crc64). The encoder is only used by md5.
ENGINE_VERSION="latest"
LDB_VERSION="latest"
API_VERSION="latest"
ENCODER_VERSION="latest"

# System (auto-detected)
OS=""

# Logging
function log {
  local MESSAGE="$1"
  echo "$(date +'%Y-%m-%d %H:%M:%S') - $MESSAGE" | tee -a "$LOG_FILE"
}

# Dry run (-n): every step runs (checks, SFTP connection and listings), but
# nothing is downloaded, installed or changed on the system; each skipped
# action is printed instead. Does not need root: without it the log goes to
# $HOME.
DRY_RUN=""
function enable_dry_run {
  DRY_RUN=1
  [[ "$(id -u)" == "0" ]] || LOG_FILE="${HOME}/$APP_NAME-install-dry-run.log"
}
function dry_note {
  echo "[dry-run] $*"
}
