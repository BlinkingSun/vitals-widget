# Vitals — macOS CPU / GPU / RAM / SSD Widget

A small floating desktop **widget** for macOS (Apple Silicon) that shows live
**CPU / GPU / RAM / SSD** usage and temperatures in a single rounded square that
matches the look and size of the built-in macOS desktop widgets.

It's a single Swift file compiled with `swiftc` (no Xcode project), so it builds
in a couple of seconds and has no dependencies beyond the Command Line Tools.

<table align="center">
  <tr>
    <td align="center"><b>Compact</b></td>
    <td align="center"><b>Expanded</b> — click anywhere to toggle</td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/screenshot.png" alt="Vitals widget, compact" width="300"></td>
    <td valign="top"><img src="docs/screenshot-expanded.png" alt="Vitals widget, expanded detail view" width="300"></td>
  </tr>
</table>

<p align="center"><sub><i>CPU / GPU rings with SoC die temps, live sparklines, and RAM &amp; SSD bars. Click to expand for full load numbers, every temperature sensor, and memory/disk detail.</i></sub></p>

---

## ⚠️ Placement — read this first

> **Drop this widget directly on top of one of your existing official macOS
> desktop widgets.** macOS keeps your desktop icons clear of the region occupied
> by its own built-in widgets, so by overlaying a system widget you guarantee
> that **your desktop icons never get hidden underneath this floating panel.**

This widget deliberately uses the exact footprint of a macOS *small* desktop
widget (180×180 pt) so it lines up on the same grid. If you place it over empty
desktop space instead, any file icons that happen to sit under it will be
covered and become hard to click — so park it on top of a real system widget
(Clock, Weather, Calendar, etc.). To add a system widget to your desktop, click
the date/time in the menu bar → **Edit Widgets**, drag one to the desktop, then
launch Vitals and drag it on top.

---

## Behavior

- **Matches macOS's standard small desktop widget**: a 180×180 pt window with an
  8 pt margin (visible panel 164 pt) and a 24 pt corner radius — same
  footprint / inset / corners as the system widgets, so it lines up on the
  desktop grid. Normal window level (other windows can cover it), shows on every
  Space, no Dock icon.
- **Starts automatically at login** (enabled on first run; toggle off via
  right-click). It reappears in the same spot it was last left.
- **Click** anywhere → expand/collapse a detail section (per-metric numbers,
  SoC die avg/peak temp, SSD NAND temp, battery temp, memory & disk in GB, and a
  RAM history graph).
- **Drag** anywhere to reposition. Position is remembered between launches.
- **Right-click** → Expand/Collapse, *Launch at Login* toggle, Quit.
- Updates every 1.5 s.

## Color coding

| Metric        | Green      | Yellow        | Red        |
|---------------|------------|---------------|------------|
| CPU / GPU use | < 60 %     | 60–85 %       | > 85 %     |
| RAM           | < 70 %     | 70–90 %       | > 90 %     |
| SSD used      | < 80 %     | 80–92 %       | > 92 %     |
| Temperatures  | < 75 °C    | 75–95 °C      | > 95 °C    |

## Where the data comes from

| Metric      | Source |
|-------------|--------|
| CPU usage   | `host_processor_info` (Mach) — busy vs idle tick deltas |
| RAM usage   | `host_statistics64` — (active + wired + compressed) pages |
| SSD usage   | `URLResourceValues` on `/` (important-usage available space) |
| GPU usage   | `IOAccelerator` → `PerformanceStatistics` → *Device Utilization %* |
| Temperatures| Private **IOHID** thermal sensors (`PMU tdie*`, `NAND CH0 temp`, battery) |

### A note on CPU vs GPU temperature (Apple Silicon)

The M-series is a **unified SoC**: the CPU and GPU share one die, and macOS only
exposes one set of calibrated die sensors (`PMU tdie1…tdie10`, read via IOHID).
The SMC per-cluster keys (`Tp**`, `Tg**`) that exist on Intel Macs are either
absent or uncalibrated on Apple Silicon (they read implausible values like 107 °C
or 1.5 °C), so this widget does **not** use them.

Instead:

- **CPU temp** = *average* of the die sensors (representative SoC temperature)
- **GPU temp** = *peak* die sensor (the hottest die zone — rises under GPU load)

So under heavy GPU work the "GPU" number leads the "CPU" number, but both are
honest readings of the same physical die rather than two separately-calibrated
sensors (which the hardware doesn't provide).

## Build & run

```sh
./build.sh        # produces Vitals.app (ad-hoc signed, no Xcode project)
open Vitals.app
```

Requires the Xcode Command Line Tools (`swiftc`). Built for
`arm64-apple-macos13` — i.e. Apple Silicon, macOS 13 (Ventura) or newer. The
temperature sensors are Apple-Silicon-specific; on an Intel Mac the usage rings
and bars still work but the temperatures will be blank.

Because the app is only **ad-hoc signed** (no paid Developer ID), the first time
you open it macOS Gatekeeper may say it "cannot be opened." Right-click the app →
**Open**, or run `xattr -dr com.apple.quarantine Vitals.app`, to allow it.

### Auto-start

On first launch Vitals installs a per-user LaunchAgent at
`~/Library/LaunchAgents/com.vitalswidget.mac.plist` (`RunAtLoad`), so it returns
after a reboot and restores its last position. Toggle it via right-click →
**Launch at Login**. A LaunchAgent is used instead of `SMAppService` because it
works reliably for an ad-hoc-signed app. Note the agent points at the app's
current path — if you move `Vitals.app`, toggle Launch at Login off and on again
to refresh it.

## Customizing

- **Bundle identifier / LaunchAgent label** — `com.vitalswidget.mac`. Change it
  in `build.sh` (`CFBundleIdentifier`) and in `Sources/Vitals.swift`
  (`agentLabel`) if you want your own.
- **Size / corners** — tune `windowSize`, `panelMargin`, `panelRadius` at the top
  of `WidgetView` in `Sources/Vitals.swift`.
- **Thresholds / colors** — see the `warn` / `crit` values passed to each metric
  in `WidgetView`, and the `Threshold.color` helper.
- **Update rate** — the `1.5` s timer interval in `Stats.init`.

## Files

```
vitals-widget/
├── build.sh              swiftc build (single file, ad-hoc signed)
├── Sources/
│   ├── Vitals.swift      the whole app (stats model + SwiftUI + window glue)
│   └── bridge.h          private IOHID thermal-sensor declarations
├── AGENT_CONTEXT.md      orientation for AI coding agents (read this to modify it)
├── LICENSE               MIT
└── README.md
```

## For AI agents

If you're an AI coding assistant asked to open or modify this project, start with
[`AGENT_CONTEXT.md`](AGENT_CONTEXT.md) — it maps out the architecture, the private
APIs, the build/run commands, and the known SourceKit false positives.

## License

MIT — see [LICENSE](LICENSE). Do whatever you like with it; no warranty.
