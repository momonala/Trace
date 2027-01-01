# Trace

Trace is a personal iOS app that records GPS all day without draining the battery, and uploads it to a private server, [Incognita](https://github.com/momonala/incognita). It only runs full GPS while you're moving. It's inspired by [Overland](https://github.com/aaronpk/Overland-iOS) and uploads in the same format.

## Quick start

You need Xcode with the iOS 26 SDK, a paid Apple Developer account (for push notifications), and a running Incognita server.

1. Set `baseURL` in `Trace/Services/ServerAPIManager.swift` to your server.
2. Build and install on the iPhone. The script runs `ios-deploy run trace`, from the separate iOS-App-Deploy project; without it, open `Trace.xcodeproj` and run the `Trace` scheme.
   ```bash
   ./scripts/deploy.sh
   ```
3. Open Trace and allow location (Always), motion, health and notifications.
4. In Settings, copy the server's `TRACE_API_TOKEN` and tap **Paste** on the Token row. The token is saved only if the server accepts it; tap the row to check again.
5. In Settings, turn on **Auto-Upload Files**. It's off after a fresh install, and until then GPS points only upload when you tap the upload button on the Live map.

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
        GPS --> LA["Live Activity"]
        HK --> LA
        HB["Heartbeat"] --> LA
    end
    subgraph server["Incognita"]
        API["Data API"]
        WD["Watchdog"]
    end
    CD -- GPS points --> API
    HK -- health samples --> API
    API -- "past paths, area history, daily stats" --> UI["Live, Replay and Stats tabs"]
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

### Area history

Hold the draw button on the Live map to choose what it draws: recent paths, or every trip that ever crossed the visible part of the map (zoom to change the area). Tap it to draw, and again to clear. If there is a lot to draw, Trace shows the trip and point counts and asks first. Incognita sets that limit (`AREA_POINT_LIMIT`).

### Replay

Replay shows where you were at any time of a chosen day. It estimates positions between points in the same segment, but never across a gap in coverage. Inside a gap the marker is hollow.

### Live Activity

Trace updates the Live Activity on every GPS fix, heartbeat, health refresh, and start or stop of tracking. Unless alerts are snoozed, each update expires a few minutes after it's made. If Trace dies, iOS then turns the row amber and shows the time of the last update, how long ago that was, and the last health totals in grey. Losing signal doesn't do this.

Health totals refresh every minute, in the background too, and right after you unlock the phone. iOS blocks HealthKit while the phone is locked, so the totals pause until then.

While alerts are snoozed, the Live Activity shows the snooze's end time and time left next to the health totals, unless Trace is tracking. If Trace quits while tracking, the time left replaces the tracking row but can't change again when the snooze ends, because iOS allows one scheduled change per update. A snooze that outlasts the 8-hour limit below can leave the row out of date or missing.

iOS ends a Live Activity after 8 hours and doesn't let Trace start one from the background. Opening Trace starts a new one.

### Heartbeat and stationary alerts

When heartbeats stop, Incognita's watchdog shows one push notification and silently updates its downtime every minute, with a sound at a few set times. It sets the schedule, quiet hours and wording. When a heartbeat gets through, Trace removes the notification or replaces it with the stationary one.

If you dismiss the notification, the next update shows it again, without a sound. `TraceNotificationService` does this: iOS runs it for each silent update, even when Trace is dead. After the first day of downtime the server only updates hourly.

- **Stationary alert:** five minutes after a trip ends, or after Trace launches, Trace silently shows "Stationary for…" and updates it every minute. It uses the same notification as the heartbeat alert, so only one shows at a time. It's hidden while alerts are snoozed or Trace is open. Swiping it away hides it until the next trip. Only recognised movement (walking, running, cycling, driving) counts as a trip, so picking up the phone doesn't reset it.
- **Home prompt:** tap **Set here** on the Home row in Settings while you're there. The map's menu moves it or removes it; removing it turns the prompt off. Arriving between 18:00 and 23:00 then asks "Home for the day?", at most once a day. Tapping it opens the snooze sheet with the wheel at 07:00. iOS keeps the 100 m area; Trace doesn't store your coordinates.
- **Snooze:** tap the heartbeat or stationary notification or the moon button on the Live map to open the snooze sheet. It has buttons for 1 hour, 2.5 hours and until 07:00 that snooze at once, and a wheel for any other time. The notification's own buttons snooze for 1 or 8 hours without opening Trace. After a force-quit, the notification's buttons also restart tracking, because iOS launches Trace to handle them. To keep Trace off, snooze from the map before quitting. The Lock Screen button shows a Zzz icon until the snooze ends.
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
| `TraceNotificationService/` | Shows a dismissed heartbeat notification again |
| `TraceWidgets/` | Lock Screen button and Live Activity design |

`TraceActivityAttributes.swift` and `SnoozeStore.swift` in `Trace/Models/` are compiled into both the app and the widget extension. They share the snooze through the App Group `group.org.mnalavadi.Trace`.
