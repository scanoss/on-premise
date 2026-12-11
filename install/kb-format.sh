#!/bin/bash
# kb-format.sh — KB format selection (md5 or crc64). Sourced by config.sh and
# kb-download.sh.
#
# The two formats differ in the hash used for LDB table keys: md5 tables use
# 16-byte keys, crc64 tables 8-byte keys (first field of every <table>.cfg).
# crc64 binaries can read an md5 KB, but md5 binaries cannot read a crc64 KB,
# and the two formats must never be mixed in the same KB folder.

KB_FORMATS=(md5 crc64)
KB_FORMAT_DEFAULT="md5"
KB_DEFAULT_DIR="/var/lib/ldb/oss"   # installed KB, used to detect its format

# Set by set_kb_format.
KB_FORMAT=""
KB_KEY_LEN=""
KB_REMOTE_FULL=""          # full KB versions on SFTP
KB_REMOTE_UPDATE=""        # KB update versions on SFTP
KB_MODE_FULL=""            # kb-download.sh mode for the full KB
KB_MODE_UPDATE=""          # kb-download.sh mode for a KB update
BINARIES_REMOTE_BASE=""    # engine, ldb and API on SFTP
API_REMOTE_NAME=""         # API folder name under BINARIES_REMOTE_BASE
API_EXCLUDE=""             # regex of API files that are not downloaded
WITH_ENCODER=""            # 1 when scanoss-encoder is part of the install
BINARY_VERSION_SUFFIX=""   # suffix of the engine and ldb release versions

function set_kb_format {
  case "$1" in
    md5)
      KB_KEY_LEN=16
      KB_REMOTE_FULL="kb/full"
      KB_REMOTE_UPDATE="kb/update"
      KB_MODE_FULL="full"
      KB_MODE_UPDATE="update"
      BINARIES_REMOTE_BASE="/binaries"
      API_REMOTE_NAME="api"
      API_EXCLUDE=""
      WITH_ENCODER=1
      BINARY_VERSION_SUFFIX=""
      ;;
    crc64)
      KB_KEY_LEN=8
      KB_REMOTE_FULL="kb/crc64/full"
      KB_REMOTE_UPDATE="kb/crc64/update"
      KB_MODE_FULL="crc64_full"
      KB_MODE_UPDATE="crc64_update"
      BINARIES_REMOTE_BASE="/binaries/crc64"
      API_REMOTE_NAME="scanoss.api"
      # The installer uses the on-prem bundle: skip the bare -tags ldb binary.
      API_EXCLUDE='^scanoss-services-api(-linux-checksums\.txt)?$'
      WITH_ENCODER=""
      BINARY_VERSION_SUFFIX="-crc64"
      ;;
    *)
      echo "Error: invalid KB format '$1'. Valid: ${KB_FORMATS[*]}" >&2
      return 1
      ;;
  esac
  KB_FORMAT="$1"
}

# Prints the key length of the LDB KB in folder $1 (e.g. /var/lib/ldb/oss):
# the first field of every <table>.cfg. Only 16 (md5) and 8 (crc64) count:
# other lengths, such as the 4-byte keys of wfp.cfg, are the same in both
# formats. Prints "mixed" when tables disagree and nothing when the folder
# holds no md5/crc64 tables.
function kb_key_len {
  local dir="$1" f lens
  lens=$(for f in "$dir"/*.cfg; do
           [[ -f "$f" ]] && head -n1 "$f" | cut -d, -f1 | tr -d '[:space:]' && echo
         done 2>/dev/null | grep -xE '8|16' | sort -u)
  if [[ $(grep -c . <<< "$lens") -gt 1 ]]; then echo "mixed"; else echo "$lens"; fi
}

# Prints the format of the KB in folder $1: md5, crc64, mixed, or nothing.
function kb_format_of {
  case "$(kb_key_len "$1")" in
    16) echo "md5" ;;
    8) echo "crc64" ;;
    "") ;;
    *) echo "mixed" ;;
  esac
}

# Default format: the one of the installed KB, md5 when there is none.
function default_kb_format {
  local found
  found=$(kb_format_of "$KB_DEFAULT_DIR")
  [[ "$found" == "md5" || "$found" == "crc64" ]] && echo "$found" || echo "$KB_FORMAT_DEFAULT"
}

# Asks for the KB format, offering $1 as the default. Prints the answer.
function prompt_kb_format {
  local def="$1" ans
  while true; do
    read -rp "KB format (${KB_FORMATS[*]}) [$def]: " ans
    ans="${ans:-$def}"
    [[ " ${KB_FORMATS[*]} " == *" $ans "* ]] && { echo "$ans"; return 0; }
    echo "Invalid format. Valid: ${KB_FORMATS[*]}" >&2
  done
}

# Fails when folder $1 already holds an LDB KB whose key length is not $2.
function check_kb_format {
  local dir="$1" expected="$2" found
  found=$(kb_key_len "$dir")
  [[ -z "$found" || "$found" == "$expected" ]] && return 0
  echo "Error: $dir holds a KB with key_len=$found (16=md5, 8=crc64); expected key_len=$expected." >&2
  echo "       md5 and crc64 tables must not be mixed: move or remove that KB first." >&2
  return 1
}

# The path itself or its closest existing parent: df on a destination that a
# dry run did not create.
function existing_dir {
  local d="$1"
  while [[ ! -d "$d" && "$d" != "/" && "$d" != "." ]]; do d=$(dirname "$d"); done
  echo "$d"
}
