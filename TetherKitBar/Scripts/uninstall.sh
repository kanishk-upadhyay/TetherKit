#!/usr/bin/env bash
set -euo pipefail

DAEMON_LABEL="com.tetherkit.daemon"
LIBEXEC_DIR="/usr/local/libexec"
PLIST_PATH="/Library/LaunchDaemons/${DAEMON_LABEL}.plist"
SOCK_PATH="/var/run/tetherkit.sock"
CTL_DEST="/usr/local/bin/tetherkit-ctl"
APP_DEST="/Applications/TetherKit Bar.app"

if [[ "${EUID}" -ne 0 ]]; then
  exec sudo "$0" "$@"
fi

if [[ -S "${SOCK_PATH}" ]]; then
  printf 'stop\n' | /usr/bin/nc -U -w 5 "${SOCK_PATH}" >/dev/null 2>&1 || true
fi
launchctl bootout "system/${DAEMON_LABEL}" 2>/dev/null || true
pkill -x "TetherKitBar" 2>/dev/null || true
rm -f "${PLIST_PATH}" "${LIBEXEC_DIR}/tetherkit-daemon" "${LIBEXEC_DIR}"/libtetherkit*.dylib "${LIBEXEC_DIR}"/libusb-*.dylib "${SOCK_PATH}" "${CTL_DEST}"
rm -rf "${APP_DEST}"

echo "✓ Uninstalled TetherKit Bar and com.tetherkit.daemon."
echo "  Log preserved at /var/log/tetherkit.log (delete manually if desired)."
