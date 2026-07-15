#!/usr/bin/env bash
#
# compile-bluez.sh
#
# Compile BlueZ as fast as possible on a development machine.
#
# Speed / quality helpers used when available:
#   - ccache : compiler cache, avoids recompiling unchanged translation units.
#   - mold   : modern, very fast linker (replaces the default linker via LDFLAGS).
#   - bear   : records a compile_commands.json so LSP servers (clangd, ...)
#              can offer completion / diagnostics on the BlueZ sources.
#
# The script refuses to run unless ccache, mold and bear are installed, and
# bear is at least version 3 (see MIN_BEAR_TOP_VERSION below for why).
#
# Usage: see usage() or run with --help.

set -o pipefail

# ----------------------------------------------------------------------------
# System helpers
# ----------------------------------------------------------------------------

# Boolean-like sentinels returned by the check_* helpers.
readonly TRUE="TRUE"
readonly FALSE="FALSE"

# ANSI colors for the log helpers.
readonly RST="\033[0m"
readonly BLUE="\033[34m"
readonly RED="\033[31m"

# Minimum bear major version. Below 3, bear intercepts compiler calls in a way
# that does not cope with the ccache wrapper, so the generated command line
# database (compile_commands.json) may be wrong or incomplete.
readonly MIN_BEAR_TOP_VERSION=3

# Default BlueZ source directory. Overridable with --folder.
readonly DEFAULT_BLUEZ_DIR="${HOME}/bluez"

# Log files. The timestamp uses a filesystem-safe format (no spaces/colons).
readonly LOG_TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
readonly SYSTEM_LOGS_PRE_FILENAME="/tmp/compile-bluez-${LOG_TIMESTAMP}"
readonly LOGS_CONFIGURE="${SYSTEM_LOGS_PRE_FILENAME}-configure.log"
readonly LOGS_MAKE="${SYSTEM_LOGS_PRE_FILENAME}-make.log"

_log() {
  local -r level="${1}"
  shift
  local -r msg="${@}"
  echo -e "$(date) [${level}]: ${msg}"
}

info() {
  _log "${BLUE}INF${RST}" "${@}"
}

err() {
  _log "${RED}ERR${RST}" "${@}"
}

dbg() {
  _log "DBG" "${@}"
}

# ----------------------------------------------------------------------------
# Tool detection
# ----------------------------------------------------------------------------

# Echoes TRUE if the given command is on the PATH, FALSE otherwise.
check_cmd_exists() {
  local -r cmd="${1}"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "${FALSE}"
  else
    echo "${TRUE}"
  fi
  return 0
}

check_ccache_exists() {
  if [[ $(check_cmd_exists "ccache") == "${FALSE}" ]]; then
    return 1
  fi
  return 0
}

check_bear_exists() {
  if [[ $(check_cmd_exists "bear") == "${FALSE}" ]]; then
    return 1
  fi
  return 0
}

check_mold_exists() {
  if [[ $(check_cmd_exists "mold") == "${FALSE}" ]]; then
    return 1
  fi
  return 0
}

# Extracts the major version of bear, e.g. "bear 3.1.3" -> "3".
extract_bear_top_version() {
  echo "$(bear -V | cut -d' ' -f2 | cut -d'.' -f1)"
}

# Returns 0 if bear's major version is >= MIN_BEAR_TOP_VERSION, 1 otherwise.
check_bear_is_upper_3_version() {
  local -r top_version=$(extract_bear_top_version)
  if [[ ${top_version} -lt ${MIN_BEAR_TOP_VERSION} ]]; then
    return 1
  fi
  return 0
}

# Verifies every required tool is present and usable. Returns a distinct
# non-zero code per missing/unsuitable tool so the caller can tell them apart.
check_tools() {
  check_ccache_exists
  if [[ ${?} -ne 0 ]]; then
    err "ccache is not installed"
    return 1
  fi
  check_mold_exists
  if [[ ${?} -ne 0 ]]; then
    err "mold is not installed"
    return 2
  fi
  check_bear_exists
  if [[ ${?} -ne 0 ]]; then
    err "bear is not installed"
    return 3
  fi
  check_bear_is_upper_3_version
  if [[ ${?} -ne 0 ]]; then
    err "bear version is lower than ${MIN_BEAR_TOP_VERSION}.0.0 version"
    return 4
  fi
  return 0
}

# BlueZ's bootstrap-configure expects the ell library sources as a sibling of
# the BlueZ tree (../ell), so it can build against them. Given the BlueZ
# directory, checks that such a sibling "ell" directory exists.
# Returns 0 if found, 1 otherwise.
check_ell() {
  local -r bluez_dir="${1}"
  local -r ell_dir="$(dirname "${bluez_dir}")/ell"
  if [[ ! -d "${ell_dir}" ]]; then
    err "ell not found: expected a sibling directory at ${ell_dir}"
    return 1
  fi
  info "ell found at ${ell_dir}"
  return 0
}

# ----------------------------------------------------------------------------
# CLI
# ----------------------------------------------------------------------------

usage() {
  cat <<EOF
$(basename "${0}") [OPTIONS]

Compile BlueZ as fast as possible using ccache, mold and bear.

Options:
  -f, --folder <BLUEZ_FOLDER>   Path to the BlueZ source tree.
                                Default: ${DEFAULT_BLUEZ_DIR}
  -h, --help                    Show this help and exit.

What the script does:
  - speeds up compilation with a compiler cache (ccache)
  - links with a last generation linker (mold)
  - generates LSP files, i.e. compile_commands.json (bear)
  - checks that ell is placed in the same parent folder as BlueZ

Preconditions (checked at startup):
  - ccache, mold and bear must be installed
  - bear must be version ${MIN_BEAR_TOP_VERSION} or higher

Logs:
  - configure -> ${SYSTEM_LOGS_PRE_FILENAME}-configure.log
  - make      -> ${SYSTEM_LOGS_PRE_FILENAME}-make.log
EOF
}

# Parses command line arguments into the global BLUEZ_DIR.
# Returns 0 to continue, 1 to stop with an error, 2 to stop successfully
# (e.g. after printing --help).
BLUEZ_DIR="${DEFAULT_BLUEZ_DIR}"
parse_args() {
  while [[ ${#} -gt 0 ]]; do
    case "${1}" in
      -f | --folder)
        if [[ -z "${2}" ]]; then
          err "Option ${1} requires an argument"
          return 1
        fi
        BLUEZ_DIR="${2}"
        shift 2
        ;;
      -h | --help)
        usage
        return 2
        ;;
      *)
        err "Unknown option: ${1}"
        usage
        return 1
        ;;
    esac
  done
  return 0
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------

main() {
  parse_args "${@}"
  local -r parse_rc=${?}
  # 2 means "handled, exit success" (e.g. --help was printed).
  if [[ ${parse_rc} -eq 2 ]]; then
    return 0
  fi
  if [[ ${parse_rc} -ne 0 ]]; then
    return 1
  fi

  local -r N_PROC="$(nproc)"
  local -r LDFLAGS_OPTS="-fuse-ld=mold"
  local -r CC_OPTS="ccache gcc"

  check_tools
  if [[ ${?} -ne 0 ]]; then
    return 1
  fi
  info "Tools checking is OK"

  if [[ ! -d "${BLUEZ_DIR}" ]]; then
    err "BlueZ folder does not exist: ${BLUEZ_DIR}"
    return 2
  fi

  check_ell "${BLUEZ_DIR}"
  if [[ ${?} -ne 0 ]]; then
    return 2
  fi

  cd "${BLUEZ_DIR}" || {
    err "Cannot enter BlueZ folder: ${BLUEZ_DIR}"
    return 2
  }

  # Save the current CC/LDFLAGS so we can restore the caller's environment on
  # exit, then override them to route through ccache + mold.
  local -r cc_backend="${CC}"
  local -r ldflags_backend="${LDFLAGS}"
  export CC="${CC_OPTS}"
  export LDFLAGS="${LDFLAGS_OPTS}"

  info "Launch compilation with CC=${CC} and LDFLAGS=${LDFLAGS}"
  info "Configure is running: tail -f ${LOGS_CONFIGURE} to check logs"
  ./bootstrap-configure &>"${LOGS_CONFIGURE}"
  if [[ ${?} -ne 0 ]]; then
    err "Bootstrap-configure failed"
    export CC="${cc_backend}"
    export LDFLAGS="${ldflags_backend}"
    return 3
  fi

  info "Make is running: tail -f ${LOGS_MAKE} to check logs"
  bear -- make -j"${N_PROC}" &>"${LOGS_MAKE}"
  if [[ ${?} -ne 0 ]]; then
    err "Make failed"
    export CC="${cc_backend}"
    export LDFLAGS="${ldflags_backend}"
    return 4
  fi

  # Restore the caller's environment.
  export CC="${cc_backend}"
  export LDFLAGS="${ldflags_backend}"

  info "BlueZ compiled successfully in ${BLUEZ_DIR}"
  return 0
}

main "${@}"
exit ${?}
