# TetherKit Bar

A lean, native macOS menu-bar app (`NSStatusItem` + `NSMenu`, zero XPC) paired with a socket-activated Swift root daemon (`tetherkit-daemon`) that links directly against **`libtetherkit`** (from [TetherKit](https://github.com/XiaoMiku01/TetherKit)).

## What's Different From Upstream TetherKit

### Better, More Native Menu-Bar UI (`TetherKit Bar.app`)
- **Pure AppKit (`NSStatusItem` + `NSMenu`):** Instant menu open, zero SwiftUI popover lag, no multi-window XPC app overhead, and a tiny standalone `.app` bundle with **zero dylibs and zero `tetherkit-cli` runtime dependency** (uses `IOKit` directly).
- **Jitter-free live speed readout & 0 wakeups/hr idle:** Monospaced `↓ / ↑` speeds right in the menu bar (`Full`, `Compact`, `Two-Line Fixed Width`, or `Hidden` modes) powered by true **64-bit `NET_RT_IFLIST2` (`if_msghdr2`)** counters. The 1 s timer is completely invalidated during screen/system sleep or when idle with speed hidden.
- **Exact `IOKit` RNDIS detection, auto-connect & native notifications:** Matches the 4 known RNDIS control interface signatures (`IOUSBHostInterface`) — ignoring mice, hubs, and flash drives — with a 1.5 s attach debounce, disconnect suppression tied to the phone's registry ID, and native `UNUserNotificationCenter` banners.
- **Clear state machine & inline feedback:** Distinct states (`Not Installed`, `No Phone`, `Ready`, `Connecting`, `Connected`, `Reconnecting`, `Error`) with color-coded SF Symbols, plain-English status headers (technical interface/IP details tucked into a **Details** submenu with one-click **Copy IP**), VPN conflict notice, and inline errors — no focus-stealing modal alerts.
- **Zero-blocking UI:** Async UNIX domain socket calls off the main thread, cached `SCDynamicStore` lookup, single `ActionPhase` guard with instant **Cancel**, and system wake recheck.
- **Native Launch at Login:** Uses macOS 13+ `SMAppService.mainApp` instead of hand-written `LaunchAgents` plists.

### Native Helper Daemon & Script Improvements (`tetherkit-daemon`)
- **Direct `libtetherkit.dylib` linking (zero subprocess, zero regex):** Replaces `tetherkit-cli` stdout scraping and XPC + `Authorization.swift` boilerplate with direct C-API calls (`tk_cleanup_orphan_interfaces`, `tk_check_environment`, `tk_list_devices`, `tk_session_*`).
- **On-demand `launchd` socket activation:** Zero Python runtime, zero `sudoers` edits, zero idle root processes — listens on `/var/run/tetherkit.sock` (`0600`, owned strictly by your UID) and exits cleanly when idle.
- **Strict fixed-command protocol:** Accepts only 4 literal commands (`start`, `start-strict`, `stop`, `status`) with structured JSON responses; never accepts flags or paths from callers.
- **Split routes instead of mutating `default`:** Installs `0.0.0.0/1` and `128.0.0.0/1` so even a hard crash (`SIGKILL`) leaves Wi-Fi untouched.
- **Instant self-healing:** Combines `SCDynamicStore` (`Global/*` + `Interface/.*/IPv{4,6}`) and a raw `PF_ROUTE` socket (250 ms debounce, with self-suppression around its own route/service edits) with in-process `getifaddrs()` checks to detect and repair dropped DHCP leases/routes immediately.
- **Real `SCPreferences` network service:** Registers a tagged `TetherKit (fethN)` DHCP service once on start (with automatic `ipconfig set DHCP` fallback and orphan cleanup) so NetworkExtension VPNs recognize `feth` without thrashing during self-heal.
- **Smart IPv6 & DHCP reliability:** Routes IPv6 over USB when available or pauses Wi-Fi IPv6 in **Route All Traffic** (`start-strict`) mode (auto-restored on unplug/disconnect); rejects `169.254.x.x` link-local and RFC 7335 `192.0.0.0/29` (464XLAT) leases and retries DHCP once at ~5 s on first connect.
- **Tuned TX pool & clean logs:** Sets `tx_transfer_count = 16` to eliminate upload backpressure bursts, rotates `/var/log/tetherkit.log` (`644 root:wheel`, 5 MB max), and avoids duplicate log writes.
- **Self-contained packaging:** `Scripts/build.sh` bundles `libtetherkit` and `libusb` alongside the daemon with `@loader_path` / `@rpath` rewriting before signing and an `otool -L` check confirming zero Homebrew path dependencies. `Scripts/install.sh` safely quits old instances, preserves dylib symlinks, and retries `launchctl bootstrap` after `bootout`.

## Prerequisites

- macOS 13+ (Apple Silicon recommended)
- Xcode Command Line Tools (`xcode-select --install`)
- `libusb` (`brew install libusb`)
- A built checkout of [TetherKit](https://github.com/XiaoMiku01/TetherKit) (auto-detected when inside `TetherKit/TetherKitBar` or as sibling `../TetherKit`, or set `TETHERKIT_ROOT=/path/to/TetherKit`)

## Build, Test & Install

```bash
export TETHERKIT_ROOT=/path/to/TetherKit   # Optional if cloned next to TetherKitBar
swift test --disable-sandbox
./Scripts/build.sh
./Scripts/install.sh
open "/Applications/TetherKit Bar.app"
```

### Prebuilt / Ad-Hoc Signed Releases

Binaries are ad-hoc signed (not notarized with an Apple Developer ID). If macOS Gatekeeper warns that a downloaded `TetherKit Bar.app` is "damaged" or from an unidentified developer, clear the quarantine attribute before opening:

```bash
xattr -cr "/Applications/TetherKit Bar.app"
```

## CLI Usage

```bash
tetherkit-ctl start         # Connect (IPv4 split routes; smart IPv6)
tetherkit-ctl start-strict  # Connect + pause Wi-Fi IPv6 if phone is IPv4-only
tetherkit-ctl status        # JSON status
tetherkit-ctl stop          # Disconnect & restore
tetherkit-ctl logs          # Tail /var/log/tetherkit.log
tetherkit-ctl list          # List RNDIS devices (no root)
```

## Uninstall

```bash
./Scripts/uninstall.sh
```

## Credits & License

Built on top of [XiaoMiku01/TetherKit](https://github.com/XiaoMiku01/TetherKit). Distributed under the MIT License — see [LICENSE](LICENSE).
