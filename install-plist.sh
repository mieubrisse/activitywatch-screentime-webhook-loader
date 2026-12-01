#!/usr/bin/env bash

# Idemoptently reinstalls the load-screentime-data.sh command

set -euo pipefail
script_dirpath="$(cd "$(dirname "${0}")" && pwd)"

load_script_filename="load-screentime-data.sh"
load_script_filepath="${script_dirpath}/${load_script_filename}"

if ! [ -f "${load_script_filepath}" ]; then
    echo "Error: No load script found at: ${load_script_filepath}" >&2
    exit 1
fi

plist_title="LoadScreentimeData"
plist_filepath="${HOME}/Library/LaunchAgents/${plist_title}.plist"

# stdout and stderr go to /tmp for debugging. They hold counts and hours only, never a window title;
# a break in the pipeline is caught by the receiver's healthchecks.io check (screentime-ingest), not here
cat << EOF > "${plist_filepath}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${plist_title}</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${load_script_filepath}</string>
    </array>

    <!-- Run at the top of every hour; a run missed while asleep runs once on wake -->
    <key>StartCalendarInterval</key>
    <dict><key>Minute</key><integer>0</integer></dict>

    <key>StandardOutPath</key>
    <string>/tmp/${load_script_filename}.out</string>
    <key>StandardErrorPath</key>
    <string>/tmp/${load_script_filename}.err</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)" "${plist_filepath}" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "${plist_filepath}"
