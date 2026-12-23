# Dyad

A native macOS menu bar activity recorder with a local-first timeline viewer, focus & 3-vector analytics, behavioral workflow coaching, and an unresponded coding-agent inbox.

All data stays on your Mac in local SQLite databases (`~/Library/Application Support/Dyad/`). Nothing is uploaded anywhere.

## Features

- **Native macOS telemetry:** foreground app/window/browser URL capture, keyboard & mouse dynamics (counts & cadence only — never raw keystrokes), ambient sound levels (RMS/peak only — never audio), display/lid/battery/Wi-Fi/network/IMU/Bluetooth ANC context, and optional read-only local archives (Calendar, Chrome History, iPhone Screen Time, Granola, Wispr Flow, Bee).
- **Local-only timeline viewer:** authenticated loopback HTTP server rendered in a native `WKWebView` window with 1h / 1d / 1w / 1mo / 3mo views, focus scoring, typing/mouse dynamics, and 3-vector state analytics (`Flow`, `External / Ship`, `Research / Synthesis`).
- **Floating Focus HUD & Alerts:** real-time focus state, live 3-vector scores, task-aware resume bookmarks, and low-noise drift/thrash alerts.
- **Unresponded Agents Inbox:** tracks completions from Claude Code, Codex, ChatGPT, and Antigravity via the bundled `dyad-agent-stop-hook` (`~/.local/bin/dyad-agent-stop-hook`) with direct reply dispatch back to Ghostty splits and tmux panes.
- **Global Portal Hotkeys (`⌘⇧6–0`) & Workflow Coach:** instant jump shortcuts to your highest-frequency web portals and native apps.

## Build & Install

Dyad requires macOS 13+, Swift 5.9+, Python 3, and a persistent code-signing certificate (ad-hoc signatures reset macOS Accessibility / Input Monitoring grants on every rebuild).

```zsh
# Run tests
swift test
python3 -m unittest discover -s viewer -p 'test_*.py'
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 -m unittest discover -s tools -p 'test_*.py'

# Build signed Dyad.app (auto-selects your single code-signing cert, or pass SIGNING_IDENTITY=...)
./build-app.sh

# Install /Applications/Dyad.app + per-user LaunchAgent (com.dyad.app)
python3 tools/install_dyad.py
```

To stop the LaunchAgent cleanly:

```zsh
launchctl bootout gui/$(id -u)/com.dyad.app
```

## Personalization (`personal.json`)

Dyad ships with generic defaults and zero personal domains, calendars, or hotkeys. To customize your `⌘⇧6–0` global portal hotkeys, Apple Calendar sync allowlist, work/brand focus domains, priority Messages threads, or phone app names, copy [personal.example.json](personal.example.json) to either:

- `~/Library/Application Support/Dyad/personal.json`, or
- `~/.config/dyad/personal.json`

(You can also override the path via `DYAD_PERSONAL_CONFIG=/path/to/personal.json` and the data directory via `DYAD_DATA_DIR=/path/to/dir`.)

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for storage schema, archive codec, collector scheduling, and privacy boundaries.

## Measurement Inventory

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
| Ambient noise | Explicit opt-in and Microphone permission; one second of actual frames every 60 seconds, engine stopped between bursts | Skip when any other input client is active or unknown; property notifications abort an ongoing reading. Three-second startup/capture timeout. Built-in input selected for this engine only, without global route/rate/gain changes. dBFS is relative to digital full scale, not calibrated sound-pressure dB. Toggle off in menu or Settings; pause/sleep/lock/session/storage gates stop capture |
| Lid angle / screen brightness | Dedicated hinge-sensor angle in whole degrees; built-in display brightness setting in percent (0.1 percentage point resolution), status/source and brightness notification status; no screen pixels or calibrated luminance |
| Ambient light | Lux, sensor name, read status/source and freshness limitation; cached driver value, without changing sensor power or reporting settings |
| Fans | Actual fan RPM by index, count, source and availability; no target/minimum/mode changes |
| Noise control | ANC/Transparency/Adaptive/Off/Unknown, provider/raw mode/status; selected matching Bluetooth output only |
| Wi-Fi / ping | Interface, SSID and availability, RSSI/noise in dBm, transmit rate in Mbps, power state; one ping to 8.8.8.8 per minute, min/mean/max/stddev latency and exit/error status |
| Disk | Home filesystem path, free/total bytes, interval/status/error; startup and local even-hour boundaries |
| Motion | Accelerometer and gyroscope XYZ, sensor usage, sample offsets and anchor clocks; up to 10 Hz per sensor, acceleration in g and angular velocity in degrees/second; collector status/errors |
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
| Display environment wrapper | `lid_angle`, `screen_brightness`, `lid_poll_interval_s=1`, `sample_started_ms`, `sample_completed_ms` (kind 6); lid has `status`, `source=hid_feature_report_1`, optional `degrees`/`io_return`; brightness has `status`, `source=displayservices_get_brightness`, `notifications`, optional `display_id`, `percent` |
| Ambient light wrapper | `ambient_light`, `interval_s=60`, `sample_started_ms`, `sample_completed_ms` (kind 6); nested `status`, `lux`, `sensor`, `source=ioreg_current_lux`, `freshness=driver_timestamp_unavailable` |
| Temperature wrapper | `temperatures`, `temperature_poll_interval_s=5` (kind 6); `status`, `source=smc_read_only`, `chip`, `mapping`, `resolution_c=0.1`, `groups`; each `cpu`/`gpu`/`battery`/`ssd_nand` group has `status`, `sensor_count`, `expected_sensor_count`, `keys`, optional `mean_c`, `max_c` |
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

Historical imports have their own `legacy_sources` / `legacy_flags` and may retain
`appNormalized`, collector fields from earlier versions, and reserved kind-7
battery rows. Battery collection is currently disabled. Imported window rows are
not historic key or motion capture. The current event kind map is documented in
[Inspect and export](#inspect-and-export).

#### How each measurement is collected

| Collector | Mechanism / cadence | Gates and interpretation |
| --- | --- | --- |
| Apps/windows | `NSWorkspace` activation/lifecycle notifications, AX app/window subscriptions and foreground reads; immediate title notification reads, one 500 ms retry for empty/failed title; 1-second recovery for document providers/partial AX, 30-second reconciliation for fully observed other apps | Accessibility controls AX metadata; background windows/tabs are not comprehensively scanned. Window tokens are observation identities, not stable OS window IDs |
| URLs / Finder / Preview | Persistent helper using bounded, read-only AppleScript to running supported apps; AX document notifications can supply transitions; Chromium focused AX document wins over disagreeing AppleScript front-window URL | Automation preflights/explicit permission retry; stale foreground samples cannot advance the URL timeline. Change filter omits unchanged `url`; `url_event=changed` marks transitions |
| Keys / mouse / scroll | Global, listen-only Quartz event tap; source event timestamp plus callback clocks; down/up pairing only within uninterrupted capture; final pointer position coalesced to up to 20 Hz, scroll deltas summed with phase boundaries over up to about 50 ms | Input Monitoring and toggles required; Secure Input checked on each callback. Physical key positions are not decoded characters, text-field contents or proof of text entry |
| Click targets | One asynchronous accessibility hit test at release; hit element plus up to four ancestors; nearest actionable target; for an unnamed hit element, a breadth-first search of at most 12 descendants (three levels, six children per node) for the first title, description or static text; no editable `AXValue` read, and no descendant search inside or beneath a text field, text area or combo box | Accessibility and mouse gates; queue cap 16, reject start delays >=250 ms, total query deadline ~250 ms and per-call AX timeout 50 ms. Element can change after the click; status/staleness/PID match remain explicit |
| Notification banners | Read-only AX window-created/layout/destroyed callbacks from `com.apple.notificationcenterui`; event bursts coalesced for 50 ms; bounded background tree scan | Separate “Record notification banners (time + app)” toggle, default on. Existing Accessibility permission required; no new permission prompt. Known banner subroles and display-intersecting bounds only; desktop widgets and focused Notification Center history excluded. Metadata `notification_banners` records `appeared`, `updated`, `disappeared`, `already_visible` and collector status. Origin is saved in `app` and `bundle_id` when the leading AX app label matches a running or installed app. Installed app names/aliases are indexed once at startup, with workspace launch events adding new apps; no recurring catalog scan. Ambiguous or unknown labels stay unknown. Browser source apps are recorded; a website or sender is not inferred from message text. Message descriptions are hashed in memory for change detection; descriptions, titles, bodies and fingerprints are never saved by this collector. AX element identity/updates are not stable notification IDs or proof of delivery, reading, dismissal or causation of a task switch. No notification database, screenshots, UI actions or recurring banner poll; the existing five-second gate/permission tick reconnects after restarts/permission changes. macOS AX changes and missing callbacks can cause omissions |
| Spotify | `com.spotify.client.PlaybackStateChanged`; PID-addressed read-only Apple Events at initial/resume/recovery reads, app launch/quit or explicit retry; eight snapshot fields share a two-second deadline | No Spotify account token, app launch/control or continuous position/volume poll. Transient failures retry after 30 s; consent failures after five minutes. Undocumented notifications/Connect can omit transitions |
| System output / volume | CoreAudio default-output/devices property listeners and selected-device sample-rate/alive/running/volume/mute listeners; startup/resume snapshot | Available master and conventional channels 1/2 only; default output can differ from an app route/Connect device. Running-somewhere is not a music classifier |
| Audio activity | Device/process topology and running input/output CoreAudio listeners; startup/resume snapshot; bursts coalesced for 50 ms | Read-only properties; missing process APIs on older macOS remain unavailable. Running device does not distinguish input/output; client flags do. No audio stream or microphone permission |
| Lid angle / screen brightness | Dedicated Apple HID sensor (page `0x20`, usage `0x8A`) feature report 1 at 1 Hz; built-in brightness via private DisplayServices getter/change notifications | Shared lid read access without sensor power/rate writes. Brightness notification bursts coalesced at 100 ms; 5-second recovery check shares the lid timer, 1-second fallback if notifications unavailable. Changed values and 60-second confirmations only. Both stop on pause/sleep/lock/inactive session/storage failure; external monitor brightness is not inferred |
| Ambient light | Existing `CurrentLux` property via IOKit; startup / each clock minute alongside network scheduling | Never opens HID or changes power/rate settings. Driver timestamp is unavailable: observation time is not proof of a fresh sensor sample. Missing/invalid values stay unavailable |
| Temperatures | M5-family CPU/GPU key mappings and Apple Silicon battery/NAND keys from Stats; read SMC key metadata/value at startup/resume and every five seconds | Mean/max of available mapped sensors, not an inferred package temperature. Missing/invalid/nonfinite/zero/>150°C readings are excluded with partial/unavailable status and counts. Unmapped CPU generations remain unsupported. 0.1°C collection resolution; SMC reads share the fan connection, without thermal/fan-control writes |
| Fans | SMC read-key-info/read-value commands for fan count and actual speed, on the same minute schedule as light | Undocumented ABI; unavailable/partial reads explicit. No SMC writes or fan-control commands |
| Noise mode | Matching Bluetooth peer address from output UID; runtime-checked private CoreBluetooth `listeningMode` read and KVO; startup/resume / provider changes | Public Bluetooth authorization first. Unknown, denied, unrecognized or route-changed readings stay unknown. No noise-control writes, microphone recording or in-ear detection |
| Wi-Fi / ping | CoreWLAN active interface read and one `ping -n -c 1 -t 1 8.8.8.8` at startup / each clock minute | Location permission needed for SSID; no geographic coordinates. Wi-Fi `noise_dbm` is radio noise, not ambient acoustic noise. A single-packet min/mean/max/stddev is not a multi-packet quality estimate |
| Disk | Foundation filesystem attributes for home volume at startup and local even two-hour boundaries | Capacity snapshot, not file contents, per-app disk use or every filesystem change |
| IMU | `AppleSPUHIDDevice` accelerometer/gyro reports, requested and rate-limited to 10 Hz per sensor, about one second per packed chunk | Hardware/OS-dependent private interface; callback offsets, not hardware sample timestamps; no inferred orientation. Motion toggle, inactivity, Secure Input and storage-error gates |
| Wispr | Read-only SQLite query of allowlisted scalar `History` columns, including live WAL; startup and every four hours, with five-minute error retry and ten-second import budget; upsert changed IDs/late edits, never mirror deletions | Existing Wispr-saved data, not a new microphone recording. Only this table/allowlist is archived; notes/meetings/Flow Lens/Polish and other Wispr tables are not included |
| Recorder health | Five-second state/permission tick, approximately 60-second heartbeat, explicit notifications/input gates and writer queue accounting | Best-effort OS observation timestamps. Deduplication, coalescing, dropped events, stale reads, provider errors and storage failures mean counts are observations, not assumed continuous coverage |

**Gate differences:** pause, system/display sleep, lock, inactive user session and
storage failure gate the collectors. Secure Input pauses keys, mouse/click targets
and motion; app/window/URL, Spotify, audio, Wi-Fi/disk and Wispr metadata are not
stopped merely by Secure Input. Idle stops counted foreground usage after ten
minutes without observed input; it is not an auxiliary-collector or motion gate.
An already-running Wispr import may finish while the UI is paused; no new due job
is started until collection is allowed again. Raw events remain independent of
reader-side game/typing exclusions and “Hide control keys” display settings.

#### Local files and derived data beyond sensor observations

Monthly SQLite schema 6 uses local `YYYY-MM.sqlite` files with WAL/SHM sidecars.
`archive_blocks` stores `id`, `group_name`, `first_id`, `last_id`, `first_ms`,
`last_ms`, `row_count`, `raw_size`, `codec`, `sha256`, `payload` for verified lossless
compression; `archive_watermarks(session_id,seq)` and
`archive_maintenance(key,value)` track progress. These are storage metadata, not
additional measurements. Readers reconstruct archived rows before analysis.

The viewer also persists current display geometry, not screen pixels:
`runtime/display-layout.json` contains `captured_at`, then display `id`, `name`,
`main`, `x`, `y`, `width`, `height`. It refreshes only when the viewer opens or the
screen arrangement changes. `runtime/app-icons.json` caches native application
icons; `runtime/timing-day-cache-v5.json` caches derived daily timing summaries.
Viewer `viewer.json` holds local endpoint/PID/access-token material, not a usage
measurement. `archive-status.json` contains `format`, `block_rows`, `files`, `success`,
`incomplete`, optional `skipped`, and `completed_at`, `wall_s` / `cpu_s`; per-file entries carry
`month`, `rows`, `blocks`, `payload_bytes`, `groups` (per-group `rows`/`cpu_s`),
optional `compacted` and `error`. Launchd stdout/stderr and import/comparison
reports can retain error/status/timing/path diagnostics. Preferences preserve
recording toggles, icon visibility, day start, mouse-game filtering, preferred
device name and fallback identity. Viewer local/session storage also retains display preferences (day start, control-key visibility, timing smoothing/uncertainty) and its temporary local access token. Writer/maintenance lock files are coordination
artifacts. These support files are distinct from the recorded event history.

Reader timing metric keys are `key_interval`, `key_hold`, `double_click_interval`,
`click_interval`, `click_hold`, `mouse_speed`, `mouse_pace`, `movement_duration`,
`movement_distance`, `scroll_speed`, `scroll_interval`. They use sampled event
clocks and counts, not a continuously sampled speed sensor. `key_interval` is a
candidate typing proxy; no collector records typed-word count, typing accuracy,
editable-field focus at every key, acoustic speech rate or listening sound level.

**Explicit exclusions / unknowns:** keyboard-layout translation, clipboard reads,
screenshots, saved microphone/audio waveforms, full AX trees, editable field values,
reliable physical keyboard device IDs, pen tilt/touch-contact geometry, AirPods
in-ear state, general playback from other players, calibrated acoustic sound-pressure level, CPU or
battery-energy history, and geographic coordinates are not collected. Wispr's
`audio`, `builtInAudio`, screenshot/context/textbox/AX fields, `micDevice`, ASR
confidence/latency and unallowlisted fallback/model fields are not archived, even
if Wispr's own database has them. ASR/formatted/pasted/edited dictation text **is**
archived, so “no typed text decoding” must not be read as “no text anywhere.”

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
[viewer metrics/support files](viewer/server.py).

</details>
