#!/bin/bash
# Keeps the 7" touchscreen's radio noise off the WiFi channel the Pi needs.
#
# The screen's display link (DSI, 800x480) puts radio noise on part of the 2.4 GHz
# WiFi band. On a channel inside that part the Pi can neither join nor talk to a
# router: every join fails with status 16 after ~0.4 s, and a link made with the
# screen off carries nothing once the screen is back on. This kept a unit offline
# for a week when its router moved to channel 2.
#
# Where the noise lands depends on the refresh rate (the link clock is 2000 MHz
# divided by a whole number). Measured 2026-11-15 on a Pi 3B+ and a 3A+ with this
# screen, against a test hotspot on each channel, and against a copy of that
# customer's network on channel 2 using the unit's own saved profile:
#   60 Hz (the panel's own mode)  channels 1-4 fail; 10 and 11 fail some of the time
#   55 Hz                         channels 6-9 fail; 1-5, 10, 11 work
# No single rate works everywhere (30 Hz avoids it, but the panel shows no picture),
# so the rate follows the 2.4 GHz channel: 55 Hz on 1-4 and 10-14, else the
# panel's own 60 Hz. 5 GHz isn't affected, so it gets 60 Hz.
#
# Which channel: the one in use, as the WiFi chip reports it (after a router moves
# to another channel, NetworkManager can go on showing the old one); when offline,
# the strongest 2.4 GHz access point of a saved, auto-connecting network (respecting
# a profile's band setting). A connection whose router doesn't answer counts as
# offline: the noise can leave the Pi associated but cut off.
#
# A change made while the connection works is checked: if the router stops
# answering at the new rate, the old rate comes back and is kept for that channel.
#
# Safety net, in case the table is wrong somewhere (weaker signal, other units):
# offline for 5 minutes at the table's rate -> try the other rate. If the Pi then
# works at it, that rate is kept for that channel until the next reboot.
#
#   display_rate.sh               decide from the current/visible network
#                                 (start.sh every minute, update.sh hourly)
#   display_rate.sh --channel N   decide for channel N (WiFi screen, before it
#                                 connects to a network that isn't saved yet)
#
# Does nothing when the screen is not the 800x480 DSI panel or is switched off,
# or when there's no network to go by. Prints a line only when it changes the
# rate or fails.
OUTPUT="DSI-1"
MODE="800x480"
LOW_HZ=55
LOW_CHANNELS=" 1 2 3 4 10 11 12 13 14 "
MIN_GAP=120        # automatic mode: at most one change per 2 minutes
TRY_OTHER=300      # offline this long at the table's rate -> try the other rate
SETTLE=${DR_SETTLE:-10}   # after a change while connected: wait, then check the link
RECHECK=${DR_RECHECK:-3}  # (3 checks this far apart) before deciding it broke it
IW=$(command -v iw 2>/dev/null || echo /usr/sbin/iw)

export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
STAMP="$XDG_RUNTIME_DIR/rangetrack-screen-rate"           # "<epoch> <table|other>": last change
TROUBLE="$XDG_RUNTIME_DIR/rangetrack-screen-trouble"      # "<epoch>": offline at this rate since
KEEP="$XDG_RUNTIME_DIR/rangetrack-screen-keep"            # "<channel> <hz>": proven against the table

FORCED=""
if [ "${1:-}" = "--channel" ]; then
    FORCED="${2:-}"
    [[ "$FORCED" =~ ^[0-9]+$ ]] || { echo "usage: display_rate.sh [--channel N]" >&2; exit 2; }
fi

command -v wlr-randr >/dev/null 2>&1 || exit 0
INFO=$(timeout 5 wlr-randr 2>/dev/null) || exit 0     # no Wayland session: nothing to do

# This output's lines only: its header, then the indented lines under it.
BLOCK=$(printf '%s\n' "$INFO" | awk -v o="$OUTPUT" '/^[^ ]/ { on = ($1 == o) } on')
[ -n "$BLOCK" ] || exit 0
printf '%s\n' "$BLOCK" | grep -q 'Enabled: yes' || exit 0
CURRENT=$(printf '%s\n' "$BLOCK" | grep -m 1 'current')     # "800x480 px, 60.028999 Hz (preferred, current)"
[ "$(printf '%s\n' "$CURRENT" | awk '{print $1}')" = "$MODE" ] || exit 0
HZ=$(printf '%s\n' "$CURRENT" | grep -oE '[0-9]+(\.[0-9]+)? Hz' | awk '{printf "%d", $1 + 0.5}')
[ -n "$HZ" ] || exit 0

table_hz() { if [[ "$LOW_CHANNELS" == *" $1 "* ]]; then echo "$LOW_HZ"; else echo 60; fi; }
other_hz() { if [ "$1" -eq 60 ]; then echo "$LOW_HZ"; else echo 60; fi; }
NOW=$(date +%s)
read -r LAST_AT LAST_KIND < <(cat "$STAMP" 2>/dev/null)
read -r KEEP_CH KEEP_HZ < <(cat "$KEEP" 2>/dev/null)

setrate() {   # setrate <hz> <table|other> <reason>
    local set
    if [ "$1" -eq 60 ]; then set=(--preferred); else set=(--custom-mode "${MODE}@${1}Hz"); fi
    if timeout 5 wlr-randr --output "$OUTPUT" "${set[@]}" >/dev/null 2>&1; then
        echo "$NOW $2" > "$STAMP" 2>/dev/null
        echo "[$(date '+%H:%M:%S')] screen: ${OUTPUT} set to ${1} Hz (was ${HZ} Hz): $3"
        return 0
    fi
    echo "[$(date '+%H:%M:%S')] screen: could not set ${OUTPUT} to ${1} Hz"
    return 1
}
recent_change() { [[ "$LAST_AT" =~ ^[0-9]+$ ]] && [ $((NOW - LAST_AT)) -lt "$MIN_GAP" ]; }
link_ok() {   # the router answers (or the internet does); no default route: nothing to test
    local gw i
    gw=$(ip -4 route show default dev wlan0 2>/dev/null | awk '{print $3; exit}')
    [ -n "$gw" ] || return 0
    timeout 5 ping -c 2 -W 1 -q "$gw" >/dev/null 2>&1 && return 0
    timeout 5 ping -c 1 -W 3 -q 1.1.1.1 >/dev/null 2>&1 && return 0
    # A router that ignores ping still answers ARP (guest and office networks often
    # block both pings). Without root the entry can't be flushed, so only a fresh
    # confirmation counts; the kernel takes a few seconds to re-check a stale one.
    for i in 1 2 3 4; do
        case "$(ip neigh show to "$gw" dev wlan0 2>/dev/null)" in
            *REACHABLE*)                return 0 ;;
            *FAILED*|*INCOMPLETE*|"")   return 1 ;;
        esac
        sleep 2
    done
    return 1
}

# ── WiFi screen: about to connect to a network on channel N ─────────────────────
if [ -n "$FORCED" ]; then
    [ "$FORCED" -gt 14 ] && exit 0                      # 5 GHz: any rate works
    WANT=$(table_hz "$FORCED")
    [ "$HZ" -eq "$WANT" ] || setrate "$WANT" table "network to connect to is on channel $FORCED"
    rm -f "$TROUBLE"
    exit 0
fi

# ── Connected? (a link the noise has cut off still shows as in use) ─────────────
CHAN=$(timeout 10 nmcli -t -f IN-USE,CHAN dev wifi list --rescan no 2>/dev/null | awk -F: '$1 == "*" { print $2; exit }')
if [[ "$CHAN" =~ ^[0-9]+$ ]]; then
    # NetworkManager's list keeps a router's old channel after it moves to another
    # one (same BSSID); the chip's own report follows it. Only while associated:
    # otherwise it gives whatever channel it is scanning.
    if timeout 5 "$IW" dev wlan0 link 2>/dev/null | grep -q '^Connected'; then
        REAL=$(timeout 5 "$IW" dev wlan0 info 2>/dev/null | awk '$1 == "channel" { print $2; exit }')
        [[ "$REAL" =~ ^[0-9]+$ ]] && CHAN="$REAL"
    fi
fi
TARGET=""
if [[ "$CHAN" =~ ^[0-9]+$ ]]; then
    if link_ok; then
        # Working. Leave a proven rate alone; otherwise move to the table's rate.
        rm -f "$TROUBLE"
        [ "$CHAN" -gt 14 ] && { [ "$HZ" -eq 60 ] || recent_change || setrate 60 table "connected on 5 GHz (channel $CHAN)"; exit 0; }
        [ "$KEEP_CH" = "$CHAN" ] && [ "$KEEP_HZ" = "$HZ" ] && exit 0
        if [ "$LAST_KIND" = other ] && [ "$HZ" -ne "$(table_hz "$CHAN")" ]; then
            echo "$CHAN $HZ" > "$KEEP"                  # the safety net found a working rate
            echo "[$(date '+%H:%M:%S')] screen: keeping ${HZ} Hz on channel ${CHAN} (works there, unlike the table's rate)"
            exit 0
        fi
        WANT=$(table_hz "$CHAN")
        [ "$HZ" -eq "$WANT" ] && exit 0
        recent_change && exit 0
        setrate "$WANT" table "connected network is on channel $CHAN" || exit 0
        # It worked before the change: if it doesn't now, the change broke it.
        sleep "$SETTLE"
        for i in 1 2 3; do link_ok && exit 0; sleep "$RECHECK"; done
        OLD=$HZ; HZ=$WANT
        setrate "$OLD" other "router stopped answering at ${WANT} Hz on channel ${CHAN}: back to ${OLD} Hz" || exit 0
        echo "$CHAN $OLD" > "$KEEP"
        exit 0
    fi
    # Cut off on 5 GHz: not the screen's doing (it only reaches 2.4 GHz), so another
    # rate can't help; wifi_watchdog.sh deals with it. (On 2026-11-28 a unit cut off
    # on channel 36 switched rates every few minutes for an hour and a half.)
    if [ "$CHAN" -gt 14 ]; then
        rm -f "$TROUBLE"
        [ "$HZ" -eq 60 ] || recent_change || setrate 60 table "connected on 5 GHz (channel $CHAN)"
        exit 0
    fi
    TARGET="$CHAN"; WHY="connected network on channel $CHAN doesn't answer"
fi

# ── Offline (or cut off): go by the strongest saved 2.4 GHz network in sight ────
if [ -z "$TARGET" ]; then
    # "uuid<TAB>band<TAB>ssid" for each saved, auto-connecting WiFi profile.
    SAVED=$(timeout 10 nmcli -t -f UUID,TYPE con show 2>/dev/null | awk -F: '$2 == "802-11-wireless" { print $1 }' |
        while read -r u; do
            v=$(timeout 5 nmcli -e no -g connection.autoconnect,802-11-wireless.band,802-11-wireless.ssid con show uuid "$u" 2>/dev/null)
            [ "$(printf '%s\n' "$v" | sed -n 1p)" = "yes" ] || continue
            printf '%s\t%s\t%s\n' "$u" "$(printf '%s\n' "$v" | sed -n 2p)" "$(printf '%s\n' "$v" | sed -n 3p)"
        done)
    [ -n "$SAVED" ] || { rm -f "$TROUBLE"; exit 0; }
    # nmcli -t escapes ':' and '\' in values; SSID is the last field.
    BEST=$(timeout 10 nmcli -t -f SIGNAL,CHAN,SSID dev wifi list --rescan no 2>/dev/null |
        SAVED="$SAVED" awk -F: '
            BEGIN {
                n = split(ENVIRON["SAVED"], rows, "\n")
                for (i = 1; i <= n; i++) { split(rows[i], f, "\t"); if (f[2] != "a") uuid[f[3]] = f[1] }
            }
            {
                sig = $1 + 0; ch = $2 + 0
                ssid = substr($0, length($1) + length($2) + 3)
                gsub(/\\:/, ":", ssid); gsub(/\\\\/, "\\", ssid)
                if (ch >= 1 && ch <= 14 && (ssid in uuid) && sig > best) { best = sig; out = ch " " uuid[ssid] }
            }
            END { if (out != "") print out }')
    [ -n "$BEST" ] || { rm -f "$TROUBLE"; exit 0; }     # the 5 minutes count only with a network in sight
    read -r TARGET TARGET_UUID <<< "$BEST"
    WHY="saved network in sight is on channel $TARGET"
fi

WANT=$(table_hz "$TARGET")
[ "$KEEP_CH" = "$TARGET" ] && WANT="$KEEP_HZ"
read -r SINCE < <(cat "$TROUBLE" 2>/dev/null)
[[ "$SINCE" =~ ^[0-9]+$ ]] || { SINCE=$NOW; echo "$NOW" > "$TROUBLE" 2>/dev/null; }
recent_change && exit 0

if [ "$HZ" -ne "$WANT" ]; then
    setrate "$WANT" table "$WHY" || exit 0
elif [ $((NOW - SINCE)) -ge "$TRY_OTHER" ]; then
    rm -f "$KEEP"
    setrate "$(other_hz "$HZ")" other "$WHY, still no connection after $(( (NOW - SINCE) / 60 )) min at ${HZ} Hz: trying the other rate" || exit 0
else
    exit 0
fi
echo "$NOW" > "$TROUBLE" 2>/dev/null
# Try that network now rather than waiting for NetworkManager's next retry (it
# backs off for minutes after repeated failures). Only the profile chosen above,
# which is set to auto-connect anyway.
# Not while someone is setting up WiFi on the screen (server.py writes the time).
WIFI_SCREEN_STAMP="${DR_WIFI_UI:-/dev/shm/rangetrack-wifi-screen}"
UI=$(cat "$WIFI_SCREEN_STAMP" 2>/dev/null); case "$UI" in ''|*[!0-9]*) UI=0 ;; esac
if [ -n "${TARGET_UUID:-}" ] && [ $(( NOW - UI )) -ge 600 ]; then
    ( timeout 60 sudo -n nmcli connection up uuid "$TARGET_UUID" >/dev/null 2>&1 & )
fi
exit 0
