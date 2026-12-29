# Dyad

**An ultra-lightweight, 100% local macOS menu bar activity recorder, floating Focus HUD, and timeline viewer.**

> **Built to disappear in the background:** **~0.3% idle CPU** (~0.15–0.2% total multi-core CPU averaged across a workday) · **~70 MB RAM** · **~5.3 MB/day (~1.9 GB/year)** on disk with automatic 10–12× lossless Zstd compression · **zero cloud uploads**, **zero screenshots**, and **never records raw typed text**.

All telemetry lives in local SQLite databases at `~/Library/Application Support/Dyad/`. Nothing leaves your Mac.

---

## Screenshots

### Floating Focus HUD & Menu Bar
Real-time focus state, rolling 3-vector sparklines (`Flow`, `Outward`, `Inward` with 1-click `15m / 30m / 1h / Day` window toggle), instant display/Space following, 1-click resume bookmarks, and a clean menu bar status dropdown.

![Dyad Floating Focus HUD and Menu Bar Dropdown](docs/images/focus-hud-and-menubar.png)

### Local Timeline Viewer & 3-Vector Analytics
Authenticated loopback (`127.0.0.1`) viewer rendered in a native `WKWebView` window with `1h / 1d / 1w / 1mo / 3mo` views, app/browser lanes, typing/mouse dynamics, and hardware/environment context.

![Dyad Local Timeline Viewer](docs/images/timeline-viewer.png)

### Live Setup & Permissions Onboarding
Built-in live diagnostics showing exactly what is recording right now alongside a grouped macOS permission checklist with plain-language privacy notes and 1-click System Settings links.

![Dyad Setup and Permissions Window](docs/images/setup-permissions.png)

---

## Key Features

- **Native macOS telemetry:** foreground app/window/browser URL capture, keyboard & pointer dynamics (timing & cadence only — never decoded text), click target metadata, notification banners (time + app only), audio/media/camera state, display/lid/temperature/Wi-Fi/network/IMU sensors, and optional read-only local archives.
- **Floating Focus HUD & Drift Alerts:** follows your active display and Space instantaneously, shows live rolling `Flow / Outward / Inward` vectors, keeps 1-click task resume bookmarks, and fades gracefully out of your way on hover.
- **Local-only Timeline Viewer:** fast native window over loopback HTTP with `1h` to `3mo` timelines, focus scoring, typing cadence/backspace dynamics, and pointer heatmaps.
- **Unresponded Coding-Agent Inbox:** watches completions from Claude Code, Codex, ChatGPT, and Antigravity via the bundled `dyad-agent-stop-hook` (`0%` idle CPU via `DispatchSourceFileSystemObject`).
- **Global Portal Hotkeys (`⌘⇧6–0`) & Workflow Coach:** instant jump shortcuts to your highest-frequency web portals and native apps, fully customizable via local `personal.json`.

---

## Resource & Storage Footprint

All figures below are **measured directly on a live Apple Silicon MacBook** running Dyad continuously (including the floating Focus HUD, input tap, window/URL tracking, hardware sensors, and 10 Hz motion-gated IMU):

| Resource | Measured Value | Notes |
| --- | --- | --- |
| **CPU (idle / typical)** | **0.0% – 0.3%** of 1 core | Event-driven listeners (`NSWorkspace`, `CoreAudio`, `CoreMediaIO`, `DispatchSource`); zero busy polling loops |
| **CPU (full-day average)** | **~2.2%** of 1 core (**~0.15–0.2%** of total 10–14 core CPU) | Measured over 9h 19m continuous uptime (`12m 25s` total CPU time) |
| **RAM (physical footprint)** | **~70 MB** (`top` MEM, 11 threads) | Plus ~32 MB for the bounded AppleScript metadata helper subprocess when active |
| **Core telemetry disk growth** | **~5.3 MB / day** (**~150–175 MB / month**) | Weighted average across 79 active days (`4.7–5.8 MB/day` actual on-disk SQLite size including indexes & WAL) |
| **Annual core disk footprint** | **~1.8 – 2.0 GB / year** | Drops to **< 1 GB / year** if 10 Hz IMU motion capture is toggled off |
| **Archive compression ratio** | **10.5× – 12.5× lossless** | Automatic background Zstd block compaction (`600–1,138 MB` raw → `57–91 MB` compressed per month) |

### Storage Format & Disk Layout

Dyad stores everything under `~/Library/Application Support/Dyad/` (override with `DYAD_DATA_DIR`):

```text
~/Library/Application Support/Dyad/
├── personal.json                          # Optional local personalization (hotkeys, calendars, focus rules)
├── devices/<device-uuid>/
│   ├── YYYY-MM.sqlite                     # Monthly core telemetry DB (SQLite WAL + Zstd archive_blocks)
│   ├── archive-status.json                # Last automatic Zstd compaction pass diagnostics
│   ├── browser/chrome_history.sqlite      # Optional Chrome history mirror (~22 MB)
│   ├── prompts/prompts.sqlite             # Optional AI prompt archive (Captain, Claude Code, Codex, Antigravity)
│   ├── calendar/calendar.sqlite           # Optional Apple Calendar mirror (~3 MB)
│   ├── phone/screentime.sqlite            # Optional iPhone/Mac Screen Time + Biome mirror (~21 MB)
│   ├── messages/imessage.sqlite           # Optional local iMessage metadata mirror (scales with chat.db)
│   ├── granola/notes.sqlite               # Optional Granola notes mirror (~7 MB)
│   ├── wispr/history.sqlite               # Optional Wispr Flow transcript archive (~7 MB)
│   └── bee/bee.sqlite                     # Optional Bee archive (~29 MB)
└── runtime/
    ├── recorder.stdout.log / stderr.log   # LaunchAgent logs
    ├── agent-events/                      # Event-driven coding-agent stop hook dropbox
    ├── alfred-events/                     # Event-driven Alfred workflow telemetry dropbox
    └── timing-day-cache-v5.json           # Derived daily viewer cache
```

- **Monthly SQLite schema (v6, WAL mode):** active events stream into `events`, `mouse_events`, `contexts` (SHA-256 deduplicated), and `imu_chunks`.
- **Automatic lossless Zstd compaction:** every **12 hours** (resuming after 5 min if interrupted), completed older blocks are packed into `archive_blocks` using verified SHA-256 + byte-shuffled Zstd (`codec v2`), shrinking raw monthly data by **10.5×–12.5×** while remaining 100% lossless and queryable by the viewer and Python tools.

---

## Everything Measured & Exact Capture Frequency

Every row below is verified directly against Dyad's Swift collectors (`Sources/Dyad/` and `Sources/DyadCore/`). All collectors pause automatically on user Pause, system/display sleep, screen lock, inactive user session, or storage error.

### Core Activity & Input

| Measurement | Capture Mechanism & Exact Frequency | Notes / Privacy Boundary |
| --- | --- | --- |
| **Foreground apps & windows** | **Event-driven** (`NSWorkspace` + AX focus/title callbacks); title animations coalesced at **250 ms** (2 s when idle); 1 empty-title retry at **500 ms**; reconciliation every **1 s** (AppleScript/partial AX), **2 s** (AXDocument browsers), **15 s** (idle), or **30 s** (fully observed apps) | App name, bundle ID, PID, window title/document, display ID, fullscreen & size bucket. Idle threshold: **10 min** without input |
| **Window move / resize drags** | **Event-driven** AX drag callbacks, throttled to **≤ 25 Hz (40 ms)**; dynamically backs off to **10 Hz (100 ms)** if an app's AX IPC exceeds 15 ms | Position & size only (avoids `contexts` bloat) |
| **Browser URLs & Finder/Preview docs** | **Event-driven** AX document changes + bounded read-only AppleScript helper at **1 Hz** only when frontmost browser/doc app lacks live `AXDocument` (otherwise **30 s** reconciliation) | Change-filtered (unchanged URLs omitted); supports Chrome, Safari, Arc, Brave, Edge, Opera GX, Chromium, Finder, Preview |
| **Keyboard dynamics** | **Event-driven** listen-only Quartz event tap (`CGEventTap`) on key down/up & modifier changes + active-only **5 s** action count rollups (`input_5s`) | Physical key codes, timestamps, modifier flags, key hold duration, and 5 s keyboard action counts (`kb_actions`, `kb_key_downs`, `kb_modifiers`) — **never decoded characters or passwords**; automatically paused during macOS Secure Input |
| **Pointer, clicks & scroll** | **Event-driven** Quartz tap; movement/drag coalesced to **≤ 20 Hz (50 ms)**; scroll deltas summed with phase boundaries over **≤ 50 ms**; buttons recorded immediately + active-only **5 s** action count rollups (`input_5s`) | Coordinates, button, click count, pressure, hold duration, scroll deltas, and 5 s mouse action counts (`mouse_actions`, `mouse_clicks`, `mouse_moves`, `mouse_scrolls`). Paused during Secure Input |
| **Click target UI context** | **Event-driven** async AX hit-test on mouse release (queue cap 16, **50 ms** per-call timeout, **250 ms** total deadline) | Role, title, description, DOM id/classes, URL, up to 4 ancestors; never reads editable `AXValue` or descends into text fields |
| **Notification banners** | **Event-driven** read-only AX observers on `NotificationCenterUI`, coalesced at **50 ms** (5 s permission/restart reconnect tick) | Timestamp + matched source app/bundle ID only; notification bodies/titles are hashed in memory for dedup and **never saved** |

### Audio, Media & Hardware Sensors

| Measurement | Capture Mechanism & Exact Frequency | Notes / Privacy Boundary |
| --- | --- | --- |
| **Spotify playback** | **Event-driven** (`com.spotify.client.PlaybackStateChanged`) + bounded read-only snapshot on start/resume/launch (30 s transient retry / 5 min consent retry) | Track, artist, album, state, position/duration, volume — no Spotify OAuth or continuous polling |
| **System audio output & volume** | **Event-driven** CoreAudio property listeners (default output, sample rate, alive/running, volume, mute) | Master + channels 1/2 |
| **Audio device & client activity** | **Event-driven** CoreAudio device/process listeners, coalesced at **50 ms** | Which PIDs/bundles have active input/output streams; no audio stream access |
| **Camera in-use state** | **Event-driven** CoreMediaIO property listeners, coalesced at **100 ms** (change-only) | Read-only ON/OFF state; never opens a camera session or triggers camera permission |
| **Headphone noise control (ANC)** | **Event-driven** CoreBluetooth KVO on matching output device + start/resume snapshot | ANC / Transparency / Adaptive / Off; read-only |
| **Lid angle & screen brightness** | Lid HID feature report polled every **2 s**; brightness **event-driven** via DisplayServices notifications (coalesced **100 ms**, 5 s recovery check); change-only with **5 min** confirmation | Whole-degree hinge angle + built-in display brightness %; no screen pixels |
| **Hardware temperatures** | Read-only Apple Silicon SMC poll every **30 s** (change-only with **5 min** confirmation) | CPU, GPU, battery & SSD NAND mean/max (°C, 0.1°C resolution); zero thermal/fan writes |
| **Ambient light & fan RPM** | Clock-minute tick every **60 s** | Cached IOKit `CurrentLux` + read-only SMC fan RPM |
| **Wi-Fi & network latency** | Clock-minute tick every **60 s** | Interface, RSSI/noise dBm, tx Mbps, SSID (if Location granted), and one 1-packet `ping -c 1 -t 1 8.8.8.8` |
| **System health, uptime, lock & idle** | Every **60 s** while active (**300 s** while idle); screen lock also reconciled every **5 s** via `CGSSessionScreenIsLocked` + `screenIsLocked`/`Unlocked` notifications | Host CPU delta %, load averages, RAM/swap/pressure, thermal state, 64-bit per-interface network throughput, VPN flag, onscreen window/app count, **`screen_locked`**, **computer uptime** (`uptime_s`, `awake_uptime_s`, `boot_epoch_ms`), **per-category idle time** (`idle_by_category_s`: `any_s`, `keyboard_s`, `mouse_move_s`, `mouse_click_s`, `scroll_s`, `hid_s`), and trailing **5 s** keyboard/mouse counts (`input_5s`) |
| **Bluetooth devices & Focus/DND** | Checked on the 60 s / 300 s health tick; **change-only** with **5 min** confirmation | Connected paired BT devices + 5%-quantized HID battery levels; macOS Focus/Do Not Disturb active state |
| **Disk capacity** | Startup + every **2 hours** (local even-hour boundaries) | Free/total bytes of home volume only |
| **IMU motion (accel + gyro)** | Hardware `AppleSPUHIDDevice` rate-limited to **10 Hz** per sensor, packed in **1 s** chunks; motion-gated to **1 orientation chunk / 60 s** when stationary | Toggleable in Settings; paused during idle/Secure Input |
| **Ambient noise (opt-in)** | Explicit opt-in only: **1 s** RMS/peak dBFS sample every **60 s** (3 s timeout; engine stopped between bursts) | Built-in mic only; aborts immediately if any other app uses the mic; **never saves audio** |

### Coding Agents, Workflows & Optional Read-Only Archives

| Source | Capture Mechanism & Exact Frequency | Storage Target |
| --- | --- | --- |
| **Coding-agent inbox events** | **Event-driven** (`DispatchSourceFileSystemObject` on `runtime/agent-events/`, **0% idle CPU**) | In-memory inbox + monthly SQLite |
| **Alfred workflow usage** | **Event-driven** (`DispatchSourceFileSystemObject` on `runtime/alfred-events/`, **0% idle CPU**) | Monthly SQLite (`kind=6`) |
| **Chrome History** | Incremental read-only sync every **10 min** (15 s catch-up if more rows, 5 s budget) | `browser/chrome_history.sqlite` |
| **AI Prompt Archive** | Incremental read-only sync every **10 min** (Captain `captain.db` + Claude Code / Codex / Antigravity `history.jsonl`; inode/byte-offset fast no-op) | `prompts/prompts.sqlite` |
| **Apple Calendar** | Incremental read-only sync every **15 min** (allowlisted calendars from `personal.json`) | `calendar/calendar.sqlite` |
| **Granola notes** | Incremental sync every **15 min** (only if configured) | `granola/notes.sqlite` |
| **Screen Time + Biome** | Incremental read-only sync every **20 min** (requires Full Disk Access) | `phone/screentime.sqlite` |
| **iMessage metadata** | Incremental read-only sync every **30 min** (requires Full Disk Access) | `messages/imessage.sqlite` |
| **Wispr Flow transcripts** | Incremental read-only sync every **4 hours** (allowlisted scalar columns only) | `wispr/history.sqlite` |
| **Bee archive** | Incremental sync every **24 hours** (only if Bee CLI authenticated) | `bee/bee.sqlite` |
| **Recorder health & heartbeat** | **5 s** state/permission check tick; **60 s** heartbeat row | Monthly SQLite |
| **Lossless Zstd compaction** | Automatic background pass every **12 hours** (5 min resume if incomplete) | In-place `archive_blocks` inside `YYYY-MM.sqlite` |

> **What Dyad Never Records:** No screenshots or screen pixels · No clipboard contents · No decoded keystrokes, typed text, or passwords (and keys/mouse pause automatically under macOS Secure Input) · No saved microphone audio · No camera frames · No GPS/geographic coordinates · No cloud sync or external telemetry.

---

## Setup Guide

### 1. Prerequisites

- **macOS 13.0+** (Apple Silicon or Intel)
- **Xcode Command Line Tools** (`xcode-select --install`) with **Swift 5.9+**
- **Python 3.9+** (bundled `/usr/bin/python3` works out of the box — zero third-party Python packages required)
- **A persistent code-signing certificate** in your login Keychain

> **Why a persistent signing certificate?** macOS ties Accessibility, Input Monitoring, and Full Disk Access (TCC) grants to your app's code signature. Ad-hoc signing (`-`) changes on every rebuild and forces you to re-grant permissions every time. `build-app.sh` intentionally refuses ad-hoc signing.
>
> If you don't already have an *Apple Development* certificate, create a free local self-signed one in 30 seconds:
> 1. Open **Keychain Access** → menu bar **Keychain Access → Certificate Assistant → Create a Certificate…**
> 2. Name it e.g. `Dyad Local Signing`, set **Identity Type: Self Signed Root**, **Certificate Type: Code Signing**, and click **Create**.
> 3. Verify it appears via `security find-identity -v -p codesigning`.

### 2. Clone, Test & Build

```zsh
git clone https://github.com/kongmunist/dyad.git
cd dyad

# Optional: run the full test suite (Swift + Python)
swift test
python3 -m unittest discover -s viewer -p 'test_*.py'
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 -m unittest discover -s tools -p 'test_*.py'

# Build signed dist/Dyad.app
# Auto-selects your code-signing cert if you have exactly 1; otherwise pass SIGNING_IDENTITY
./build-app.sh
# Or explicitly:
# SIGNING_IDENTITY="Dyad Local Signing" ./build-app.sh
```

### 3. Install & Auto-Start (LaunchAgent)

```zsh
python3 tools/install_dyad.py
```

This atomically installs `/Applications/Dyad.app` (archiving any previous version to `runtime/previous-app.zip`), creates the per-user LaunchAgent `~/Library/LaunchAgents/com.dyad.app.plist` (`RunAtLoad=true`, `KeepAlive=true`), and starts Dyad immediately in your menu bar.

Useful lifecycle commands:

```zsh
# Stop Dyad cleanly (prevents launchd KeepAlive from restarting it)
launchctl bootout gui/$(id -u)/com.dyad.app

# Start Dyad again
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.dyad.app.plist

# Inspect recorder logs
tail -f ~/Library/Application\ Support/Dyad/runtime/recorder.stderr.log
```

### 4. Grant macOS Permissions

On first launch (or any time **Accessibility** or **Input Monitoring** is missing), Dyad automatically opens its live **Setup & Permissions** window with 1-click System Settings links and live 1.2 s status indicators. You can reopen it anytime from the menu bar → **Setup & Permissions…**.

| Tier | Permission | What It Enables |
| --- | --- | --- |
| **Core** | **Accessibility** | Active window titles, Focus HUD display tracking, click target descriptions, notification banner timestamps |
| **Core** | **Input Monitoring** | Keyboard & mouse timing/cadence (key codes & counts only — never typed characters or passwords). Click **Restart Dyad** after granting so macOS activates the event tap |
| **Core** | **Full Disk Access** | Read-only local sync of Apple Calendar, iPhone/Mac Screen Time (Biome), and iMessage archives |
| **Automation** | **Browsers / Finder / Preview / Spotify** | Reads active tab URL/domain (Chrome, Safari, Arc, Brave, Opera GX, Edge) for accurate `Flow / Outward / Inward` classification, plus active document & Spotify track |
| **Optional** | **Location Services** | Reads current Wi-Fi SSID name only (macOS gates SSID behind Location; Dyad never reads GPS coordinates) |
| **Optional** | **Microphone** *(off by default)* | Opt-in 1 s/min ambient dBFS level meter — never saves audio and yields to active mic users |
| **Optional** | **Bluetooth** | Reads headphone ANC / Transparency listening mode |

### 5. Personalize Categories, Hotkeys & Calendars (`personal.json`)

Dyad ships with clean generic defaults and zero personal domains, calendars, or shortcuts. To customize your `⌘⇧6–0` global portal hotkeys, Apple Calendar allowlist, or `Flow / Outward / Inward` focus classification rules:

```zsh
cp personal.example.json ~/Library/Application\ Support/Dyad/personal.json
chmod 600 ~/Library/Application\ Support/Dyad/personal.json
```

(Dyad also checks `~/.config/dyad/personal.json`, or any path set via `DYAD_PERSONAL_CONFIG=/path/to/personal.json`.)

Key sections in `personal.json` (see [personal.example.json](personal.example.json) for a complete template):

- `calendarAllowlist` — list of Apple Calendar names to mirror into `calendar/calendar.sqlite`
- `globalPortals` — up to 5 slots mapped to `⌘⇧6` through `⌘⇧0` with smart Chrome tab reuse (`matchSubstring`)
- `knownPortalHosts` & `directPortalHints` — portal coaching hints for high-frequency web apps
- `focus` — custom app/bundle/domain classification lists (`creationApps`, `creationDomains`, `shipApps`, `shipDomains`, `aiApps`, `engineeringApps`, `engineeringHosts`, `writingHosts`, `brandKeywords`, `priorityMessageThreads`, `phoneAppNames`)

### 6. Optional: Coding-Agent Inbox Hook

To get live completion cards in Dyad's **Unresponded Agents** inbox from Claude Code, Codex, or Antigravity, install the bundled hook script to `~/.local/bin/dyad-agent-stop-hook` (from `/Applications/Dyad.app/Contents/Resources/dyad-agent-stop-hook` or `scripts/dyad-agent-stop-hook`) and wire it into your agent CLI's stop/notification hooks. Set `DYAD_SKIP_HOOK=1` in any automated sub-run you want excluded from the inbox.

---

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the storage schema, archive codec v2, collector scheduling, and privacy boundaries.

## Complete Field Dictionary & Audit Reference

<details>
<summary><strong>Expand the complete field dictionary and collection mechanisms</strong></summary>

#### Fields and derived measurements

| Measurement | Recorded fields / derived values |
| --- | --- |
| Identity and timing | Device UUID/name/computer/host metadata, recording session UUID, event sequence/kind, wall-clock milliseconds, continuous callback clock; native source clock on input events |
| Foreground app/window | App name, bundle ID, executable path, PID, focused title/document, role/subrole, session-local focus-generation window token (not a persistent physical-window ID), main window title for nonstandard windows, active/idle state, accessibility/source/quality/error flags |
| Keyboard | Down/up and modifier transitions, physical key code, flags and before/after modifier flags, repeat, keyboard type, target PID, event-source PID/state, pairing status, paired down timestamp and hold duration; clock fallback markers |
| Pointer and buttons | Sampled movement/drag position, event type, coalesced observation count; button down/up position, button, click count, pressure, source PID/state, native timestamps, pairing/hold metadata |
| Scroll | Horizontal/vertical point deltas, finger phase, momentum phase, position, observation count and timestamps; coalesced, not raw touch contacts |
| Click descriptions | Hit element and up to four ancestors; actionable target; role/subrole/title/description/identifier, URL, DOM id and classes, available actions, displayed static-text labels, first label beneath an unnamed hit element; event/app/window linkage, query times, delay/staleness/PID-match/status flags |
| Typing and input timing (derived) | Typing interval, key hold, double-click gap, click gap/hold, pointer speed/pace, movement duration/distance, scroll speed/interval; counts, means, spread, ranges and applicable duration/distance/weight aggregates |
| Activity summaries (derived) | Foreground duration by app and timeline segments; key/release/repeat/modifier/click/movement/drag/scroll counts; physical-key frequencies, pointer heatmaps and recent paths; selected-range/time-of-day summaries |
| Spotify | State, track/artist/album/ID, position and duration in seconds, app volume (0–100) when present; source, query/sample times and error/retry/status metadata |
| Audio output | Name, UID, transport, sample rate in Hz, alive/running-somewhere flags, volume controls (0–1) and mute flags for available master/channel 1/channel 2; availability/listener/route status |
| Ambient noise (opt-in) | One-second RMS average and peak in dBFS once per minute; built-in microphone only; numeric levels, no audio saved |
| Audio activity | Connected devices, default input/output IDs, per-device running/alive state and stream counts; client PID/bundle and running input/output flags with device IDs (the level meter itself is excluded from external activity change detection) |
| Ambient noise | Explicit opt-in and Microphone permission; one second of actual frames every 60 seconds, engine stopped between bursts. Skips when any other input client is active or unknown; property notifications abort an ongoing reading. Three-second startup/capture timeout. Built-in input selected for this engine only, without global route/rate/gain changes. dBFS is relative to digital full scale, not calibrated sound-pressure dB. Toggle off in menu or Settings; pause/sleep/lock/session/storage gates stop capture |
| Lid angle / screen brightness | Dedicated hinge-sensor angle in whole degrees; built-in display brightness setting in percent (0.1 percentage point resolution), status/source and brightness notification status; no screen pixels or calibrated luminance |
| Ambient light | Lux, sensor name, read status/source and freshness limitation; cached driver value, without changing sensor power or reporting settings |
| Fans | Actual fan RPM by index, count, source and availability; no target/minimum/mode changes |
| Noise control | ANC/Transparency/Adaptive/Off/Unknown, provider/raw mode/status; selected matching Bluetooth output only |
| Wi-Fi / ping | Interface, SSID and availability, RSSI/noise in dBm, transmit rate in Mbps, power state; one ping to 8.8.8.8 per minute, min/mean/max/stddev latency and exit/error status |
| Disk | Home filesystem path, free/total bytes, interval/status/error; startup and local even-hour boundaries |
| Motion | Accelerometer and gyroscope XYZ, sensor usage, sample offsets and anchor clocks; up to 10 Hz per sensor (motion-gated to 1 chunk/60 s when stationary), acceleration in g and angular velocity in degrees/second; collector status/errors |
| Wispr archive | Transcript ID; original/formatted/edited/pasted/server-finalized text; status, app, URL, recording/speech duration, word/correction/dictionary-replacement counts, language/detected language, timezone offset, app version/platform, origin/conversation/command/edit status; normalized time/count/durations and import/update times |
| Recorder health | Start/stop, pause/resume, idle/active, system/display sleep/wake, lock/user-session state, Secure Input, permissions, recording controls, heartbeat, collector/import timing/status, storage failure/recovery and explicit lost-event markers |

#### Exact storage and payload keys

Fields are conditional. Missing, null, unsupported, failed and stale values must
not be treated as zero, success or a continuous measurement. JSON field names
below retain their actual spelling; camelCase window context and snake_case
metadata are different representations.

| Storage / payload | Exact fields |
| --- | --- |
| Monthly `sessions` | `id`, `uuid`, `device_uuid`, `device_name` |
| Monthly `meta` | `key`, `value`; identity keys `device_uuid`, `device_name`, `computer_name`, `local_host_name` |
| Monthly `contexts` | `id`, SHA-256 `digest`, canonical `json`; context JSON keys `app`, `bundleID`, `appPath`, `pid`, `title`, `document`, `role`, `subrole`, `windowToken`, `mainWindowTitle`, `displayID`, `displayBuiltin`, `windowFullscreen`, `windowSizeBucket`, `windowWidthPx`, `windowHeightPx`, `state`, `accessibility` |
| Monthly `events` | `id`, `session_id`, `seq`, `epoch_ms`, `continuous_ns`, `kind`, `pid`, `context_id`, `detail`, `key_code`, `flags`, `is_repeat`, `source_ns` |
| `mouse_events` | `event_id`, `x`, `y`, `event_type`, `button`, `click_count`, `observations`, `scroll_dx`, `scroll_dy`, `scroll_phase`, `momentum_phase` |
| Keyboard `detail` | `event_type`, `keyboard_type`, `source_pid`, `source_state_id`; `event_clock_unmapped` when applicable; modifier `flags_before`, `flags_after`; release `pairing_status`, `down_source_ns`, `hold_ns` |
| Button `detail` | `pressure`, `source_pid`, `source_state_id`, optional `event_clock_unmapped`; release `pairing_status`, `down_source_ns`, `hold_ns`. Movement/scroll clock failures use the plain detail marker `event_clock_unmapped` |
| Kind-13 click description | `status`, `button_phase`, `source_event_kind`, `click_source_ns`, `x`, `y`, `button`, `context_at_click`, `element_pid`, `target_pid_matches`, `query_started_ms`, `query_delay_ms`, `query_completed_ms`, `context_changed_during_query`, `element`, `ancestors`, `target` |
| Each click element/ancestor/target | `role`, `subrole`, `title`, `description`, `identifier`, `url`, `actions`; `text` only for `AXStaticText`; `dom_id` and `dom_classes` (at most eight classes of 64 characters) where the app exposes `AXDOMIdentifier`/`AXDOMClassList` (Chrome, Safari, Electron); `descendant_text` (at most 200 characters) on the hit element only, when it has no title, description or text. At most five elements total, eight actions per element, 512 characters per textual label and 4,096 per link URL |
| Supported URL bundle IDs | `com.google.Chrome`, `com.google.Chrome.canary`, `org.chromium.Chromium`, `com.brave.Browser`, `com.microsoft.edgemac`, `company.thebrowser.Browser`, `com.operasoftware.OperaGX`, `com.apple.Safari`, `org.webkit.nightly.WebKit`; document-only integrations `com.apple.finder`, `com.apple.Preview`; Spotify `com.spotify.client` |
| URL/document and helper `detail` | `app`, `app_path`, `bundle_id`, `pid`, `window_token`, `window_title`, `url`, `url_source`, `url_event`, `document_status`, `document_error`, `document_retry_after_ms`, `document_source_mismatch`, `stale`, `sample_started_ms`, `sample_completed_ms`, `status`, `error`; maps `permission_requests`, `permission_check_ms`, `applescript_ms` keyed by queried bundle ID |
| Spotify wrapper | `spotify`, `spotify_source`, `spotify_status`, `spotify_error`, `spotify_retry_after_ms`, `spotify_query_ms`, `sample_started_ms`, `sample_completed_ms` |
| Nested `spotify` | `state`, `track`, `artist`, `album`, `track_id`, `position_s`, `duration_s`, `volume`. Non-running/stopped or notification observations can contain fewer fields |
| Audio wrapper | `audio`, `sample_started_ms`, `sample_completed_ms` |
| Audio activity wrapper | `audio_activity`, `sample_started_ms`, `sample_completed_ms` (kind 15) |
| Nested `audio_activity` | `status`, `source`, `default_input_id`, `default_output_id`, `devices`, `devices_truncated`, `process_status`, `processes`, `processes_truncated`, `level_meter_pid`, `listener_count` |
| Activity devices / processes | Device keys `device_id`, `name`, `uid`, `transport_code`, `running_somewhere`, `alive`, `input_stream_count`, `output_stream_count`, `sample_rate_hz`; process keys `process_object_id`, `pid`, `bundle_id`, `running_input`, `running_output`, `input_device_ids`, `output_device_ids`. Device/object IDs are local runtime IDs, not durable identities |
| Ambient noise wrapper | `ambient_noise` (kind 6); `status`, `interval_s=60`, `source=built_in_microphone`, `units=dBFS`; successful readings include `started_ms`, `device_uid`, `duration_s=1`, `rms_dbfs`, `peak_dbfs`. Busy/unknown, interrupted or failed captures have status instead of invented levels |
| Display environment wrapper | `lid_angle`, `screen_brightness`, `lid_poll_interval_s=2`, `sample_started_ms`, `sample_completed_ms` (kind 6); lid has `status`, `source=hid_feature_report_1`, optional `degrees`/`io_return`; brightness has `status`, `source=displayservices_get_brightness`, `notifications`, optional `display_id`, `percent` |
| Ambient light wrapper | `ambient_light`, `interval_s=60`, `sample_started_ms`, `sample_completed_ms` (kind 6); nested `status`, `lux`, `sensor`, `source=ioreg_current_lux`, `freshness=driver_timestamp_unavailable` |
| Temperature wrapper | `temperatures`, `temperature_poll_interval_s=30` (kind 6); `status`, `source=smc_read_only`, `chip`, `mapping`, `resolution_c=0.1`, `groups`; each `cpu`/`gpu`/`battery`/`ssd_nand` group has `status`, `sensor_count`, `expected_sensor_count`, `keys`, optional `mean_c`, `max_c` |
| Fan speed wrapper | `fan_speed` alongside ambient light; nested `status`, `source=smc_read_only`, `fan_count`, `fans`; each fan has `index`, `key`, `status`, optional `rpm`. Reads only `FNum` and `F0Ac`/`F1Ac` etc. |
| Nested `audio` | `status`, `route_source`, `name`, `uid`, `transport`, `sample_rate_hz`, `device_alive`, `device_running_somewhere`, `volume_controls`, `mute_controls`, `volume_status`, `mute_status`, `noise_control`, `notifications_status`, `device_property_listener_count` |
| Audio controls / noise | Control map keys `master`, `channel_1`, `channel_2` where supported; noise keys `mode`, `status`, `raw_mode`, `source`. Historic polled audio can use `device_running` instead of the newer `device_running_somewhere` |
| Network `detail` | `interval_s`, `interface`, `ssid`, `ssid_status`, `rssi_dbm`, `noise_dbm`, `transmit_rate_mbps`, `wifi_power_on`, `ping_host`, `ping_exit_status`, `ping_min_ms`, `ping_avg_ms`, `ping_max_ms`, `ping_stddev_ms`, `ping_error` |
| Storage `detail` | `interval_s`, `path`, `status`, `free_bytes`, `total_bytes`, `error` |
| `imu_chunks` | `event_id`, `encoding`, `sample_count`, binary `samples`. Encoding 1: UInt32 microsecond offset, UInt8 sensor usage (3 acceleration / 9 gyro), signed Int32 X/Y/Z; 17 bytes/sample; axes / 65536 give g or degrees/second |
| Wispr import health `detail` | `collector=wispr_history`, `interval_s`, `status`, `scanned`, `changed`, `elapsed_ms`, `archive`, `error` |
| Wispr `history` table | `transcript_id`, `source_timestamp`, `epoch_ms`, `num_words`, `duration_s`, `speech_duration_s`, `payload`, `first_imported_ms`, `updated_ms`; archive `meta` stores `device_uuid`, `device_name`, `source_path` |
| Exact Wispr `payload` allowlist | `transcriptEntityId`, `timestamp`, `asrText`, `formattedText`, `editedText`, `pastedText`, `serverFinalizedText`, `status`, `app`, `url`, `duration`, `speechDuration`, `numWords`, `numWordsCorrected`, `numDictionaryReplacements`, `language`, `detectedLanguage`, `timezoneOffsetMinutes`, `appVersion`, `platform`, `transcriptOrigin`, `conversationId`, `transcriptCommand`, `editedTextStatus` |
| Workspace lifecycle JSON | `event`, `source=nsworkspace_notification`, `pid`, optional `app`, `bundle_id`, `app_path`; events `app_launch`, `app_terminate`, `app_activate`, `app_deactivate` |
| Other lifecycle / heartbeat | Plain-string start/stop/pause/resume/sleep/wake/display/lock/session markers, Secure Input on/off, accessibility/Input Monitoring changes, keyboard/mouse control and input-tap status, `imu:` status, `ingress_dropped:<count>`; heartbeat detail is active/idle or the inactive reason |

#### Local files and derived data beyond sensor observations

Monthly SQLite schema 6 uses local `YYYY-MM.sqlite` files with WAL/SHM sidecars.
`archive_blocks` stores `id`, `group_name`, `first_id`, `last_id`, `first_ms`,
`last_ms`, `row_count`, `raw_size`, `codec`, `sha256`, `payload` for verified lossless
compression; `archive_watermarks(session_id,seq)` and
`archive_maintenance(key,value)` track progress. These are storage metadata, not
additional measurements. Readers reconstruct archived rows before analysis.

The viewer also persists current display geometry (`runtime/display-layout.json`),
cached native application icons (`runtime/app-icons.json`), and derived daily timing
summaries (`runtime/timing-day-cache-v5.json`). `viewer.json` holds local
endpoint/PID/access-token material, and `archive-status.json` tracks compaction
pass diagnostics.

Reader timing metric keys are `key_interval`, `key_hold`, `double_click_interval`,
`click_interval`, `click_hold`, `mouse_speed`, `mouse_pace`, `movement_duration`,
`movement_distance`, `scroll_speed`, `scroll_interval`.

**Explicit exclusions / unknowns:** keyboard-layout translation, clipboard reads,
screenshots, saved microphone/audio waveforms, full AX trees, editable field values,
reliable physical keyboard device IDs, pen tilt/touch-contact geometry, AirPods
in-ear state, general playback from other players, calibrated acoustic sound-pressure
level, and geographic coordinates are not collected. Wispr's `audio`, `builtInAudio`,
screenshot/context/textbox/AX fields, `micDevice`, ASR confidence/latency and
unallowlisted fallback/model fields are not archived. ASR/formatted/pasted/edited
dictation text **is** archived when Wispr is installed, so “no typed text decoding”
must not be read as “no text anywhere.”

Source of truth for this audit: [Record/schema](Sources/DyadCore/Record.swift),
[Database](Sources/DyadCore/Database.swift), [input tap](Sources/Dyad/InputCapture.swift),
[window tracker](Sources/Dyad/WindowTracker.swift),
[collectors](Sources/Dyad/AuxiliaryCollectors.swift),
[helper](Sources/Dyad/MetadataHelper.swift),
[click targets](Sources/Dyad/ClickTargetCollector.swift),
[audio](Sources/Dyad/AudioSnapshot.swift),
[audio activity](Sources/Dyad/AudioActivitySnapshot.swift),
[ambient light](Sources/Dyad/AmbientLightSnapshot.swift),
[fan speeds](Sources/AudioDeviceBridge/FanSpeed.m),
[noise bridge](Sources/AudioDeviceBridge/AudioDeviceBridge.m),
[Spotify snapshot](Sources/Dyad/SpotifySnapshot.swift),
[Spotify notifications](Sources/DyadCore/SpotifyNotification.swift),
[Wispr allowlist](Sources/DyadCore/WisprArchive.swift),
[IMU](Sources/Dyad/IMUCollector.swift),
[system state](Sources/Dyad/SystemStateCollector.swift),
[camera](Sources/Dyad/CameraActivitySnapshot.swift),
[onboarding](Sources/DyadCore/OnboardingModel.swift),
[viewer metrics/support files](viewer/server.py).

</details>
