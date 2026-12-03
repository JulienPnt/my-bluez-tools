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

readonly DEFAULT_CHECK=1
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
  if ! check_ccache_exists; then
    err "ccache is not installed"
    return 1
  elif ! check_mold_exists; then
    err "mold is not installed"
    return 2
  elif ! check_bear_exists; then
    err "bear is not installed"
    return 3
  elif ! check_bear_is_upper_3_version; then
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
  -nc, --no-check               Compile without runing unit tests
                                Default: ${DEFAULT_CHECK}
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
CHECK=${DEFAULT_CHECK}
BLUEZ_DIR="${DEFAULT_BLUEZ_DIR}"
HELP=0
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
    -nc | --no-check)
      CHECK=0
      shift
      ;;
    -h | --help)
      usage
      HELP=1
      return 0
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
  # 2 means "handled, exit success" (e.g. --help was printed).
  if ! parse_args "${@}"; then
    return 1
  elif [[ ${HELP} -eq 1 ]]; then
    return 0
  fi

  local -r N_PROC="$(nproc)"
  local -r LDFLAGS_OPTS="-fuse-ld=mold"
  local -r CC_OPTS="ccache gcc"

  if ! check_tools; then
    return 2
  fi
  info "Tools checking is OK"

  if [[ ! -d "${BLUEZ_DIR}" ]]; then
    err "BlueZ folder does not exist: ${BLUEZ_DIR}"
    return 3
  fi

  if ! check_ell "${BLUEZ_DIR}"; then
    return 4
  fi

  if [[ -f "${BLUEZ_DIR}" ]]; then
    err "Cannot enter BlueZ folder: ${BLUEZ_DIR}"
    return 5
  fi

  export CC="${CC_OPTS}"
  export LDFLAGS="${LDFLAGS_OPTS}"

  info "Launch compilation with CC=${CC} and LDFLAGS=${LDFLAGS}"
  info "Configure is running: tail -f ${LOGS_CONFIGURE} to check logs"
  if ! (cd "${BLUEZ_DIR}" && ./bootstrap-configure &>"${LOGS_CONFIGURE}"); then
    err "Bootstrap-configure failed"
    return 6
  fi

  info "Compilation is running: tail -f ${LOGS_MAKE} to check logs"
  if ! (cd "${BLUEZ_DIR}" && bear -- make -j"${N_PROC}" &>"${LOGS_MAKE}"); then
    err "Compilation failed"
    return 7
  fi

  if [[ ${CHECK} -eq 0 ]]; then
    return 0
  fi

  # `make check` command fails in parrallel task
  # namely `make check -j8` -> systematically fails
  info "Unit test is running"
  if ! (cd "${BLUEZ_DIR}" && make check &>>"${LOGS_MAKE}"); then
    err "Unit tests failed"
    return 9
  fi
  info "Unit test passed"
  return 0
}

# Save the current CC/LDFLAGS so we can restore the caller's environment on
# exit, then override them to route through ccache + mold.
readonly CC_BACKEND="${CC}"
readonly LDFLAGS_BACKEND="${LDFLAGS}"
main "${@}"
readonly STATUS=${?}

if [[ ${STATUS} -eq 0 ]]; then
  info "BlueZ compiled successfully in ${BLUEZ_DIR}"
else
  err "BlueZ compilation failed in ${BLUEZ_DIR}"
fi
export CC="${CC_BACKEND}"
export LDFLAGS="${LDFLAGS_BACKEND}"
exit ${STATUS}
