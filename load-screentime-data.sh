#!/usr/bin/env bash

# Pulls Kevin's not-AFK screentime from the local ActivityWatch server and POSTs it to the
# Quantified Life receiver on his factory box, which upserts one row per event into
# mac_screentime_sessions (Linear KEV-1050; the receiver is roles/quantified_life in mieubrisse/dotfiles).
#
# Run by launchd (install-plist.sh) every 6 hours. Each run re-sends a rolling window (default: the
# last 20 days), so a missed run or a receiver outage heals on the next run, and events still growing
# at the last run get their final duration.
#
# Usage:
#   load-screentime-data.sh                 Send the rolling window
#   load-screentime-data.sh --since DATE    Send everything from DATE (YYYY-MM-DD, UTC) on; used to
#                                           rebuild the table from ActivityWatch's full history
#   load-screentime-data.sh --dry-run ...   Print what would be sent; touch neither Keychain nor network
#
# Optional environment overrides:
#   ACTIVITYWATCH_URL       default http://localhost:5600
#   ACTIVITYWATCH_DAYS_AGO  default 20
#   RECEIVER_URL            default the factory box's Tailscale Serve route
#   RECEIVER_USERNAME       default screentime
#   RECEIVER_PASSWORD       default read from the login Keychain (see KEYCHAIN_SERVICE)
#
# Monitoring is downstream: after every POST the receiver pings the healthchecks.io check
# `screentime-ingest`, failing it when the newest stored event is stale, and the check's period turns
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

ACTIVITYWATCH_URL="${ACTIVITYWATCH_URL:-http://localhost:5600}"
ACTIVITYWATCH_DAYS_AGO="${ACTIVITYWATCH_DAYS_AGO:-20}"
RECEIVER_URL="${RECEIVER_URL:-https://awf.tail6ea9ea.ts.net:8443/screentime}"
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

if [[ -z "${since_date}" ]]; then
    since_date="$(date -u -v "-${ACTIVITYWATCH_DAYS_AGO}d" +%Y-%m-%d)"
fi
if ! [[ "${since_date}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    echo "Error: --since must be YYYY-MM-DD, got '${since_date}'" >&2
    exit 2
fi
# Explicit UTC, so ActivityWatch and the clipped-event filter below agree on the instant
window_start="${since_date}T00:00:00+00:00"
time_period="${window_start}/2999-12-31T00:00:00+00:00"

work_dirpath="$(mktemp -d)"
trap 'rm -rf "${work_dirpath}"' EXIT
payload_filepath="${work_dirpath}/payload.json"

# Screentime is the time the AFK watcher saw Kevin at the keyboard. period_union merges the not-AFK
# events into non-overlapping ones: the raw events overlap (a short event can sit inside a longer one
# that starts at the same moment), and one row per start time then loses about 9% of the time
# (measured on KEV-351). After the union, the durations sum exactly to the time covered.
#
# No window filter for LookAway or the login window: the AFK watcher already counts those as away,
# so excluding them removed only 2-4 minutes a day, and on days the window watcher was down it would
# have zeroed real time (measured on KEV-351).
# shellcheck disable=SC2016  # $period is a jq variable, not a shell one
query="$("${JQ_BINPATH}" -n --arg period "${time_period}" '{
    timeperiods: [$period],
    query: [
        "afk_events = query_bucket(find_bucket(\"aw-watcher-afk_\"));",
        "not_afk_events = filter_keyvals(afk_events, \"status\", [\"not-afk\"]);",
        "RETURN = period_union(not_afk_events, not_afk_events);"
    ],
    name: "screentime",
    cache: false
}')"

# ActivityWatch clips an event that is in progress at the window start to begin exactly there. That
# piece is a duplicate of an event a previous run already sent in full, under its real start time,
# and the receiver's per-start-time upsert would keep both, counting the overlap twice (165 such rows,
# 95.4 h, in the n8n-era table; KEV-1050). So the event starting exactly at the window start is
# dropped. On a --since rebuild that starts before any recorded event, nothing starts there.
window_start_epoch="$(date -u -j -f "%Y-%m-%dT%H:%M:%S" "${since_date}T00:00:00" +%s)"
# shellcheck disable=SC2016  # $window_start is a jq variable, not a shell one
"${CURL_BINPATH}" -sS --fail-with-body --connect-timeout "${CURL_CONNECT_TIMEOUT_SECONDS}" \
        --max-time "${CURL_MAX_TIME_SECONDS}" -X POST "${ACTIVITYWATCH_URL}/api/0/query/" \
        -H 'Content-Type: application/json' --data-binary "${query}" \
    | "${JQ_BINPATH}" -c --argjson window_start "${window_start_epoch}" '
        .[0]
        | map(select((.timestamp | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) != $window_start))
    ' > "${payload_filepath}"

event_count="$("${JQ_BINPATH}" 'length' "${payload_filepath}")"
event_hours="$("${JQ_BINPATH}" '(map(.duration) | add // 0) / 3600 * 100 | round / 100' "${payload_filepath}")"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${event_count} events, ${event_hours} h, since ${window_start}"

if [[ "${is_dry_run}" == "true" ]]; then
    echo "Dry run: would POST $(wc -c < "${payload_filepath}" | tr -d ' ') bytes to ${RECEIVER_URL}"
    exit 0
fi

if [[ -z "${RECEIVER_PASSWORD:-}" ]]; then
    # perl's alarm bounds the read; exec keeps security's own exit status and stdout
    if ! RECEIVER_PASSWORD="$("${PERL_BINPATH}" -e 'alarm shift; exec @ARGV' "${KEYCHAIN_READ_TIMEOUT_SECONDS}" \
            "${SECURITY_BINPATH}" find-generic-password -s "${KEYCHAIN_SERVICE}" -w)"; then
        echo "Error: could not read the receiver password from the login Keychain item '${KEYCHAIN_SERVICE}'." >&2
        echo "Place it with the command that dotfiles roles/keychain prints (run init.sh on this Mac)." >&2
        exit 1
    fi
fi

# The credential goes through a curl config on a file descriptor rather than argv, so `ps` never shows it
"${CURL_BINPATH}" -sS --fail-with-body --connect-timeout "${CURL_CONNECT_TIMEOUT_SECONDS}" \
    --max-time "${CURL_MAX_TIME_SECONDS}" -X POST "${RECEIVER_URL}" \
    -K <(printf 'user = "%s:%s"\n' "${RECEIVER_USERNAME}" "${RECEIVER_PASSWORD}") \
    -H 'Content-Type: application/json' --data-binary "@${payload_filepath}"
echo
