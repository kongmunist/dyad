# Architecture and repository audit

The largest improvement is to replace repeated sampling with observations of changes. Keep the recorder small and native; put queries, compression, and reporting outside it.

## Findings in this repository

The current `scripts/logger.scpt` was inspected by decompiling it with `osadecompile`. The shell launcher and Python parsers were also reviewed. No existing general-purpose keylogger was found in the source inspected; keyboard recording here is a new implementation.

- Each active loop invokes Perl for time, `ioreg` pipelines for lid/idle state, potentially `pmset`, System Events, and application-specific AppleScripts. A one-second delay follows the work, so the actual cadence is slower and variable.
- The loop writes application/window information repeatedly, even when nothing changes. Spotify progress changes on every sample, undermining naive whole-record deduplication.
- The fractional timestamp is sampled before metadata gathering, while its calendar-time portion is sampled later. They can straddle seconds or dates; combining them does not recover the observation time.
- The lid check produces shell text but compares it to a Boolean. The loop's lid branch refers to `checkUserActive` instead of the returned `userActive` value. Spotify playing returns active before checking the lid. These are unreliable boundaries for duration analysis.
- Titles/URLs have commas and newlines deleted to fit the CSV-like format. That loses original metadata. Missing-window/error paths also produce different field counts.
- Chrome Canary/Chromium branches still query `Google Chrome`, potentially recording another browser's URL.
- `launchLogger.sh` depends on the caller's current directory and restarts immediately after an error, without backoff.
- The existing parsers load full files into memory, infer duration from sample cadence, and handle malformed records heuristically. `findtimeusage.py` counts occurrences and divides by 60; that cannot accurately represent variable sampling or gaps.

File-stat inventory at review time: `logs/` contains 1,064 files totaling 3,405,870,452 bytes; `logs2022.1.9_2023.10.6/` contains 593 totaling 1,749,102,822 bytes. Combined: **5.155 GB**, excluding ZIP archives and other datasets. These are per-file averages around 3 MB, not a measurement of distinct calendar-day coverage. Historical contents and existing working-tree changes were preserved.

## Implemented pipeline

```
NSWorkspace activation / session / display events
    + AXObserver for only the foreground app and window
    + 5-second state tick / 1-second fallback while collecting
           → changed context + lifecycle records ───┐
                                                  │
Opt-in shared listen-only CGEvent tap, dedicated thread   ├→ bounded ingress
           → physical key/modifier + sampled mouse records ───────┘       ↓
                                                  serial utility writer
                                                  SQLite UTC-month files
                                                          ↓
                                                  offline export / backup
```

An app activation gets an immediate app-only record using the app carried by the notification. A later AX read supplies the window metadata. The tracker rechecks the frontmost PID before accepting that metadata. It reads title notifications immediately and coalesces other AX bursts for 75 ms, observes a single window, and marks unavailable attributes or partial notification support. A 50 ms timeout applies to each AX IPC operation; multiple operations can still accumulate more delay. Reconciliation recovers eventual state when notifications are missing, at the cost of missing short-lived changes between checks.

Keyboard callbacks copy only small event fields, check capture eligibility, enqueue under a short memory lock, and return the event unchanged. There are no shell calls, accessibility queries, JSON encoding, disk writes, or synchronous main-thread dispatches in this callback. The tap is listen-only and uses its own run loop. Tap disablement produces a gap/status record and an attempted re-enable. Permission revocation is checked on the state tick. Disabling keyboard capture removes the tap; it is not installed by default.

NSWorkspace notifications and AXObserver callbacks are the native event sources Apple exposes for these purposes. Their delivery remains asynchronous; the recorder cannot promise every transient title or exact application-switch time. [Apple NSWorkspace activation documentation](https://developer.apple.com/documentation/appkit/nsworkspace/didactivateapplicationnotification), [AXObserverCreate](https://developer.apple.com/documentation/applicationservices/1460133-axobservercreate), [AX messaging timeouts](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout).

## Time and continuity

There are three distinct notions of time:

1. `epoch_ms`: Unix wall time for human lookup. It can jump with clock corrections. For keys it is estimated from callback wall time minus Quartz delivery delay.
2. `continuous_ns`: callback observation time from `mach_continuous_time`, converted to nanoseconds. It includes sleep. Use differences within a session when measuring elapsed observation time.
3. Key `source_ns`: the unmodified Quartz timestamp. Apple defines it as nanoseconds since startup. It is retained separately, not silently substituted for the continuous clock. The epoch mapping uses a contemporaneous `mach_absolute_time` reading; negative or implausibly large delivery delays produce `event_clock_unmapped`. [Apple CGEventTimestamp](https://developer.apple.com/documentation/coregraphics/cgeventtimestamp).

A recording-session UUID and sequence number provide stable identity independent of clock jumps, restart, and monthly rotation. Sequence gaps and explicit drop counts expose queue loss. Retries may replay a batch across multiple files, so unique `(session_id, seq)` constraints make those inserts idempotent. A heartbeat confirms that the recorder was alive; it does not prove every intervening input was delivered. Neither a crash nor an OS event source failure has a perfectly known endpoint.

Sleep, display state, session state, pause, and Secure Input are separate gates so an out-of-order display wake does not undo a system sleep. Lock-state notifications supplement screen/session events; their delivery and the supplemental session dictionary fields should be validated on the target macOS version. Idle is independent of app identity and does not imply absence. Background music does not automatically make every second active.

## Storage tradeoffs

SQLite provides crash-consistent transactions, typed timestamps, range queries, and easy inspection using system tooling. CSV lacks these properties; a separate database server would add a service to maintain. Repeated context JSON is interned by a SHA-256 index, avoiding a second full copy of every title in a unique-text index. Keys reference a session and contain fixed numeric fields, with no repeated app name or title.

There is one writer connection. WAL allows readers alongside recording; FULL synchronization is amortized over batches of up to the queued work, triggered at 256 events or approximately two seconds. Choosing NORMAL would reduce synchronization but permit additional loss of committed transactions after a power failure. This implementation favors FULL. WAL checkpointing targets about 256 pages; a long-lived reader can keep the WAL larger. The database page cache is approximately 2 MiB and the context lookup cache holds 256 entries. [SQLite WAL](https://www.sqlite.org/wal.html), [SQLite synchronous modes](https://sqlite.org/pragma.html#pragma_synchronous).

Ingress has both an 8,192-event limit and an 8 MiB accounting budget (256 bytes per event plus payload UTF-8 bytes); these are accounting bounds, not exact RSS measurements. There can additionally be an in-flight/failed batch of similar size, plus small bookkeeping. New events are rejected during persistent failure. Retry keeps ingress closed until the failed batch has committed, preventing repeated failures from growing memory indefinitely. A low-space check pauses writes near a 256 MiB floor. No automatic age or size deletion is enabled because long-term retention is the user's goal.

UTC-month partitions keep backup, restore, and eventual removal granular. Clock reversal can reopen an older partition. Old files therefore should be considered immutable only while the recorder is stopped or after a deliberate snapshot, not solely because their filename names a past month.

Compression runs only in the backup tool, not once per keystroke. It snapshots through SQLite's backup API, checks integrity, compresses, and verifies the result before publication. Copying only a live `.sqlite` file can omit committed WAL data. The app writes outside Dropbox; only consistent closed snapshots should be synchronized. Backups duplicate data until the owner chooses to remove older local partitions. [SQLite backup API](https://www.sqlite.org/backup.html).

## Capacity and performance evidence

The synthetic fixture writes 25,600 numeric key records in 100 transactions, using realistic large clock values and PID widths. Its measured file size is about **82 bytes per event**, including indexes and schema overhead. This projects to approximately:

| Key/modifier events per day | Uncompressed storage per year |
| --- | --- |
| 20,000 | 0.60 GB |
| 50,000 | 1.50 GB |
| 100,000 | 3.0 GB |

These are projections, not measured personal typing rates. Add context metadata, lifecycle events, WAL headroom, and any retained backup copies. Modifier transitions and autorepeat count as events. The earlier smaller-integer fixture measured about 73 bytes/event; the larger-clock fixture is more representative. Compression ratio depends on real data and has not been projected.

At 1,000 distinct window observations/day, a hypothetical 500-byte context plus a roughly 100-byte event is about 219 MB/year before index/page overhead. Highly dynamic titles can dominate the metadata rate. Measure actual changes/day rather than assuming the legacy 1 Hz rate remains necessary.

Synthetic transaction timing is only a storage smoke test. Short process-CPU observations are recorded in TRIAL.md; there is no controlled idle/power benchmark or measurement of OS callback latency or keystroke delivery completeness. The source eliminates repeated per-second process launches using a persistent AppleScript helper and stores window context only on change. The one-second foreground/URL fallback remains. Listening uses native notifications and does not perform periodic hardware or Spotify queries. Network ping starts one process per minute. The viewer is a separate local process and only queries while visible.

## Deliberate boundaries and extensions

This version does not translate key codes to text or capture key-up events. Translation would require recording keyboard layout changes and handling dead keys, composition, and IMEs; it cannot safely infer text from a US key-code table. Native timestamps plus codes/flags fulfill physical-key timing without putting expensive translation in the capture path.

Browser URLs and initial/recovery Spotify snapshots use a persistent subprocess running the same signed executable in metadata-helper mode. Each Apple Event has a two-second timeout and provider errors retain their backoff; the parent has a 30-second request watchdog. A worker reads stdin and main processes Apple Events while its run loop stays available. A continuously draining utility reader preserves split and coalesced JSON lines (128 KiB frame cap), dispatching unsolicited audio events separately from outstanding URL replies. CoreAudio property listeners and private CoreBluetooth listeningMode KVO emit audio observations; Spotify distributed notifications provide playback fields directly to the recorder. These listeners are gated by collection eligibility and resume with fresh snapshots. Listening events use kind 15 and a partial time index; legacy kind-6 music/audio data remains readable. The viewer queries sparse listening state independently of its bounded URL/context metadata tail. The old one-second song-position sampling and minute listening confirmations are removed.

CoreWLAN and a one-packet ping run each minute on a separate utility queue. Disk capacity runs at the original local even two-hour boundaries. JSON sanitization turns non-finite native telemetry values into null before serialization (CoreWLAN can return NaN). Battery collection is disabled at the user's request.

The local viewer reads SQLite in bounded ranges with short-lived read-only connections. It derives intervals from contexts, lifecycle boundaries and heartbeat coverage, marks the live tail provisional, and serves daily input aggregates plus at most 150 recent key/button events through the same authenticated local API. Physical key labels come from the macOS SDK, not text reconstruction. Heatmap cells, recent path segments and event arrays are bounded; totals include the whole selected range. An authenticated loopback HTTP service uses an assigned free port and starts only when the native NSWindow/WKWebView timeline opens. Closing the window releases WebKit and stops the server; a parent watchdog also stops it if the recorder crashes. Recorder startup never opens a browser. The offline parity tool compares overlapping legacy records and new metadata using time tolerances and records unexercised fields separately from passes.

Bounds, screen IDs, full accessibility trees, clipboard data, screenshots, and full-rate mouse movement are excluded from the core record. They have very different update rates, permission requirements, and storage costs. Add a field only when its intended query justifies its capture cost.

Legacy logs remain an independent historical dataset. A future migration should stream records into a separate import namespace, record the assumed original timezone explicitly, preserve ambiguous rows and source offsets, and report malformed records. Lost punctuation and inaccurate legacy timestamps cannot be reconstructed. The existing archives were not rewritten or silently treated as exact event history.

## Hotkey layer

The recorder stays passive. `tools/hotkey_plan.py` plans outside it from the logs, the previous plan and the run log; the recorder only registers four Carbon hotkeys when `hotkeysEnabled` is set and shows the result. Each press runs `--run-hotkey` in a `BoundedChildProcess`, the same containment used for ambient noise, so replaying actions in other apps cannot block the writer or the input tap. Plan, overrides and run log are plain files under `hotkeys/`; nothing about a run is written to the event database. The planner and the runner share one definition of a scope name and of a target's identity (`HotkeyMatching` mirrors `top_actions.py`), which is what lets a count in the logs become an element on screen.

## Mouse extension

Keyboard and mouse use one listen-only Quartz tap. Movement updates an in-memory latest-point buffer on its worker run loop. A one-shot 50 ms timer emits that point, including its original timestamps and coalesced-observation count; an idle mouse has no timer. Button down/up events flush a pending point and bypass the movement limiter. All numeric mouse fields are persisted on the writer queue in a schema-2 child table, in the same transaction as the event, with retries joined by session/sequence identity. No per-movement JSON encoding or database work runs in the input callback.

[Apple documents global mouse coordinates](https://developer.apple.com/documentation/coregraphics/cgevent/location?language=objc) and [single/double/triple click counts](https://developer.apple.com/documentation/coregraphics/cgeventfield/mouseeventclickstate). Native delivered timestamps remain separate from callback observation time; sampled points are not a promise of complete hardware-event delivery.

### Verified archival blocks (schema 6)

The raw writer keeps its normal flush cadence. `ArchiveMaintenance` launches a
bundled, low-priority Python worker approximately every 12 hours while awake.
The worker owns a separate SQLite connection and a per-device advisory lock;
compression and round-trip verification happen outside the write transaction.
Each bounded block replacement compares its original rows again, inserts the
versioned/checksummed block, deletes exactly those rows and children, and updates
session retry watermarks atomically. A raw maximum-ID anchor prevents rowid reuse.
`Database.append` consults the watermarks to preserve retry idempotency after
archival. Active files reuse freed pages; only closed months are VACUUMed once.

The signed app bundles its own BSD-licensed Zstd 1.5.7 dynamic library and native
byte/sensor shuffling functions. The stable `ATB1` column frame preserves all
values, nulls, numeric bits, UTF-8 bytes, sensor order and original IMU chunk
boundaries; blocks use `zstd19-byte-v1` and at most 1,024 records. Readers reject
unknown formats, excess sizes and failed checksums. Raw observations are already
committed before they become candidates (at least one hour old).

`viewer/archive_storage.py` supplies compatible temporary read relations for
raw plus archived rows. Viewer requests bound the reconstructed input range and
restore the exact metadata/URL tails they query. Raw schema 1–5 reading is
unchanged. Export, stats, parity and timing plots use the same reader. Direct
SQLite clients must opt into that reader to include compressed history.
