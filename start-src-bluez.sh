#!/usr/bin/env bash
#
# start-src-bluez.sh
#
# Start a locally-built bluetoothd from a BlueZ source tree, using its own
# configuration instead of the system one.
#
# Usage: see usage() or run with --help.

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------

# ANSI colors for the log helpers.
readonly RST="\033[0m"
readonly BLUE="\033[34m"
readonly RED="\033[31m"

_log() {
  local -r level="${1}"
  shift
  local -r msg="${@}"
  echo -e "$(date) [${level}]: ${msg}" >&2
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
# Defaults
# ----------------------------------------------------------------------------

# Resolve the invoking user's home, even when running under sudo (where
# ${HOME} may point to /root instead of the real user's home).
resolve_user_home() {
  if [[ -n ${SUDO_USER} ]]; then
    getent passwd "${SUDO_USER}" | cut -d: -f6
  else
    echo "${HOME}"
  fi
}

# BlueZ source tree. Overridable with --folder.
readonly DEFAULT_BLUEZ_SRC_DIR="$(resolve_user_home)/bluez"
# D-Bus system policy directory where bluetooth.conf is installed.
# Overridable with --conf-dir.
readonly DEFAULT_BLUEZ_CONF_DIR="/etc/dbus-1/system.d"

# ----------------------------------------------------------------------------
# Checks
# ----------------------------------------------------------------------------

check_sudo_user() {
  if [[ ${EUID} -ne 0 ]]; then
    err "This script must be run as root (use sudo)."
    return 1
  fi
  return 0
}

# Make sure the files we depend on exist before touching anything.
check_bluez_src() {
  local -r bluetoothd="${BLUEZ_SRC_DIR}/src/bluetoothd"
  local -r main_conf="${BLUEZ_SRC_DIR}/src/main.conf"
  local -r bluetooth_conf="${BLUEZ_SRC_DIR}/src/bluetooth.conf"

  if [[ ! -x ${bluetoothd} ]]; then
    err "bluetoothd not found or not executable: ${bluetoothd}"
    return 1
  fi
  if [[ ! -f ${main_conf} ]]; then
    err "main.conf not found: ${main_conf}"
    return 1
  fi
  if [[ ! -f ${bluetooth_conf} ]]; then
    err "bluetooth.conf not found: ${bluetooth_conf}"
    return 1
  fi
  return 0
}

# ----------------------------------------------------------------------------
# Actions
# ----------------------------------------------------------------------------

set_src_bluez_conf() {
  cp "${BLUEZ_SRC_DIR}/src/bluetooth.conf" "${BLUEZ_CONF_DIR}/."
}

stop_bluetoothd() {
  systemctl stop bluetooth
}

start_bluez_from_src() {
  "${BLUEZ_SRC_DIR}/src/bluetoothd" -n -d -f "${BLUEZ_SRC_DIR}/src/main.conf"
}

# ----------------------------------------------------------------------------
# CLI
# ----------------------------------------------------------------------------

usage() {
  cat <<EOF
$(basename "${0}") [OPTIONS]

Start a locally-built bluetoothd from a BlueZ source tree, using its own
configuration instead of the system one.

Options:
  -f, --folder <BLUEZ_SRC_DIR>      Path to the BlueZ source tree.
                                    Default: ${DEFAULT_BLUEZ_SRC_DIR}
  -c, --conf-dir <BLUEZ_CONF_DIR>   Directory where bluetooth.conf (the D-Bus
                                    system policy) is installed.
                                    Default: ${DEFAULT_BLUEZ_CONF_DIR}
  -h, --help                        Show this help and exit.

What the script does:
  - copies src/bluetooth.conf into the D-Bus system policy directory
  - stops the system bluetooth service
  - runs the locally-built src/bluetoothd with src/main.conf

Must be run as root (use sudo).
EOF
}

# Parses command line arguments into the global BLUEZ_SRC_DIR / BLUEZ_CONF_DIR.
# Returns 0 to continue, 1 to stop with an error, 2 to stop successfully
# (e.g. after printing --help).
BLUEZ_SRC_DIR="${DEFAULT_BLUEZ_SRC_DIR}"
BLUEZ_CONF_DIR="${DEFAULT_BLUEZ_CONF_DIR}"
parse_args() {
  while [[ ${#} -gt 0 ]]; do
    case "${1}" in
      -f | --folder)
        if [[ -z "${2}" ]]; then
          err "Option ${1} requires an argument"
          return 1
        fi
        BLUEZ_SRC_DIR="${2}"
        shift 2
        ;;
      -c | --conf-dir)
        if [[ -z "${2}" ]]; then
          err "Option ${1} requires an argument"
          return 1
        fi
        BLUEZ_CONF_DIR="${2}"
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

  check_sudo_user || return 1
  check_bluez_src || return 1

  set_src_bluez_conf || { err "Failed to copy bluetooth.conf..."; return 1; }
  stop_bluetoothd || { err "Failed to stop bluetoothd..."; return 1; }

  start_bluez_from_src
}

main "${@}"
exit ${?}
