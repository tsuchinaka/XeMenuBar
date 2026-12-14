# XeMenuBar

Native macOS menu-bar hardware monitor and live power-profile switcher designed for Intel Tiger Lake UHD Graphics (`8086:9A78` / `9A49`) running [XePlus](https://github.com/tsuchinaka/XePlus).

Built with AppKit and Swift (`macOS 13+`, tested on macOS 15.8.3 Sequoia), zero third-party Swift dependencies, and minimal idle overhead.

## Features

- **Configurable menu-bar readout:** Stacked two-line (`[cpu] XX%` over `[gpu] XXXX MHz`), compact one-line, icons-only, or text-only — rendered as a Retina template `NSImage` for native macOS Dark/Light vibrancy and reliable click tracking. Primary and second-line metrics are selectable (CPU %, GPU MHz, GPU busy %, GPU RC6 idle %, GPU W, package °C, RAM) in Settings; the image only re-renders when its text actually changes.
- **GPU TOP card (intel_gpu_top-style):** a full-width card in the popover showing overall GPU **busy %** vs **RC6 idle %** (computed from the Tiger Lake RC6 counter at 1280 ns/tick), actual GT MHz, requested MHz, GT and package RAPL watts, and the active SLPC/HostRPS frequency range, with a busy bar and sparkline. The card visibility toggles independently in Settings.
- **Settings window** (gear button in the popover, or right-click the menu-bar item): menu-bar style/metrics, which telemetry cards show (any subset, at least one), percent+bar vs graph vs minimal card display, refresh interval (1/2/4 s), popover auto-dismiss after inactivity, apply-on-launch profile, and open-at-login. The popover also always closes on outside click, Esc, or a second click on the menu-bar item.
- **Live 4-stop Power Profile slider (no reboot needed):** Switch Intel RAPL sustained limits (`PL1`), CPU/iGPU power plane priority (`PP0`/`PP1`), HWP Energy Performance Preference (`EPP`), and HostRPS frequency caps directly inside macOS without editing OpenCore `boot-args`.
  - Uses direct non-root `sysctlbyname("debug.xepm.profile")` (`CTLFLAG_ANYBODY` in `XePlus`) for instant passwordless switching.
  - Automatically falls back to macOS administrator authorization when running older kext builds without `CTLFLAG_ANYBODY`.
  - Optional **Apply on launch** toggle persists your preferred preset across logins via `UserDefaults`.
- **Telemetry cards with adaptive progress bars:**
  - **CPU:** Utilization `%` plus Package (`Pkg`) and Core (`IA`) RAPL wattage (`W`).
  - **iGPU GT:** Actual `RPSTAT1` clock (`act MHz`), requested clock (`req MHz`), frequency cap indicator, and GT plane power draw (`GPU W`).
  - **Memory:** Used vs total `GiB` and memory pressure percentage from Mach `host_statistics64`.
  - **Thermals:** Package and Core temperatures (`°C`) relative to `TjMax`.
- **Graphics stack & readiness flags:** Displays loaded `XePlus` version (`kmutil`/`IORegistry`), 8 runtime readiness chips (`NoCCS`, `Auto`, `Reset`, `GSYNC`, `Fence`, `HostRPS`, `B0`, `Unified`), `MTLDevice` working-set capacity, and `MoltenVK` Vulkan API version (`vkEnumerateInstanceVersion`, no shader compilation or GPU wake on idle).
- **Low idle overhead:** While the popover is closed, only CPU ticks and the compact 56-byte `debug.xepm.sensors` sysctl snapshot are sampled (for the status item); RAM, profile and GuC detail reads run only while the popover is open, sparklines keep history without redrawing hidden views, and the timer tolerates wake-up coalescing.

## Status (2026-12-14, v0.4.0)

- Live on the HP 240 G8 (Tahoe 26.7.3) against XePlus + XeGuC: configurable menu-bar readout, live `RPSTAT1` MHz readout, `debug.xepm.sensors` telemetry, and SLPC frequency sync. Settings window, per-card visibility/display modes, and self-dismissing popover (Esc / outside click / auto-dismiss) added in 0.3.0. The intel_gpu_top-style GPU TOP card (busy/RC6/frequency/power/range) and GPU busy % / RC6 menu-bar metrics were added in 0.4.0.
- **Performance is the persisted default profile** (saved `preferredProfileId`, applied at launch via `debug.xepm.profile`): measured ~+8% combined CPU+GPU throughput vs GPU Focus on this machine. Performance/GpuFocus cap sustained PL1 at package TDP (28 W on this i3-1115G4; 35 W is the PL2 burst) in current XePlus (see table below).

## Power Profiles

| Slider Stop | `debug.xepm.profile` | PL1 Cap | GT Clock Cap | PP0 / PP1 Priority | HWP EPP | Notes |
| --- | :---: | :---: | :---: | :---: | :---: | --- |
| **Quiet** | `2` | `15 W` | `750 MHz` | `16` / `12` | `192` | Cool & low fan noise |
| **Balanced** | `0` | TDP (`28 W`) | Stock `RP0` | `4` / `28` | Stock (`-1`) | Safe boot default |
| **GPU Focus** | `3` | TDP (`28 W`) | Stock `RP0` | `2` / `31` | `160` | Prioritizes iGPU under shared TDP |
| **Performance** | `1` | TDP (`28 W`) | Stock `RP0` | `8` / `28` | `64` | Full CPU + GPU boost (persisted default) |
| **Custom** | `-1` | User `sysctl` | User `sysctl` | User `sysctl` | User `sysctl` | Shown when tuned manually via Terminal |

## Requirements

- macOS `13.0+` (`x86_64`)
- Xcode Command Line Tools (`swift` 5.9+)
- [XePlus](https://github.com/tsuchinaka/XePlus) kext (`-wex-pmg4` enabled, automatic on Tiger Lake-U/H) for `debug.xepm.sensors` and `debug.xepm.profile`
- *(Optional)* `libMoltenVK.dylib` in `/usr/local/lib` (or inside `/Applications/*.app`, overrideable via `XE_VULKAN_LIB`) for Vulkan version reporting

## Build & Install

```sh
git clone https://github.com/tsuchinaka/XeMenuBar.git
cd XeMenuBar
./scripts/build.sh --install
```

- Running `./scripts/build.sh` alone compiles Release binaries (`swift build -c release`), bundles `build/XeMenuBar.app`, and ad-hoc signs it.
- Passing `--install` copies the signed bundle to `/Applications/XeMenuBar.app` and launches it.

### Manual build steps

```sh
swift build -c release
mkdir -p build/XeMenuBar.app/Contents/MacOS build/XeMenuBar.app/Contents/Resources
cp .build/release/XeMenuBar build/XeMenuBar.app/Contents/MacOS/XeMenuBar
cp Support/Info.plist build/XeMenuBar.app/Contents/Info.plist
codesign --force --deep --sign - build/XeMenuBar.app
open build/XeMenuBar.app
```

## Custom Header Icon Size

The header icon badge in `makeIconBadge` renders at **`28 × 28 pt`** (`32 × 32 pt` option). If replacing the SF Symbol badge with custom PNG artwork, export a **`128 × 128 px` transparent PNG** (`2x` Retina downscales crisply to `56–64 px`).

## License

BSD-3-Clause ([LICENSE](LICENSE)). Companion monitor for [tsuchinaka/XePlus](https://github.com/tsuchinaka/XePlus).
