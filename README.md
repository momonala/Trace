# Trace

Trace is an iOS app for continuous GPS tracking, designed to run indefinitely in the background without killing the battery. It uses CoreMotion to detect movement and only activates full GPS when motion is sustained — skipping GPS entirely during stationary periods. In practice, this cuts battery usage roughly in half compared to constant GPS at the same resolution. Location data is stored locally in CoreData and uploaded in batches to a private server in Overland-compatible GeoJSON format.

Inspired by [Overland](https://github.com/aaronpk/Overland-iOS), but rebuilt from scratch to prioritize long-duration, high-resolution tracking.

---

## How It Works

### Motion-Gated Tracking

The app doesn't run GPS continuously. CoreMotion monitors device activity at all times using its low-power activity API. When sustained motion is detected (walking, running, cycling, or driving), the app switches from low-power significant-location monitoring to continuous high-accuracy GPS. When stationary again for a configurable duration, it drops back down. This avoids burning GPS on false positives like picking up your phone briefly.

### Background Operation

iOS suspends background apps aggressively. To keep the tracking pipeline alive, Trace loops a bundled silent audio file (`Trace/Resources/silence.caf`) via `AVAudioSession`'s `.playback` category, which holds an audio background mode entitlement. This is a well-known technique in location tracking apps not distributed through the App Store. The audio session pauses when the app is foregrounded to avoid unnecessary drain.

### Data Pipeline

GPS points are written to CoreData locally and grouped into per-minute `HourlyFile` batches. Every 60 seconds (when auto-upload is enabled), completed batches are sent to the server's `/dump` endpoint as GeoJSON, up to 4 requests at a time. On success, the batch is marked uploaded but its points stay on the phone for the rest of the day, so the ghost trail can be drawn locally. Uploaded batches from before today are deleted at launch and after each successful upload cycle; batches that never uploaded are kept until they do. Failed uploads are retried on the next cycle.

The map view pulls historical paths from the server's `/coordinates` endpoint and renders them as polylines. Lookback range is configurable.

### Ghost Trail

The ghost trail is built on the phone from today's points in CoreData (local midnight onward, uploaded or not), with no server call. `TodayTrail` (`Trace/Models/TodayTrail.swift`) splits the points into segments at time and distance gaps, drops short segments, and simplifies each with Douglas-Peucker. It repeats the server's processing in incognita's `gps_trips_renderer.py`, constants included, so the trail matches Replay; change both together. The trail rebuilds on launch, on foreground, and at most every 30 seconds while new points arrive with the app open.

After a reinstall the trail starts empty and fills from the next fix; it doesn't backfill from the server.

The ghost trail renders as a semi-transparent orange polyline. On top of it, an animated highlight window (30 points, transparent → fully opaque) sweeps continuously along the path and loops, giving a visual sense of the day's movement sequence and direction.

When historical data is loaded via "Refresh Map", the server paths render as a solid overlay on top of the ghost trail. The two overlays are independent — refreshing does not replace the ghost trail.

### Replay

The **Replay** tab scrubs through a single day's GPS track: pick a date, drag a slider through the hours, and a marker on the map shows where you were at that moment. `DayTrack` (`Trace/Models/DayTrack.swift`) indexes the server's segmented, simplified path so positions between kept vertices are interpolated — but never across a segment boundary, since that would draw a straight line through a coverage gap. Inside a gap the position reports as `.stale` (shown hollow) rather than silently holding the last fix.

### HealthKit Stats

The stats panel shows today's step count, active calories, walking/running distance, and flights climbed. Values come from HealthKit locally (refreshed on foreground and every 10 minutes) and from the server's `/health-data` summary after a successful upload.

Health data is pushed to `/ios-dump` on app foreground, when tapping upload (with a toast when new samples were sent), and automatically every 10 minutes via `HealthSyncManager`. Each scheduled run also refreshes local HealthKit totals and re-fetches the server summary.

Sync is incremental: an `HKAnchoredObjectQuery` per type returns every sample added since the last saved anchor, whatever day it belongs to, so evening steps and late Apple Watch samples still reach the server after midnight. Samples go up in pages of 5,000 and the anchor is saved only after the server accepts a page, so a failed or interrupted sync resumes where it stopped. With no saved anchor (first run or reinstall) the app uploads its full HealthKit history; the server ignores sample UUIDs it already has.

### Motion Stats

A floating **motion stats** button on the Live map (below refresh) fetches today's aggregated GPS activity from the server's `/motion-stats` endpoint and shows it in a dismissible overlay. Tap outside the card to close.

Displayed units:

| Field | Display |
|---|---|
| Distance | km |
| Active time | `HH:MM:SS` |
| Max / avg speed | km/h (converted from m/s) |
| Altitude gain / loss | m |
| Per-activity breakdown | km and `HH:MM:SS` per motion type |

Motion types match CoreMotion and upload payloads: `automotive`, `cycling`, `running`, `walking`, `stationary`, and `unknown`. Each has a consistent emoji in the live stats panel and in the overlay breakdown (`MotionTypeDisplay` in `Trace/Utils/MotionTypeDisplay.swift`).

The server aggregates non-stationary GPS points for the requested calendar day; `stationary` may appear in breakdowns when present in stored data. Types with zero distance and zero time are hidden in the overlay.

### Stats Tab

The Stats tab charts one metric per day above a daily breakdown table. Swipe the chart left or right to page through metrics; the toolbar menu jumps straight to one. Pinch the chart to change the range: spread to zoom in to fewer days, pinch together for more. The range snaps between 1, 7, 14, 30, 90, 180 and 365 days (default 7), with a haptic tick at each stop. While pinching, the chart and table trim the rows already loaded; on release the app fetches the new range, with a spinner in the chart header until it arrives.

Tap a table row to open that day in a half-height sheet: distance and active time, a bar splitting the day's active time by activity, a grid of speed, elevation and health metrics, and per-activity distance and time. Swipe the sheet sideways to step through days. While it's open, the chart highlights the selected day.

### Live Activity

A Lock Screen and Dynamic Island widget shows tracking status, the last GPS fix time and today's health stats. `LiveActivityManager` updates it after each successful heartbeat, every 3 seconds.

Each update expires 60 seconds after its heartbeat. If no newer one arrives, iOS switches the row to "No heartbeat 14:32 (8m)" by itself, so it works when Trace is dead or the phone has no signal. The next heartbeat brings the normal row back.

iOS ends a Live Activity after 8 hours and doesn't let Trace start one from the background. Opening Trace replaces it with a new one on the next successful heartbeat, which restarts the 8 hours. If Trace isn't opened for longer than that, the row can be out of date or missing, and only the heartbeat alerts still work.

### Lock Screen Launcher

A circular Lock Screen widget that opens Trace when tapped. After a force-quit, tapping it relaunches Trace, which restarts tracking, heartbeats and the Live Activity. It shows no tracking status: iOS limits how often widgets refresh, so a status could be out of date.

### Orientation

Only the Live map rotates. Replay, Stats, and Settings are locked to portrait so their tables and
forms never have to lay out in a ~390pt-tall window.

SwiftUI has no per-view orientation API, so the allowed mask lives on `AppDelegate` (UIKit asks it
on every rotation) and `OrientationLock.apply(_:)` pushes into it from `ContentView`'s
`onChange(of: selectedTab)`. Two gotchas:

- The Info.plist orientation keys must still list every orientation used — the delegate can only
  narrow what the plist already allows.
- Setting the mask alone does nothing; the paired `requestGeometryUpdate` is what makes UIKit
  re-evaluate. At launch there is no active scene to request against, so `ContentView` re-applies
  when `scenePhase` becomes `.active`. Drop that and the map tab stays stuck in portrait until you
  switch tabs and back.

In landscape the Live tab folds its stats panel from four labelled rows into two, and the motion
stats overlay lays its metrics out three per row instead of two. Both branch on
`verticalSizeClass == .compact`.

### Heartbeat Alerts

When heartbeats stop, the server pushes a "Trace: heartbeat lost" notification after 1, 5, 10 and 60 minutes, then hourly, each replacing the last. It stays quiet from 23:00 to 06:59. Tapping it opens Trace, which starts tracking again and clears the alert.

Trace sends its push token to the server's `/push-token` endpoint on every launch, and again when you save the API token. The app is development-signed, so the server uses Apple's sandbox push host; a TestFlight build would need the production host and the `production` value for `aps-environment`.

When you're turning the app off on purpose, snooze the alerts with the notification's Snooze buttons (1 h or 8 h) or the moon button on the Live map, which opens a wheel picker for 1 to 24 hours. Both POST to the server's `/snooze` endpoint. After a force-quit, a Snooze button also restarts tracking, because iOS launches the app to handle it. To keep Trace off, snooze with the moon button before quitting.

---

## Settings

| Setting | What it does |
|---|---|
| **Required Motion Duration** | Seconds of sustained motion before GPS activates. Set to 0 for immediate start. Higher values reduce false positives at the cost of missing the first few seconds of a trip. |
| **Minimum Accuracy** | Maximum allowed horizontal accuracy radius in meters. Points outside this threshold are discarded. Tighten in open areas; loosen in dense urban environments where 50m is often the best available. |
| **History Lookback** | Days of historical data to fetch and display on the map. |
| **Auto-Upload** | Enables the 60-second upload timer. Disable to accumulate data locally and upload manually. |
| **API Token** | The server's `TRACE_API_TOKEN`, pasted once and kept in the iOS Keychain (this device only, readable after first unlock so background uploads work). Sent as `Authorization: Bearer <token>` on every request. **Test Connection** calls an authenticated endpoint, so it fails with HTTP 401 when the token is wrong. |

---

## Architecture

The app is built around three singleton service classes, all using Swift's `@Observable` macro and running on `@MainActor`:

- **`LocationManager`** — Owns the CoreMotion and CoreLocation pipelines. Manages the motion state machine, filters points by accuracy, writes `LocationPoint` records to CoreData on a background context, and builds today's ghost trail from local points.
- **`ServerAPIManager`** — Owns the upload queue. Creates per-minute `HourlyFile` batches, marks them uploaded and deletes uploaded batches from before today, manages the auto-upload timer, and sends heartbeats to the server.
- **`HealthManager`** — Queries HealthKit for today's step count, calories, distance, and flights (foreground + 10-minute timer).
- **`HealthSyncManager`** — Uploads raw HealthKit samples to `/ios-dump` on foreground, manual upload, and every 10 minutes; pulls `/health-data` after each scheduled run.
- **`AudioManager`** — Loops the bundled `silence.caf` to hold the audio background mode.

Settings (`minimumAccuracy`, `lookbackDays`, `requiredMotionSeconds`) are persisted to `UserDefaults` via `didSet` and restored on launch.

### Key Files

| File | Role |
|---|---|
| `LocationManager.swift` | Motion detection, GPS pipeline, today's ghost trail fetch |
| `ServerAPIManager.swift` | Upload queue, per-minute file batching, heartbeat |
| `APITokenStore.swift` | Keychain-backed server API token; builds authorized requests |
| `HealthManager.swift` | HealthKit queries for daily activity stats |
| `HealthSyncManager.swift` | Incremental (anchored) health sample upload and 10-minute sync timer |
| `AudioManager.swift` | Silent background audio keep-alive |
| `Persistence.swift` | CoreData stack (`LocationPoint`, `HourlyFile`) |
| `ContentView.swift` | Map view (MapKit polylines, ghost trail overlay, animated highlight), stats panel, motion-stats overlay |
| `MotionTypeDisplay.swift` | Shared motion-type emoji, labels, and sort order for stats UI |
| `AppDelegate.swift` | Starts tracking and push registration at launch; holds the orientation mask |
| `PushManager.swift` | Notification permission, push token upload, Snooze buttons on heartbeat alerts |
| `OrientationLock.swift` | Sets the app delegate's orientation mask; keeps landscape to the Live map tab |
| `ReplayView.swift` / `ReplayMapView.swift` | Replay tab: day picker, hour scrubber, and marker map |
| `DayTrack.swift` | Indexes a day's server path for scrubbing; interpolates within segments, reports `.stale` across gaps |
| `SettingsView.swift` | Configuration UI |
| `LiveActivityManager.swift` | Starts the Live Activity and updates it on each heartbeat |
| `TraceActivityAttributes.swift` | Live Activity data model, compiled into both the app and the widget |
| `TraceLiveActivity.swift` | Lock Screen and Dynamic Island widget UI |
| `TraceLauncherWidget.swift` | Lock Screen button that opens the app |

---

## Data Flow

```mermaid
graph LR
    subgraph ios["📱 iOS - Trace"]
        CM["CoreMotion\n(activity detection)"]
        SM{Motion State Machine}
        SLC["Significant Location\n(low-power standby)"]
        GPS["Continuous GPS\n(high-accuracy)"]
        FILT["Accuracy Filter\n≤ minimumAccuracy m"]
        CD[("CoreData\nLocationPoint")]
        BATCH["Per-minute batches\nHourlyFile"]
        GT[("ghost_trail.json\n(today's path)")]
        HBT["Heartbeat Timer\n(3s interval)"]
        MV["Map View\n(ghost trail + server polylines)"]
        HK["HealthKit\n(steps, kcal, km, flights)"]

        CM --> SM
        SM -- stationary --> SLC
        SM -- "moving ≥ Ns" --> GPS
        SLC -. "wakes on location change" .-> SM
        GPS --> FILT
        FILT --> CD
        FILT --> GT
        CD --> BATCH
        GT --> MV
        HK --> MV
    end

    subgraph server["🖥️ Server - Incognita (Flask)"]
        DUMP["POST /dump"]
        HBE["POST /heartbeat"]
        COORD["GET /coordinates"]
        MSTATS["GET /motion-stats"]
        FS[("GeoJSON Files\nYYYY/MM/DD/HH/")]
        DP["Douglas–Peucker\nSimplification (5m)"]
        WD["Watchdog Thread"]
        PA["Push Alerts\n(1m → 5m → 10m → 1h)"]

        DUMP --> FS
        HBE --> WD
        WD -- "no heartbeat" --> PA
        COORD --> FS
        FS --> DP
    end

    BATCH -- "POST /dump every 60s" --> DUMP
    HBT -- "POST /heartbeat" --> HBE
    MV -- "GET /coordinates?lookback_hours=N" --> COORD
    MV -- "GET /motion-stats?date=today" --> MSTATS
    DP -- "segmented trip paths" --> MV
```

---

## Data Format

Uploads use Overland's GeoJSON feature format:

```json
{
    "type": "Feature",
    "geometry": {
        "type": "Point",
        "coordinates": [13.361912, 52.541819]
    },
    "properties": {
        "speed": 5,
        "motion": ["walking"],
        "timestamp": "2021-11-01T18:06:37Z",
        "altitude": 39,
        "horizontal_accuracy": 35,
        "vertical_accuracy": 16
    }
}
```

`properties.motion` is a one-element array with one of: `automotive`, `cycling`, `running`, `walking`, `stationary`, `unknown` (same strings CoreMotion maps to in `LocationManager`).

---

## Server — Incognita

The companion server is a Flask app in [`incognita/`](incognita/). It receives uploads and writes raw GeoJSON to disk in a date-partitioned directory structure (`YYYY/MM/DD/HH/`). Filenames are derived from a content hash of the first timestamp, last timestamp, and point count — so duplicate uploads from retried batches are silently skipped.

A background watchdog thread monitors the heartbeat endpoint. If no heartbeat arrives within 60 seconds, it pushes an alert to Trace and escalates at 5m, 10m, and 1h intervals until the connection recovers. Alerts are suppressed between 11pm and 7am.

### Endpoints

Every endpoint except the health check requires `Authorization: Bearer <TRACE_API_TOKEN>` and returns HTTP 401 without it.

#### Health check
```http
GET /status
→ {"status": "ok"}
```

#### Upload location data
```http
POST /dump
Content-Type: application/json
Body: {"locations": [<GeoJSON Feature>, ...]}
→ {"result": "ok"}
```

Writes a `.geojson` file to `incognita_raw_data/YYYY/MM/DD/HH/` and updates SQLite. Duplicate payloads (same content hash) are skipped.

#### Fetch location history
```http
GET /coordinates?lookback_hours=24
GET /coordinates?date=2025-01-01
→ {
    "status": "success",
    "count": 412,
    "lookback_hours": 24,
    "paths": [
        [{"timestamp": "...", "latitude": 52.54, "longitude": 13.36}, ...]
    ]
}
```

Exactly one of `lookback_hours` (a window ending now — used by the Live map and ghost trail) or `date` (a single calendar day — used by the Replay tab) is passed; the response echoes back whichever was requested. Reads directly from the raw GeoJSON files. Before returning, paths are segmented (splits on gaps >60s or >100m between points) and simplified using Douglas-Peucker at a 5m tolerance, which typically reduces point count significantly. Each segment is returned as a separate array so the app can render discrete polylines without drawing straight lines across coverage gaps.

#### Heartbeat
```http
POST /heartbeat
→ {"status": "ok"}
```

Resets the watchdog timer. A push alert fires if this goes missing for more than 60 seconds.

#### Snooze alerts
```http
POST /snooze   {"hours": 8}
→ {"status": "ok", "snooze_until": "2025-01-01T20:00:00"}
```

Mutes watchdog alerts for `hours` (1–24) — used when the phone is intentionally going offline so missing heartbeats don't trigger alerts. Alerts are also muted during overnight quiet hours (11pm–7am).

#### Daily motion stats
```http
GET /motion-stats?date=2025-01-01
GET /motion-stats?date=today
```

Aggregates non-stationary GPS points from `geo_data.db` for the given calendar day (`today` = local date). Distance and time use haversine segments between consecutive readings; altitude gain/loss sums positive/negative deltas; speeds use per-row Overland values (m/s).

```json
{
  "date": "2025-01-01",
  "total_km": 12.5,
  "max_speed_m_s": 20.0,
  "avg_speed_m_s": 5.0,
  "time_spent_seconds": 3600.0,
  "altitude_ascended_m": 150.0,
  "altitude_descended_m": 75.0,
  "motion_type": {
    "automotive": { "distance_km": 6.5, "time_seconds": 3000.0 },
    "cycling": { "distance_km": 3.0, "time_seconds": 300.0 },
    "running": { "distance_km": 1.0, "time_seconds": 120.0 },
    "walking": { "distance_km": 2.0, "time_seconds": 200.0 },
    "unknown": { "distance_km": 0.0, "time_seconds": 0.0 }
  }
}
```

The iOS app requests `date=today` when opening the motion-stats overlay.

---

## Requirements

- iOS 18.0+
- Xcode 16+
- Required entitlements: Background Location, Background Audio, HealthKit, Push Notifications
- A self-hosted server implementing the API above
