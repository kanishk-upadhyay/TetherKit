#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_DIR="${DIST_DIR}/TetherKit Bar.app"
DAEMON_DIST="${DIST_DIR}/tetherkit-daemon"
if [[ -n "${TETHERKIT_ROOT:-}" ]]; then
  TK_ROOT="${TETHERKIT_ROOT}"
elif [[ -f "${ROOT_DIR}/../include/tetherkit/capi/tetherkit_c.h" ]]; then
  TK_ROOT="${ROOT_DIR}/.."
else
  TK_ROOT="${ROOT_DIR}/../TetherKit"
fi
TK_LIB_DIR="${TK_ROOT}/build/lib"
LIBUSB_SRC="${LIBUSB_DYLIB:-/opt/homebrew/opt/libusb/lib/libusb-1.0.0.dylib}"
if [[ ! -f "${LIBUSB_SRC}" && -f "/usr/local/opt/libusb/lib/libusb-1.0.0.dylib" ]]; then
  LIBUSB_SRC="/usr/local/opt/libusb/lib/libusb-1.0.0.dylib"
fi

export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/tkbar-swiftpm-cache}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/tkbar-clang-cache}"

echo "==> Building release binaries (tetherkit-daemon + TetherKitBar)"
swift build --package-path "${ROOT_DIR}" -c release --disable-sandbox

BIN_DIR="$(swift build --package-path "${ROOT_DIR}" -c release --disable-sandbox --show-bin-path)"

echo "==> Assembling ${APP_DIR}"
rm -rf "${APP_DIR}" "${DAEMON_DIST}" "${DIST_DIR}"/libtetherkit*.dylib "${DIST_DIR}"/libusb-*.dylib
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources" "${DIST_DIR}"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"
cp "${BIN_DIR}/TetherKitBar" "${APP_DIR}/Contents/MacOS/TetherKitBar"
chmod 755 "${APP_DIR}/Contents/MacOS/TetherKitBar"

echo "==> Bundling daemon + libtetherkit + libusb"
cp "${BIN_DIR}/tetherkit-daemon" "${DAEMON_DIST}"
chmod 755 "${DAEMON_DIST}"
cp -a "${TK_LIB_DIR}"/libtetherkit*.dylib "${DIST_DIR}/"
cp -L "${LIBUSB_SRC}" "${DIST_DIR}/libusb-1.0.0.dylib"
chmod 644 "${DIST_DIR}/libusb-1.0.0.dylib"
chmod 644 "${DIST_DIR}/libtetherkit.0.1.6.dylib"

echo "==> Rewriting rpaths (before signing)"
install_name_tool -id "@rpath/libusb-1.0.0.dylib" "${DIST_DIR}/libusb-1.0.0.dylib"
install_name_tool -change "${LIBUSB_SRC}" "@rpath/libusb-1.0.0.dylib" "${DIST_DIR}/libtetherkit.0.1.6.dylib"
install_name_tool -delete_rpath "${TK_LIB_DIR}" "${DAEMON_DIST}" 2>/dev/null || true
install_name_tool -add_rpath "@loader_path" "${DAEMON_DIST}" 2>/dev/null || true

echo "==> Ad-hoc signing all artifacts"
codesign --force --sign - "${DIST_DIR}/libusb-1.0.0.dylib" >/dev/null
codesign --force --sign - "${DIST_DIR}/libtetherkit.0.1.6.dylib" >/dev/null
codesign --force --sign - "${DAEMON_DIST}" >/dev/null
codesign --force --sign - "${APP_DIR}" >/dev/null

echo "==> Self-check (no Homebrew or build-dir deps)"
if otool -L "${DAEMON_DIST}" "${DIST_DIR}/libtetherkit.0.1.6.dylib" | grep '^[[:space:]]' | grep -E "/opt/homebrew|/usr/local/opt|${TK_LIB_DIR}" >/dev/null; then
  echo "Error: found unexpected absolute library dependency:" >&2
  otool -L "${DAEMON_DIST}" "${DIST_DIR}/libtetherkit.0.1.6.dylib" >&2
  exit 1
fi
echo "  ✓ Clean @rpath / @loader_path dependencies"

echo "Build complete:"
echo "  App:    ${APP_DIR}"
echo "  Daemon: ${DAEMON_DIST} (+ libtetherkit.0.1.6.dylib, libusb-1.0.0.dylib)"
