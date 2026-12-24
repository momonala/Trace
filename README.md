# Trace

Trace is a personal iOS app that records GPS all day without draining the battery, and uploads it to a private server, [Incognita](https://github.com/momonala/incognita). It only runs full GPS while you're moving. It's inspired by [Overland](https://github.com/aaronpk/Overland-iOS) and uploads in the same format.

## Quick start

You need Xcode with the iOS 26 SDK, a paid Apple Developer account (for push notifications), and a running Incognita server.

1. Set `baseURL` in `Trace/Services/ServerAPIManager.swift` to your server.
2. Build and install on the iPhone. The script is a wrapper around the separate iOS-App-Deploy project; without it, open `Trace.xcodeproj` and run the `Trace` scheme.
   ```bash
   ./scripts/deploy.sh
   ```
3. Open Trace and allow location (Always), motion, health and notifications.
4. In Settings, paste the server's `TRACE_API_TOKEN` as the API token and tap **Test Connection**.

## How it works

```mermaid
graph LR
    subgraph ios["iPhone: Trace"]
        CM["CoreMotion"] --> SM{"Moving?"}
        SM -- no --> SLC["Significant location changes"]
        SM -- yes --> GPS["Continuous GPS"]
        GPS --> CD[("CoreData")]
        CD --> GT["Ghost trail"]
        HK["HealthKit"]
        HB["Heartbeat"] --> LA["Live Activity"]
    end
    subgraph server["Incognita"]
        API["Data API"]
        WD["Watchdog"]
    end
    CD -- GPS points --> API
    HK -- health samples --> API
    API -- "past paths, daily stats" --> UI["Live, Replay and Stats tabs"]
    HB --> WD
    WD -- "push alert when heartbeats stop" --> UI
```

### Tracking

CoreMotion watches for movement at low power. When movement lasts long enough, Trace switches from significant location changes to continuous GPS, and back again when you stop. Picking up the phone briefly doesn't start GPS.

iOS suspends background apps, so Trace loops a silent audio file to stay alive while it's off screen. The App Store wouldn't accept this.

### Uploads

Points are saved in CoreData and uploaded in batches. A batch that fails to upload is kept and retried. Uploaded points stay on the phone until the next day, because the ghost trail is drawn from them.

HealthKit samples upload incrementally: each sync sends everything added since the last one the server accepted, including late Apple Watch samples from earlier days. After a reinstall, Trace uploads the full history again and the server skips what it already has.

### Ghost trail

The Live map draws today's path from the points on the phone, without calling the server. `TodayTrail` repeats the segmenting and simplifying in Incognita's `gps_trips_renderer.py` so the trail matches Replay. Change both together, constants included.

After a reinstall the trail starts empty; it doesn't backfill from the server.

### Replay

Replay shows where you were at any time of a chosen day. It estimates positions between points in the same segment, but never across a gap in coverage. Inside a gap the marker is hollow.

### Live Activity

Trace updates the Live Activity on every GPS fix, heartbeat, health refresh, and start or stop of tracking. Each update expires shortly after the last successful heartbeat. When it does, iOS switches to a lost-heartbeat message by itself, even if Trace is dead or the phone has no signal. The expiry should match the first alert in Incognita's `ALERT_SCHEDULE_SEC`.

Health totals refresh every minute, in the background too, and right after you unlock the phone. iOS blocks HealthKit while the phone is locked, so the totals pause until then.

While alerts are snoozed, the Live Activity shows the snooze's end time and time left next to the health totals, unless Trace is tracking. If Trace quits while tracking, the time left replaces the tracking row but can't change again when the snooze ends, because iOS allows one scheduled change per update. A snooze that outlasts the 8-hour limit below can leave the row out of date or missing.

iOS ends a Live Activity after 8 hours and doesn't let Trace start one from the background. Opening Trace starts a new one once a heartbeat gets through.

### Heartbeat alerts

When heartbeats stop, Incognita's watchdog shows one push notification and silently updates its downtime every minute, with a sound at a few set times. It sets the schedule, quiet hours and wording. Trace removes the notification when a heartbeat gets through.

- **Snooze:** use the notification's buttons or the moon button on the Live map. After a force-quit, the notification's buttons also restart tracking, because iOS launches Trace to handle them. To keep Trace off, snooze from the map before quitting. The Lock Screen button shows a Zzz icon until the snooze ends.
- **Push host:** Trace is development-signed, so Incognita uses Apple's sandbox push host. A TestFlight build needs the production host and `aps-environment` set to `production`.

### Orientation

Only the Live map rotates. `OrientationLock` narrows the orientations allowed in `Trace-Info.plist`, so the plist must list every one in use. `ContentView` applies the lock again when the app becomes active; without that, the map stays in portrait after launch until you switch tabs.

## Configuration

| Setting | Where |
|---|---|
| Server URL | `baseURL` in `Trace/Services/ServerAPIManager.swift` |
| API token | Settings tab; stored in the iOS Keychain on this device only |
| Tracking, map and upload options | Settings tab; stored in `UserDefaults` |

The server's endpoints and payloads are in [Incognita's README](https://github.com/momonala/incognita#api-endpoints).

## Project structure

| Path | Purpose |
|---|---|
| `Trace/Services/` | Tracking, uploads, heartbeats, HealthKit, push and the Live Activity |
| `Trace/Models/` | Data types, plus path processing for the ghost trail and Replay |
| `Trace/ContentView.swift` | The Live map and the tab bar |
| `Trace/Views/` | The Replay, Stats and Settings tabs |
| `TraceWidgets/` | Lock Screen button and Live Activity design |

`TraceActivityAttributes.swift` and `SnoozeStore.swift` in `Trace/Models/` are compiled into both the app and the widget extension. They share the snooze through the App Group `group.org.mnalavadi.Trace`.
