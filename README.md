# wysiwyg - what you see is what you get

One menu-bar icon. Everything about your Mac.

## Why

I hated how apps like iStat Menus and Stats occupied a bigger part of my menu bar — one icon per stat, until the whole bar belonged to the monitor. So I built mine: a single tiny menu-bar item that stays quiet at idle, and one popup with everything in it — CPU, memory, GPU, network, disk, battery, sensors, top processes.

## Screenshots

![wysiwyg popup — CPU, memory, GPU, network](Screenshots/dashboard-top.jpg)

![wysiwyg popup — disk, battery, sensors, top processes](Screenshots/dashboard-bottom.jpg)

## Features

- **One icon, one popup** — no Dock icon, no icon sprawl
- **Live menu-bar label** — CPU% when idle (updated every second while the dashboard is open, every 5s when it's closed), expands with ↓/↑ rates when traffic flows
- **CPU** — average, user/sys split, Performance + Efficiency clusters with per-core bars, 60s history
- **Memory** — usage, swap, pressure tint, history
- **GPU** — Performance + Standard devices with utilization, renderer/tiler split, temperature
- **Network** — live up/down, persistent all-time totals, local + public IP, per-interface rates
- **Disk** — volumes, free space, live read/write activity
- **Battery** — level, charging state, time remaining, cycles, Maximum Capacity + condition (macOS 27 style, legacy fallback)
- **Fans** — per-fan Automatic/Manual control with slider; writes go through the bundled `fanhelper` via one admin prompt (direct writes need root)
- **Sensors** — CPU/GPU temps, power draw in watts (where the hardware exposes them)
- **Top processes** — by CPU and memory
- **System** — chip, cores, macOS version, uptime, hostname

## Performance

Built to stay out of the way. While the popup is closed the app samples only
what the menu-bar label needs, on a 5-second cadence; opening the dashboard
switches to a 1-second cadence and refreshes every card immediately. Sampling
pauses during sleep, display sleep, and screen lock. Expensive GPU, disk, SMC,
and process readers use cached handles and are skipped entirely while hidden
(apart from a slow fallback). In a Release build on an idle Mac this keeps
usage under 1% CPU and around 21 MB of memory when closed.

## Requirements

- macOS 13 Ventura or newer
- Any Mac: Apple Silicon **and** Intel (universal `arm64 + x86_64` binary)
- No sudo, no helper daemons, no kernel extensions

## Install

No installer needed — just the app:

1. **Get the app** — download `wysiwyg.zip`, unzip it.
2. **Move it** — drag `wysiwyg.app` into `/Applications`.
3. **First launch** — the app is ad-hoc signed (not notarized), so macOS will
   hesitate once. Right-click `wysiwyg.app` → **Open** → **Open**.
   (Alternative in Terminal: `xattr -cr /Applications/wysiwyg.app`, then open normally.)
4. Click the gauge icon in the menu bar to open the dashboard. **Quit** lives
   at the bottom of the popup.

### Launch at login

No code or daemons needed — plain macOS setting:

1. Open **System Settings → General → Login Items & Extensions**.
2. Under **Open at Login**, click **+**, pick `wysiwyg` from `/Applications`, **Open**.
3. Done — it starts quietly in the menu bar on every boot. Remove it the same
   way to stop.

### Updates

The app checks GitHub Releases on launch and every 6 hours. When a newer tag
exists, a banner appears at the top of the popup with a **Download** button
(**Later** dismisses that version for good).

To ship an update:

1. Bump `MARKETING_VERSION` (and build number) in the Xcode project.
2. Build Release, zip with `ditto`, push, and tag `vX.Y`.
3. Create a GitHub Release for the tag and attach the zip.

Recipients follow the Install steps above. (For Gatekeeper-free distribution
the app would need a Developer ID + notarization — not set up yet.)

## Build from source

```sh
# open in Xcode and press Run, or:
xcodebuild build -project wysiwyg.xcodeproj -scheme wysiwyg -configuration Release -derivedDataPath build/DerivedData
```

- Debug builds for your Mac only; **Release builds the universal binary**
  (`lipo -info` shows `x86_64 arm64`).
- The built app lands in `build/DerivedData/Build/Products/<Config>/wysiwyg.app`.

## How it works

Everything is read from public macOS APIs — Mach (`host_statistics`,
`host_processor_info`, `vm_statistics64`), IOKit (`IOAccelerator`,
`AppleSmartBattery`, `AppleSMC`), `libproc`, `sysctl`, `getifaddrs`. The only
network calls are the public-IP lookup (`api.ipify.org`) and the GitHub update
check. Where hardware exposes no counter (some VMs, some SMC keys on newer
chips), the dashboard says "unavailable" instead of guessing.

```
wysiwyg/
├── wysiwygApp.swift        # @main — single MenuBarExtra icon + live label
├── ContentView.swift       # the one popup
├── Monitors/               # readers: CPU, memory, GPU, network, disk,
│                           # battery, SMC sensors, processes, system info
├── Views/                  # dashboard cards + history sparklines
└── Helpers/Formatters.swift
```

## Acknowledgements

SMC protocol layout and the `IOAccelerator` performance-statistics approach
Verified against live SMC key dumps from an
Apple M5 Mac.

## License

MIT — see [LICENSE](LICENSE).

© 2026 Blessing Mwiti.
