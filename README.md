ActivityWatch Screentime Webhook Loader
========================================
This repo contains `load-screentime-data.sh`. It pulls Kevin's screentime from an [ActivityWatch](https://activitywatch.net/) server running locally and POSTs it, with basic auth, to the Quantified Life receiver on his factory box (`roles/quantified_life` in `mieubrisse/dotfiles`). It sends two streams, one POST each:

| Endpoint | Table | What |
|---|---|---|
| `/screentime` | `mac_screentime_sessions` | Time the AFK watcher recorded as not-AFK, with overlapping events merged by `period_union` ([KEV-1050](https://linear.app/todayendeavors/issue/KEV-1050)) |
| `/windows` | `mac_window_events` | Active-window time: window events clipped to the periods Kevin was not AFK or was dictating, with raw `app` and `title` ([KEV-1053](https://linear.app/todayendeavors/issue/KEV-1053), [KEV-1813](https://linear.app/todayendeavors/issue/KEV-1813)) |

The window query is the same as `activitywatch/hours-report.py`'s in dotfiles, so a sum on the box reproduces that script's hours. Change both together.

The dictation periods come from the ActivityWatch bucket `aw-dictation_<host>`, which `activitywatch/dictation_import.py` in dotfiles fills from Wispr Flow every 15 minutes. The bucket must exist: without it the `/windows` send fails, and `screentime-ingest` goes red. `/screentime` leaves dictation out and stays the AFK watcher's own record, so its hours run lower than `/windows`.

**Window titles are private.** Kevin approved them for the box's database and its encrypted backup, nothing else. The script prints counts and hours only. Never add a line that prints a payload or a title, and never commit a real title in a fixture or test.

Each run re-sends a rolling window per stream: 20 days of screentime and 3 days of window events. A missed run or a receiver outage heals on the next run. ActivityWatch clips the event in progress at a window start; that piece is dropped, because it duplicates an event an earlier run already sent in full. For window events, the receiver replaces every row inside the sent range, so the table converges on what ActivityWatch holds.

Until 2026-11-30 the target was an n8n webhook.

Configuration
-------------
The defaults need no configuration. The receiver password is read from the login-Keychain item `quantified-life-receiver-password`, a cache of `op://Private/Factory Box Quantified Life Receiver Cred/credential`. The dotfiles `roles/keychain` asserts that item and prints the one-time command that places it.

Optional environment overrides: `ACTIVITYWATCH_URL` (default `http://localhost:5600`), `ACTIVITYWATCH_DAYS_AGO` (default 20), `WINDOW_EVENTS_DAYS_AGO` (default 3), `RECEIVER_BASE_URL`, `RECEIVER_USERNAME`, `RECEIVER_PASSWORD`.

Usage
-----
```
./load-screentime-data.sh                        # send both rolling windows
./load-screentime-data.sh --dry-run              # show what would be sent; no Keychain, no network
./load-screentime-data.sh --since 2025-07-01     # rebuild both tables from that date; window events go in 14-day chunks
./install-plist.sh                               # schedule it under launchd every hour (idempotent)
```

launchd runs the script from this checkout, so a merged change goes live once this checkout is pulled. A change to the schedule also needs `./install-plist.sh` re-run.

Monitoring
----------
After every POST, the receiver pings the healthchecks.io check `screentime-ingest`. The ping fails when either table's newest event is stale, and silence past the check's period turns it red. So the sender needs no check of its own.
