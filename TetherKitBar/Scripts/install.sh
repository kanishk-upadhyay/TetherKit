#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
DAEMON_LABEL="com.tetherkit.daemon"
LIBEXEC_DIR="/usr/local/libexec"
DAEMON_DEST="${LIBEXEC_DIR}/tetherkit-daemon"
PLIST_PATH="/Library/LaunchDaemons/${DAEMON_LABEL}.plist"
SOCK_PATH="/var/run/tetherkit.sock"
LOG_PATH="/var/log/tetherkit.log"
CTL_DEST="/usr/local/bin/tetherkit-ctl"
APP_DEST="/Applications/TetherKit Bar.app"

if [[ "${1:-}" != "--_as-root" ]]; then
  OWNER_UID="${SUDO_UID:-$(id -u)}"
  if [[ "${OWNER_UID}" -eq 0 ]]; then
    echo "Error: run install.sh from your normal user account (not a root shell)." >&2
    exit 1
  fi

  if [[ ! -d "${DIST_DIR}/TetherKit Bar.app" || ! -x "${DIST_DIR}/tetherkit-daemon" || ! -f "${DIST_DIR}/libtetherkit.0.1.6.dylib" ]]; then
    "${ROOT_DIR}/Scripts/build.sh"
  fi

  echo "Installing TetherKit Bar + native libtetherkit daemon (one Touch ID/password prompt)..."
  exec sudo "$0" --_as-root "${OWNER_UID}"
fi

OWNER_UID="$2"

# Stop & bootout previous daemon cleanly before replacing binaries/dylibs
if [[ -S "${SOCK_PATH}" ]]; then
  printf 'stop\n' | /usr/bin/nc -U -w 5 "${SOCK_PATH}" >/dev/null 2>&1 || true
fi
launchctl bootout "system/${DAEMON_LABEL}" 2>/dev/null || true

install -d -o root -g wheel -m 755 "${LIBEXEC_DIR}" /usr/local/bin /var/log /Library/LaunchDaemons

# Remove old TetherKit daemon dylibs before copying with symlinks preserved (`cp -a`)
rm -f "${LIBEXEC_DIR}"/libtetherkit*.dylib "${LIBEXEC_DIR}"/libusb-*.dylib
install -o root -g wheel -m 755 "${DIST_DIR}/tetherkit-daemon" "${DAEMON_DEST}"
cp -a "${DIST_DIR}"/libtetherkit*.dylib "${LIBEXEC_DIR}/"
cp -a "${DIST_DIR}/libusb-1.0.0.dylib" "${LIBEXEC_DIR}/"
chown root:wheel "${LIBEXEC_DIR}"/libtetherkit*.dylib "${LIBEXEC_DIR}/libusb-1.0.0.dylib"
for dylib in "${LIBEXEC_DIR}"/libtetherkit*.dylib "${LIBEXEC_DIR}/libusb-1.0.0.dylib"; do
  if [[ -f "${dylib}" && ! -L "${dylib}" ]]; then
    chmod 444 "${dylib}"
  fi
done

install -o root -g wheel -m 755 "${ROOT_DIR}/Scripts/tetherkit-ctl" "${CTL_DEST}"

# Decimal 384 == octal 0600 (socket owned strictly by invoking user)
TMP_PLIST="$(mktemp /tmp/tetherkit-daemon.plist.XXXXXX)"
trap 'rm -f "${TMP_PLIST}"' EXIT
cat > "${TMP_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${DAEMON_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DAEMON_DEST}</string>
    </array>
    <key>Sockets</key>
    <dict>
        <key>TetherKitSocket</key>
        <dict>
            <key>SockType</key>
            <string>stream</string>
            <key>SockPassive</key>
            <true/>
            <key>SockPathName</key>
            <string>${SOCK_PATH}</string>
            <key>SockPathOwner</key>
            <integer>${OWNER_UID}</integer>
            <key>SockPathMode</key>
            <integer>384</integer>
        </dict>
    </dict>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF

install -o root -g wheel -m 644 "${TMP_PLIST}" "${PLIST_PATH}"
touch "${LOG_PATH}"
chown root:wheel "${LOG_PATH}"
chmod 644 "${LOG_PATH}"

attempts=0
until launchctl bootstrap system "${PLIST_PATH}" 2>/dev/null; do
  attempts=$((attempts + 1))
  if (( attempts >= 20 )); then
    launchctl bootstrap system "${PLIST_PATH}"
    break
  fi
  sleep 0.1
done

pkill -x "TetherKitBar" 2>/dev/null || true
rm -rf "${APP_DEST}"
cp -R "${DIST_DIR}/TetherKit Bar.app" "${APP_DEST}"
chown -R "${OWNER_UID}:staff" "${APP_DEST}"

echo "✓ Installed V2:"
echo "  Daemon: ${DAEMON_DEST} (+ bundled libtetherkit & libusb, socket ${SOCK_PATH} mode 0600 uid ${OWNER_UID})"
echo "  CLI:    ${CTL_DEST}"
echo "  App:    ${APP_DEST}"
echo ""
echo "Launch with: open \"${APP_DEST}\""
