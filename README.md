ActivityWatch Screentime Webhook Loader
========================================
This repo contains `load-screentime-data.sh`, which pulls screentime from an [ActivityWatch](https://activitywatch.net/) server running locally and POSTs it, with basic auth, to the Quantified Life receiver on Kevin's factory box. The receiver upserts one row per event into the `mac_screentime_sessions` table. It lives in `roles/quantified_life` of `mieubrisse/dotfiles`. Until 2026-11-30 the target was an n8n webhook ([Linear KEV-1050](https://linear.app/todayendeavors/issue/KEV-1050)).

Screentime is the time ActivityWatch's AFK watcher records as not-AFK. Overlapping events are merged with `period_union`, so the durations sum exactly to the time covered.

Each run re-sends a rolling window, the last 20 days by default. A missed run or a receiver outage heals on the next run. The event that ActivityWatch clips at the window start is dropped, because it duplicates an event an earlier run already sent in full.

Configuration
-------------
The defaults need no configuration. The receiver password is read from the login-Keychain item `quantified-life-receiver-password`, a cache of `op://Private/Factory Box Quantified Life Receiver Cred/credential`. The dotfiles `roles/keychain` asserts that item and prints the one-time command that places it.

Optional environment overrides: `ACTIVITYWATCH_URL` (default `http://localhost:5600`), `ACTIVITYWATCH_DAYS_AGO` (default 20), `RECEIVER_URL`, `RECEIVER_USERNAME`, `RECEIVER_PASSWORD`.

Usage
-----
```
./load-screentime-data.sh                        # send the rolling window
./load-screentime-data.sh --dry-run              # show what would be sent; no Keychain, no network
./load-screentime-data.sh --since 2025-07-01     # send everything from that date (rebuilds the table's history)
./install-plist.sh                               # schedule it under launchd every 6 hours (idempotent)
```

launchd runs the script from this checkout, so a merged change goes live once this checkout is pulled.

Monitoring
----------
After every POST, the receiver pings the healthchecks.io check `screentime-ingest`. The ping fails when the newest stored event is stale, and silence past the check's period turns it red. So the sender needs no check of its own.
