#!/usr/bin/env bash

# Pulls Kevin's screentime from the local ActivityWatch server and POSTs it to the Quantified Life
# receiver on his factory box (roles/quantified_life in mieubrisse/dotfiles). Two streams, one POST each:
#
#   /screentime  not-AFK time, for mac_screentime_sessions (Linear KEV-1050)
#   /windows     active-window time with app and window title, dictation included, for mac_window_events
#                (Linear KEV-1053, KEV-1813)
#
# Run by launchd (install-plist.sh) every hour. Each run re-sends a rolling window per stream, so a
# missed run or a receiver outage heals on the next run, and events still growing at the last run get
# their final duration.
#
# Window titles are private (Kevin approved them for the box's database on 2026-11-30, nothing else).
# This script never prints one: its output, which launchd keeps in /tmp, is counts and hours only, and the
# payload it builds lives in a private temporary directory that is removed on exit.
#
# Usage:
#   load-screentime-data.sh                 Send both rolling windows
#   load-screentime-data.sh --since DATE    Send everything from DATE (YYYY-MM-DD, UTC) on, window events
#                                           in chunks; used to rebuild both tables from ActivityWatch
#   load-screentime-data.sh --dry-run ...   Print what would be sent; touch neither Keychain nor network
#
# Optional environment overrides:
#   ACTIVITYWATCH_URL          default http://localhost:5600
#   ACTIVITYWATCH_DAYS_AGO     screentime window, default 20
#   WINDOW_EVENTS_DAYS_AGO     window-events window, default 3
#   RECEIVER_BASE_URL          default the factory box's Tailscale Serve route
#   RECEIVER_USERNAME          default screentime
#   RECEIVER_PASSWORD          default read from the login Keychain (see KEYCHAIN_SERVICE)
#
# Monitoring is downstream: after every POST the receiver pings the healthchecks.io check
# `screentime-ingest`, failing it when either table's newest event is stale, and the check's period turns
# silence red. So a sender that stops, for any reason, ends in an alert without this script pinging.

set -euo pipefail

# launchd runs this with a bare PATH, so every binary is named absolutely
readonly CURL_BINPATH="/usr/bin/curl"
readonly JQ_BINPATH="/usr/bin/jq"
readonly SECURITY_BINPATH="/usr/bin/security"
# Only used to bound the Keychain read; macOS ships no timeout(1)
readonly PERL_BINPATH="/usr/bin/perl"

# The login-Keychain cache of op://Private/Factory Box Quantified Life Receiver Cred/credential.
# dotfiles roles/keychain asserts it exists and prints the command that places it.
readonly KEYCHAIN_SERVICE="quantified-life-receiver-password"
# A Keychain read should answer instantly. If it does not, it is waiting on an authorisation dialog,
# and under launchd there is nobody to answer one.
readonly KEYCHAIN_READ_TIMEOUT_SECONDS=15
readonly CURL_CONNECT_TIMEOUT_SECONDS=20
readonly CURL_MAX_TIME_SECONDS=300
readonly OPEN_END="2999-12-31T00:00:00+00:00"
# A --since rebuild sends window events in chunks of this many days. The receiver caps a body at 16 MB
# and a day of window events measured ~0.25 MB in November 2026, so a chunk stays near 4 MB.
readonly WINDOW_CHUNK_DAYS=14

ACTIVITYWATCH_URL="${ACTIVITYWATCH_URL:-http://localhost:5600}"
ACTIVITYWATCH_DAYS_AGO="${ACTIVITYWATCH_DAYS_AGO:-20}"
WINDOW_EVENTS_DAYS_AGO="${WINDOW_EVENTS_DAYS_AGO:-3}"
RECEIVER_BASE_URL="${RECEIVER_BASE_URL:-https://awf.tail6ea9ea.ts.net:8443}"
RECEIVER_USERNAME="${RECEIVER_USERNAME:-screentime}"

show_usage() {
    echo "Usage: ${0} [--dry-run] [--since YYYY-MM-DD]" >&2
}

is_dry_run="false"
since_date=""
while [[ "${#}" -gt 0 ]]; do
    case "${1}" in
        --dry-run)
            is_dry_run="true"
            shift
            ;;
        --since)
            if [[ "${#}" -lt 2 ]]; then
                show_usage
                exit 2
            fi
            since_date="${2}"
            shift 2
            ;;
        *)
            show_usage
            exit 2
            ;;
    esac
done

if [[ -n "${since_date}" ]] && ! [[ "${since_date}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    echo "Error: --since must be YYYY-MM-DD, got '${since_date}'" >&2
    exit 2
fi

work_dirpath="$(mktemp -d)"
trap 'rm -rf "${work_dirpath}"' EXIT

# The UTC date N days before today
days_ago_date() {
    date -u -v "-${1}d" +%Y-%m-%d
}

# The UTC date N days after a YYYY-MM-DD date
date_plus_days() {
    date -u -j -v "+${2}d" -f %Y-%m-%d "${1}" +%Y-%m-%d
}

# Explicit UTC midnight, the format every bound below is written in. ActivityWatch writes event
# timestamps as UTC with a +00:00 offset too, so the jq filters compare the two as strings: the format
# sorts chronologically, a whole-second time sorting before its fractional ones ('+' < '.').
utc_midnight() {
    echo "${1}T00:00:00+00:00"
}

run_aw_query() {
    local period="${1}"
    shift
    local query
    # shellcheck disable=SC2016  # $period and $ARGS are jq variables, not shell ones
    query="$("${JQ_BINPATH}" -n --arg period "${period}" '{timeperiods: [$period], query: $ARGS.positional,
        name: "screentime", cache: false}' --args "${@}")"
    "${CURL_BINPATH}" -sS --fail-with-body --connect-timeout "${CURL_CONNECT_TIMEOUT_SECONDS}" \
        --max-time "${CURL_MAX_TIME_SECONDS}" -X POST "${ACTIVITYWATCH_URL}/api/0/query/" \
        -H 'Content-Type: application/json' --data-binary "${query}"
}

receiver_password=""
load_receiver_password() {
    if [[ -n "${receiver_password}" ]]; then
        return
    fi
    if [[ -n "${RECEIVER_PASSWORD:-}" ]]; then
        receiver_password="${RECEIVER_PASSWORD}"
        return
    fi
    # perl's alarm bounds the read; exec keeps security's own exit status and stdout
    if ! receiver_password="$("${PERL_BINPATH}" -e 'alarm shift; exec @ARGV' "${KEYCHAIN_READ_TIMEOUT_SECONDS}" \
            "${SECURITY_BINPATH}" find-generic-password -s "${KEYCHAIN_SERVICE}" -w)"; then
        echo "Error: could not read the receiver password from the login Keychain item '${KEYCHAIN_SERVICE}'." >&2
        echo "Place it with the command that dotfiles roles/keychain prints (run init.sh on this Mac)." >&2
        exit 1
    fi
}

# POSTs a payload file to a receiver path, or describes it on a dry run. The receiver answers with
# counts only, so its reply is safe to print.
post_payload() {
    local path="${1}"
    local payload_filepath="${2}"
    if [[ "${is_dry_run}" == "true" ]]; then
        echo "  dry run: would POST $(wc -c < "${payload_filepath}" | tr -d ' ') bytes to ${RECEIVER_BASE_URL}${path}"
        return
    fi
    load_receiver_password
    # The credential goes through a curl config on a file descriptor rather than argv, so `ps` never shows it
    "${CURL_BINPATH}" -sS --fail-with-body --connect-timeout "${CURL_CONNECT_TIMEOUT_SECONDS}" \
        --max-time "${CURL_MAX_TIME_SECONDS}" -X POST "${RECEIVER_BASE_URL}${path}" \
        -K <(printf 'user = "%s:%s"\n' "${RECEIVER_USERNAME}" "${receiver_password}") \
        -H 'Content-Type: application/json' --data-binary "@${payload_filepath}"
    echo
}

# Screentime is the time the AFK watcher saw Kevin at the keyboard. period_union merges the not-AFK
# events into non-overlapping ones: the raw events overlap (a short event can sit inside a longer one
# that starts at the same moment), and one row per start time then loses about 9% of the time
# (measured on KEV-351). After the union, the durations sum exactly to the time covered.
#
# ActivityWatch clips an event that is in progress at the window start to begin exactly there. That
# piece duplicates an event a previous run already sent in full, under its real start time, and the
# receiver's per-start-time upsert would keep both (165 such rows, 95.4 h, in the n8n-era table;
# KEV-1050). So the event starting exactly at the window start is dropped.
#
# Dictation is left out here, unlike below: this table records what the AFK watcher saw. Adding it would also
# double-count, because a dictation joins two sessions into one and the receiver's upsert would keep the
# second session's old row.
send_screentime() {
    local window_start
    window_start="$(utc_midnight "${1}")"
    local payload_filepath="${work_dirpath}/screentime.json"
    # shellcheck disable=SC2016  # $start is a jq variable, not a shell one
    run_aw_query "${window_start}/${OPEN_END}" \
            'afk_events = query_bucket(find_bucket("aw-watcher-afk_"));' \
            'not_afk_events = filter_keyvals(afk_events, "status", ["not-afk"]);' \
            'RETURN = period_union(not_afk_events, not_afk_events);' \
        | "${JQ_BINPATH}" -c --arg start "${window_start}" '.[0] | map(select(.timestamp != $start))' \
        > "${payload_filepath}"
    # shellcheck disable=SC2016  # jq program
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) screentime: $("${JQ_BINPATH}" -r \
        '"\(length) events, \((map(.duration) | add // 0) / 3600 * 100 | round / 100) h"' "${payload_filepath}"), since ${window_start}"
    post_payload /screentime "${payload_filepath}"
}

# Active-window time is the query dotfiles activitywatch/hours-report.py uses: window events clipped to the
# periods Kevin was not AFK or was dictating. Keep the two in step. Sent exactly as returned, so a sum on
# the box reproduces that script's hours.
#
# The dictation bucket is filled by dotfiles activitywatch/dictation_import.py (Linear KEV-1813), because the
# AFK watcher counts dictating without touching the keyboard as away. Without the bucket the query fails and
# so does the run: the check above then goes red, where sending the shorter hours would go unnoticed.
#
# One range per POST, open at its start and bounded at its end unless it is the newest. The receiver
# replaces the rows inside the range with these events. The event ActivityWatch clips at the range
# start is dropped, as for screentime; the receiver keeps the earlier row holding it whole. The query
# runs a day past a bounded end so the last event in the range is not clipped there.
send_window_range() {
    local range_start range_end query_end
    range_start="$(utc_midnight "${1}")"
    if [[ -n "${2}" ]]; then
        range_end="$(utc_midnight "${2}")"
        query_end="$(utc_midnight "$(date_plus_days "${2}" 1)")"
    else
        range_end=""
        query_end="${OPEN_END}"
    fi
    local payload_filepath="${work_dirpath}/windows.json"
    # shellcheck disable=SC2016  # $start and $end are jq variables, not shell ones
    run_aw_query "${range_start}/${query_end}" \
            'window_events = flood(query_bucket(find_bucket("aw-watcher-window_")));' \
            'afk_events = flood(query_bucket(find_bucket("aw-watcher-afk_")));' \
            'not_afk_events = filter_keyvals(afk_events, "status", ["not-afk"]);' \
            'dictation_events = query_bucket(find_bucket("aw-dictation_"));' \
            'present_events = period_union(not_afk_events, dictation_events);' \
            'RETURN = filter_period_intersect(window_events, present_events);' \
        | "${JQ_BINPATH}" -c --arg start "${range_start}" --arg end "${range_end}" '
            .[0]
            | if all(.[]; .timestamp | endswith("+00:00")) then . else error("an event timestamp is not UTC") end
            | {
                window_start: $start,
                window_end: (if $end == "" then null else $end end),
                events: [.[]
                    | select(.timestamp > $start and ($end == "" or .timestamp < $end))
                    | {timestamp, duration, app: (.data.app // ""), title: (.data.title // "")}]
              }' \
        > "${payload_filepath}"
    # shellcheck disable=SC2016  # jq program
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) windows: $("${JQ_BINPATH}" -r \
        '"\(.events | length) events, \((.events | map(.duration) | add // 0) / 3600 * 100 | round / 100) h"' \
        "${payload_filepath}"), (${range_start}, ${range_end:-open})"
    post_payload /windows "${payload_filepath}"
}

if [[ -z "${since_date}" ]]; then
    send_screentime "$(days_ago_date "${ACTIVITYWATCH_DAYS_AGO}")"
    send_window_range "$(days_ago_date "${WINDOW_EVENTS_DAYS_AGO}")" ""
    exit 0
fi

send_screentime "${since_date}"
today="$(date -u +%Y-%m-%d)"
chunk_start="${since_date}"
while true; do
    chunk_end="$(date_plus_days "${chunk_start}" "${WINDOW_CHUNK_DAYS}")"
    # The newest chunk stays open-ended so it also takes today's events
    if [[ ! "${chunk_end}" < "${today}" ]]; then
        send_window_range "${chunk_start}" ""
        break
    fi
    send_window_range "${chunk_start}" "${chunk_end}"
    chunk_start="${chunk_end}"
done
