#!/bin/bash
# Field test for wifi_watchdog.sh's "connected but cut off" steps. Run as root
# under systemd-run by the web app (POST /api/wifi/cutoff_test, Tailscale only):
#   wifi_cutoff_test.sh <minutes>     (1-30)
#
# For that long the router's address is pinned to a MAC address nobody has, so the
# WiFi stays connected while nothing reaches the router: what a field unit did on
# 2026-11-28 ("No route to host" to everything). If a reconnect or a chip reset
# clears the pin, it goes straight back, so the test runs through every step to
# the watchdog's restart. It ends at the restart (nothing here survives one), at
# the time limit, or on `systemctl stop rangetrack-cutoff-test`; each puts the
# router's address back. Machines on the Pi's own network can still reach it
# throughout (they don't go through the router).
IFACE=wlan0
NOBODY=02:00:00:00:5e:01            # locally administered, so no real device has it
LOG="${CUTOFF_TEST_LOG:-/home/pi/wifi_watchdog.log}"   # next to the watchdog's own lines

MINS="${1:-}"
[[ "$MINS" =~ ^[0-9]+$ ]] && [ "$MINS" -ge 1 ] && [ "$MINS" -le 30 ] || { echo "usage: $0 <minutes 1-30>" >&2; exit 2; }
END=$(( $(date +%s) + MINS * 60 ))

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] cut-off test: $*" >> "$LOG"; }
gw=""; done_=0
finish() {
    [ "$done_" -eq 1 ] && return; done_=1
    [ -n "$gw" ] && ip neigh del "$gw" dev "$IFACE" 2>/dev/null
    log "over ($1): router address back to normal"
}
trap 'finish stopped; exit 0' TERM INT
trap 'finish "time limit"' EXIT

log "starting: $MINS min with the router unreachable"
pins=0
while [ "$(date +%s)" -lt "$END" ]; do
    g=$(ip -4 route show default dev "$IFACE" 2>/dev/null | awk '$1 == "default" { print $3; exit }')
    [ -n "$g" ] && gw=$g
    if [ -n "$gw" ] && ! ip neigh show to "$gw" dev "$IFACE" 2>/dev/null | grep -qi "$NOBODY"; then
        if ip neigh replace "$gw" lladdr "$NOBODY" dev "$IFACE" nud permanent 2>/dev/null; then
            pins=$((pins + 1))
            [ "$pins" -eq 1 ] && log "router $gw now unreachable" || log "router address was restored (reconnect or chip reset): made unreachable again"
        fi
    fi
    sleep 1
done
