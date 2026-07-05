# Vitals — Agent Context Reference

Orientation for an AI coding agent (or a new human contributor) asked to open,
understand, or modify this project. Read this before editing.

A small floating **desktop widget** for macOS (Apple Silicon) that shows live
**CPU / GPU / RAM / SSD** usage and temperatures in a single rounded square that
matches the system desktop widgets. Built natively in Swift (SwiftUI + AppKit),
**no Xcode project** — compiled with `swiftc` via `build.sh`, ad-hoc signed.

## Layout of this repo

- **Source:**   `Sources/Vitals.swift` — the entire app (stats model + SwiftUI views + window glue + entry point)
- **Bridge:**   `Sources/bridge.h` — declarations for the private IOHID thermal API (not in the public SDK)
- **Build:**    `build.sh` — `swiftc` invocation + `Info.plist` + ad-hoc codesign
- **App:**      `Vitals.app` — produced by `build.sh` (git-ignored; build it yourself)
- **Bundle ID / LaunchAgent label:** `com.vitalswidget.mac` (defined in both `build.sh` and `Vitals.swift`)

Everything is one file plus a small C header. There is no package manifest, no
dependency graph, and no test target.

## What it shows

Compact square ("hybrid rings + mini graphs" layout):

- Two color-coded **rings** — CPU and GPU — with usage % and temperature inside.
- A live **sparkline** history strip under each ring.
- **RAM** and **SSD** bars with GB detail.
- **Click** anywhere → expands downward into a detail view (per-metric numbers,
  SoC die avg/peak temp, SSD NAND temp, battery temp, memory & disk in GB, RAM
  history graph). Click again to collapse.
- **Drag** anywhere → reposition (position remembered between launches).
- **Right-click** → Expand/Collapse, Launch at Login toggle, Quit.

### Color thresholds

| Metric        | Green   | Yellow   | Red     |
|---------------|---------|----------|---------|
| CPU / GPU use | < 60 %  | 60–85 %  | > 85 %  |
| RAM           | < 70 %  | 70–90 %  | > 90 %  |
| SSD used      | < 80 %  | 80–92 %  | > 92 %  |
| Temperatures  | < 75 °C | 75–95 °C | > 95 °C |

Thresholds are the `warn`/`crit` arguments passed to `RingMetric` / `BarMetric`
in `WidgetView`, resolved by the `Threshold.color` helper.

## Data sources

| Metric      | How it's read |
|-------------|---------------|
| CPU usage   | `host_processor_info` (Mach) — busy vs idle tick deltas |
| RAM usage   | `host_statistics64` — (active + wired + compressed) pages |
| SSD usage   | `URLResourceValues` on `/` (volumeAvailableCapacityForImportantUsage) |
| GPU usage   | `IOAccelerator` → `PerformanceStatistics` → *Device Utilization %* |
| Temperatures| Private **IOHID** thermal sensors (declared in `bridge.h`) |

Samples every **1.5 s** (`Timer` in `Stats.init`).

### Apple Silicon temperature notes (important)

The M-series is a **unified SoC**: CPU and GPU share one die with one set of
calibrated sensors. macOS exposes those via IOHID as `PMU tdie1…tdie10` (~55 °C
idle). The SMC per-cluster keys (`Tp**`, `Tg**`, `Te**`) that work on Intel Macs
read **garbage on Apple Silicon** (e.g. 107 °C or 1.5 °C) and are deliberately
NOT used.

Mapping used:
- **CPU temp** = average of `PMU tdie*`
- **GPU temp** = peak `PMU tdie*` (hottest die zone; rises under GPU load)
- **SSD temp** = `NAND CH0 temp`
- **Battery**  = `gas gauge battery`

To enumerate sensors on a given machine, the probe approach is: create
`IOHIDEventSystemClientCreate`, match `{PrimaryUsagePage:0xff00, PrimaryUsage:5}`,
copy services, read each service's `Product` string + temperature event
(type `15`, field `15<<16`). GPU util: match `IOServiceMatching("IOAccelerator")`,
read the `PerformanceStatistics` dict, take `Device Utilization %`.

## Window / sizing (matches macOS desktop widgets)

- It is a borderless, non-activating `NSPanel` at **`.normal`** window level
  (NOT always-on-top — other windows can cover it), `canJoinAllSpaces` +
  `.stationary` + `.fullScreenNone`, `LSUIElement` (no Dock icon).
- **`.fullScreenNone` is load-bearing:** without it, a non-activating panel that
  joins all Spaces also floats over other apps' full-screen Spaces. Keep it.
- **Size matched to system small widgets:** the panel window is **180×180 pt**
  (the desktop-grid footprint) with an **8 pt margin**, so the visible rounded
  panel is **164 pt = 328 px @2×**, and a **24 pt corner radius**. System desktop
  widgets (owner "Notification Center") are 180×180 pt; verify with
  `CGWindowListCopyWindowInfo`.
- Tunable constants at the top of `WidgetView`: `windowSize`, `panelMargin`,
  `panelRadius`.
- Position persists via `setFrameAutosaveName("VitalsWidgetFrame")`. The saved
  frame lives in the app's `defaults` domain (the bundle ID) under key
  `"NSWindow Frame VitalsWidgetFrame"`.
- **Placement guidance for users:** because it's a normal-level panel on the
  desktop, it will cover any desktop file icons beneath it. It's designed to be
  parked on top of an existing macOS system desktop widget, where macOS already
  keeps icons clear. (This is the headline instruction in the README.)

## Lifecycle / auto-start

- Auto-starts at login via a per-user **LaunchAgent** (chosen over `SMAppService`
  because it works reliably for an ad-hoc-signed app). Enabled automatically on
  first run (guard: `UserDefaults` key `VitalsDidConfigureLogin`); toggle via
  right-click → Launch at Login.
- LaunchAgent path: `~/Library/LaunchAgents/com.vitalswidget.mac.plist`
  (`RunAtLoad`, `ProgramArguments` → the app's executable path).
- ⚠️ The agent records the app's **current path**. If `Vitals.app` is moved,
  toggle Launch at Login off then on to refresh the stored path.

## Build / run / debug commands

```bash
# Build (from the repo root)
./build.sh            # produces Vitals.app, ad-hoc signed
open Vitals.app

# Rebuild after edits
pkill -f "Vitals.app/Contents/MacOS/Vitals" 2>/dev/null; ./build.sh; open Vitals.app

# Is it running?
pgrep -lf "Vitals.app/Contents/MacOS/Vitals"

# Quit
pkill -f "Vitals.app/Contents/MacOS/Vitals"

# Read / set the saved window frame (bundle ID is the defaults domain)
defaults read  com.vitalswidget.mac "NSWindow Frame VitalsWidgetFrame"
# format: "x y w h screenX screenY screenW screenH" (AppKit bottom-left origin)
```

`build.sh` compiles with `swiftc -parse-as-library -swift-version 5 -O
-import-objc-header Sources/bridge.h … -framework IOKit -framework AppKit
-framework SwiftUI`, then ad-hoc codesigns.

## Gotchas (don't "fix" these)

- **SourceKit false positives:** an editor/LSP will flag the IOHID symbols
  (`IOHIDEventSystemClientCreate`, etc.) as "cannot find in scope" and the
  `@main` attribute as "cannot be used in a module that contains top-level code."
  Both are false positives from analyzing the file without the bridging header /
  `-parse-as-library`. The `build.sh` invocation compiles cleanly. Do not
  restructure the code to appease the editor.
- **No full Xcode assumed** — Command Line Tools only. A true WidgetKit desktop
  widget isn't the design here (it couldn't read SMC/GPU/IOHID sensors from the
  sandbox anyway); hence the floating-panel approach.
- **Ad-hoc signature** — there is no paid Developer ID, so Gatekeeper will
  quarantine-warn on first open. That's expected; users right-click → Open.
- A synthetic click test via `osascript`/System Events needs Accessibility
  permission and may time out; real mouse clicks work without it.
