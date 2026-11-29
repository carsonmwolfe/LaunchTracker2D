#!/bin/bash
# RangeTrack WiFi watchdog. Run as root every 2 minutes by
# rangetrack-wifi-watchdog.timer (installed by install_wifi_watchdog.sh).
#
# Why it exists: when a reconnect attempt times out, NetworkManager decides the
# password must be wrong ("no-secrets") and blocks that network from
# auto-connecting. Nothing ever clears that block on a headless unit: there is no
# retry timer for it, and connection.autoconnect-retries doesn't apply to it. So
# the unit sits offline until someone restarts it. Observed on a field unit:
# on 2026-10-16 every attempt after a 4am reboot timed out, both networks were
# blocked by 04:03, and nothing retried for 16 hours; on 2026-10-25 the same thing
# after an 8am restart left it offline ~10 hours. A drop during the WPA handshake
# takes the same path without consulting connection.auth-retries at all
# (nm-device-wifi.c, NetworkManager 1.52), so a setting alone can't cover it.
#
# The timeouts: the Pi's driver reports every failed connect as status 16 with a
# zero router address, so the logs can't say why. Some cleared with a restart, so
# when reconnecting keeps failing this first does what a restart does to the WiFi.
# But on 2026-10-29 the same field unit lost its network when the router went off
# the air for a few minutes, and then couldn't rejoin it for a week: every attempt
# timed out at the join step, through reboots, WiFi off/on cycles and 142 chip
# resets, while the same Pi joined other networks at once. Every earlier outage
# like this had cleared on the first attempt after hours with nothing retrying
# (NetworkManager had given up); this one, retried every few minutes, never did.
# So after 20 minutes this stops trying for a while, and also tries the network
# with settings the Pi doesn't normally need. Which one worked is logged, and the
# driver's own reason for a failure is saved, so the next outage explains itself.
#
# What it does, only while WiFi is disconnected with nothing in progress:
#   every run (after a grace run)  connect the best saved network in range, a
#                                  manual activation that NetworkManager allows
#                                  even for a blocked network
#   after 3 failed rounds          switch WiFi off for a minute and back on, so
#                                  the router drops its record of the Pi (<= 1 per 30 min)
#   after 6 failed rounds          reset the WiFi chip: reload its driver, which
#                                  reloads the firmware, then restart NetworkManager
#                                  (<= 1 per hour)
#   after 20 minutes offline       connect the best network with PMF off, then also
#                                  with a different MAC address (in memory only), then
#                                  stop all attempts for 15 min and try again; then
#                                  30 min, then every 60 min
#   after 1 hour offline           switch the WiFi chip to its other firmware
#   (network in range, every       (standard <-> minimal) and reset it; the switch
#   attempt failing)               stays, so whichever connects is kept (<= 1 per 3 hours)
#   at most every 30 minutes       save the driver's reason for one connect attempt
#                                  to /home/pi/wifi_diag.log
#
# And while WiFi shows connected but nothing gets through, not even to the router.
# On 2026-11-28 a field unit sat like that for 90 minutes ("No route to host" to
# everything) until someone restarted it; none of the steps above ran, since they
# wait for a disconnect. A router that ignores ping still answers ARP, and an
# internet outage leaves the router answering, so neither counts as cut off.
#   cut off ~5 min (3 runs)        reconnect the network in use
#   cut off ~11 min (6 runs)       reset the WiFi chip (<= 1 per hour, shared with above)
#   cut off 20 min                 restart the Pi (<= 1 per 6 hours; what fixed it then)
# Apart from that restart it never reboots, and it never touches a connection
# that's passing traffic.
#
#   --dry-run   print the state and what it would do; change nothing

export LC_ALL=C                    # nmcli state names are localized otherwise
export PATH="$PATH:/usr/sbin:/sbin"   # modprobe, rfkill

IFACE="${WATCHDOG_IFACE:-wlan0}"
STATE_FILE="${WATCHDOG_STATE:-/run/rangetrack-wifi-watchdog.state}"   # tmpfs: resets each boot
LOCK_FILE="${WATCHDOG_LOCK:-/run/rangetrack-wifi-watchdog.lock}"
LOG_FILE="${WATCHDOG_LOG:-/home/pi/wifi_watchdog.log}"                 # SD card: survives reboots
DIAG_LOG="${WATCHDOG_DIAG_LOG:-/home/pi/wifi_diag.log}"                # SD card: survives reboots
FW_DEBUG="${WATCHDOG_FW_DEBUG:-/sys/module/brcmfmac/parameters/debug}"
SYS_MODULE="${WATCHDOG_SYS_MODULE:-/sys/module}"
SYS_NET="${WATCHDOG_SYS_NET:-/sys/class/net}"

GRACE_RUNS=2              # disconnected this many runs in a row before acting (NM gets first try)
RADIO_CYCLE_AFTER=3       # failed reconnect rounds before switching WiFi off for a minute
CHIP_RESET_AFTER=6        # failed reconnect rounds before resetting the WiFi chip
MAX_CONNECTING_RUNS=8     # ~16 min stuck "connecting" counts as wedged -> chip reset
MAX_UNAVAILABLE_RUNS=5    # wlan0 missing/unavailable this long -> chip reset
RADIO_OFF_SECS=60         # long enough for the router to forget the Pi
RADIO_CYCLE_MIN_GAP=1800  # seconds between WiFi off/on cycles
CHIP_RESET_MIN_GAP=3600   # seconds between chip resets
MAX_CANDIDATES=3          # networks tried per round (each waits up to 45s)
BREAK_AFTER_SECS=1200     # offline this long with every round failing -> start taking breaks
BREAK_MINS="15 30 60"     # length of each break from trying, in minutes; the last repeats
# Debug bits for the WiFi driver (EVENT|CONN): it then logs the firmware's own
# status for each connect, which it otherwise throws away when reporting
# "status 16": 1 = refused (reason = the router's 802.11 code), 2 = no answer,
# 3 = network not found, 5 = frames not acknowledged.
FW_DEBUG_LEVEL=0x8400
# The chip has two firmwares, chosen with update-alternatives: "standard" and
# "minimal" (leaves out fast roaming and newer WPA3 options). A Pi that sees its
# network but can't join it for an hour tries the other one, in case the router
# won't accept something the current one does.
FW_ALT="${WATCHDOG_FW_ALT:-cyfmac43455-sdio.bin}"
FW_SWAP_AFTER_SECS=3600   # offline this long, network in range, every attempt failing
FW_SWAP_MIN_GAP=10800     # seconds between firmware switches
DIAG_MIN_GAP=1800         # seconds between saved driver logs
# The Pi 3B+ WiFi driver. A vendor module sits on top of brcmfmac and must be
# unloaded first; loading brcmfmac normally brings it back by itself. Which one
# depends on the kernel: brcmfmac_wcc on 6.12, brcmfmac_cyw on 6.18 (it goes by
# the firmware's "CY" tag). With only _wcc known, a 6.18 unit couldn't reset
# its chip (2026-11-28: "could not unload brcmfmac").
CHIP_DRIVER=brcmfmac
CHIP_DRIVER_ADDONS="brcmfmac_wcc brcmfmac_cyw brcmfmac_bca"
# Connected but cut off (see the top)
CUTOFF_RECONNECT_AFTER=3      # cut-off runs before reconnecting
CUTOFF_CHIP_RESET_AFTER=6     # cut-off runs before resetting the WiFi chip
CUTOFF_REBOOT_AFTER_SECS=1200 # cut off this long -> restart the Pi
CUTOFF_REBOOT_MIN_GAP=21600   # seconds between such restarts
REBOOT_STAMP="${WATCHDOG_REBOOT_STAMP:-/home/pi/wifi_watchdog.last_restart}"  # SD card: outlives the restart
REBOOT_CMD="${WATCHDOG_REBOOT_CMD:-systemctl reboot}"
WIFI_DEBUGFS="${WATCHDOG_DEBUGFS:-/sys/kernel/debug/ieee80211/phy0}"   # brcmfmac's bus counters

DRY_RUN=0; kick_tried=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

# trim_log <file> <max lines> <lines kept>: keep a log bounded on the SD card
trim_log() {
    [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -gt "$2" ] || return 0
    tail -n "$3" "$1" > "$1.tmp" 2>/dev/null && mv "$1.tmp" "$1"
}

log() {
    local line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$line"
    [ "$DRY_RUN" -eq 1 ] && return
    echo "$line" >> "$LOG_FILE" 2>/dev/null || return
    trim_log "$LOG_FILE" 2000 1000
}

# Run a command with a time limit when `timeout` exists (it does on the Pi).
run_limited() {
    local secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"; else "$@"; fi
}

# nmcli terse output escapes ':' and '\' inside values.
unescape() { sed -e 's/\\:/:/g' -e 's/\\\\/\\/g'; }

# ── State (key=value lines; parsed, never sourced, so a corrupt file can't run code)
STATE_KEYS="offline_runs failed_kicks connecting_runs unavailable_runs offline_since last_radio_cycle last_chip_reset break_until breaks last_diag fw_debug_on last_fw_swap cutoff_runs cutoff_since"
for k in $STATE_KEYS; do eval "$k=0"; done
load_state() {
    [ -f "$STATE_FILE" ] || return
    local key val
    while IFS='=' read -r key val; do
        case "$key" in ''|*[!a-z_]*) continue ;; esac
        case "$val" in ''|*[!0-9]*) continue ;; esac
        case " $STATE_KEYS " in *" $key "*) eval "$key=\$val" ;; esac
    done < "$STATE_FILE"
}
save_state() {
    [ "$DRY_RUN" -eq 1 ] && return
    local k v
    for k in $STATE_KEYS; do eval "v=\$$k"; printf '%s=%s\n' "$k" "$v"; done > "$STATE_FILE.tmp" 2>/dev/null \
        && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# due <last-epoch> <min-gap-seconds>: has enough time passed since <last>?
due() { [ $(( $(date +%s) - $1 )) -ge "$2" ]; }

# connected | connecting | disconnected | unavailable
iface_state() {
    local s
    s=$(run_limited 15 nmcli -t -f DEVICE,STATE device 2>/dev/null \
        | awk -F: -v d="$IFACE" '$1 == d { print $2; exit }')
    case "$s" in
        connected*)   echo connected ;;
        connecting*)  echo connecting ;;
        disconnected) echo disconnected ;;
        *)            echo unavailable ;;   # unavailable, unmanaged, or no such device
    esac
}

# One property of a saved connection, by UUID (so names with spaces/quotes/colons are safe).
prop() { run_limited 10 nmcli -g "$2" connection show uuid "$1" 2>/dev/null | unescape; }

# Saved WiFi networks that are in range (or hidden, so can't be seen in a scan),
# best first the way NetworkManager orders them: priority, then most recently
# used. Lines are "priority<TAB>last_used<TAB>uuid<TAB>name". Profiles set to
# autoconnect=no are left alone.
candidates() {
    local visible uuid ssid prio used
    visible=$(run_limited 15 nmcli -t -f SSID device wifi list ifname "$IFACE" --rescan no 2>/dev/null | unescape)
    run_limited 15 nmcli -t -f UUID,TYPE connection show 2>/dev/null \
        | awk -F: '$2 == "802-11-wireless" { print $1 }' \
        | while read -r uuid; do
            [ -n "$uuid" ] || continue
            [ "$(prop "$uuid" connection.autoconnect)" = "no" ] && continue
            ssid=$(prop "$uuid" 802-11-wireless.ssid)
            if [ "$(prop "$uuid" 802-11-wireless.hidden)" = "yes" ] \
               || { [ -n "$ssid" ] && printf '%s\n' "$visible" | grep -qxF -- "$ssid"; }; then
                prio=$(prop "$uuid" connection.autoconnect-priority)
                used=$(prop "$uuid" connection.timestamp)
                case "$prio" in ''|*[!0-9-]*) prio=0 ;; esac
                case "$used" in ''|*[!0-9]*) used=0 ;; esac
                printf '%s\t%s\t%s\t%s\n' "$prio" "$used" "$uuid" "$(prop "$uuid" connection.id)"
            fi
          done \
        | sort -t "$(printf '\t')" -k1,1nr -k2,2nr
}

# Turn the driver's debug log on for one connect attempt, then save what the
# firmware said about it. Scan results are left out: they're most of the output.
fw_debug_start() {
    fw_debug_old=$(cat "$FW_DEBUG" 2>/dev/null)
    case "$fw_debug_old" in ''|*[!0-9]*) fw_debug_old=0 ;; esac
    fw_debug_t0=$(date +%s)
    last_diag=$fw_debug_t0; fw_debug_on=1
    save_state   # so the next run turns it off if this one is cut short
    echo "$FW_DEBUG_LEVEL" > "$FW_DEBUG" 2>/dev/null
}
fw_debug_stop() {   # fw_debug_stop <network name> <nmcli exit code>
    echo "$fw_debug_old" > "$FW_DEBUG" 2>/dev/null
    fw_debug_on=0
    {
        echo "=== $(date '+%Y-%m-%d %H:%M:%S') connect \"$1\": nmcli exit $2"
        # An event line and its "version/flags/status/reason" line go together.
        journalctl -k --since "@$fw_debug_t0" --no-pager -o short-precise 2>/dev/null | awk '
            !/brcmf/ { next }
            / event [A-Z_0-9]+ \(/ {
                skip = ($0 ~ / event (ESCAN_RESULT|PFN_NET_FOUND|PFN_NET_LOST|PROBREQ_MSG|IF|RSSI) \(/)
                if (!skip) print
                next
            }
            / version [0-9]+ flags / { if (!skip) print; next }
            { skip = 0 }
            /scan|rx_event Enter|inform_single_bss|inform_bss|get_station|prioritize_acparams/ { next }
            { print }' | tail -n 150
    } >> "$DIAG_LOG" 2>/dev/null
    trim_log "$DIAG_LOG" 4000 2000
}

# One reconnect round. Returns 0 if a network came up; sets kick_tried to the
# number of networks it attempted (0 = none of the saved ones in range).
kick() {
    local list prio uuid name out rc diag tried=0
    kick_tried=0
    if [ "$DRY_RUN" -eq 0 ]; then
        run_limited 20 nmcli device wifi rescan ifname "$IFACE" >/dev/null 2>&1
        sleep 5
    fi
    list=$(candidates)
    if [ -z "$list" ]; then
        log "offline: no saved network in range"
        return 1
    fi
    while IFS="$(printf '\t')" read -r prio _used uuid name; do
        [ -n "$uuid" ] || continue
        [ "$tried" -ge "$MAX_CANDIDATES" ] && break
        tried=$((tried + 1)); kick_tried=$tried
        if [ "$DRY_RUN" -eq 1 ]; then
            log "would connect: \"$name\" (priority $prio)"
            continue
        fi
        log "offline: connecting \"$name\" (priority $prio)"
        diag=0
        if [ "$tried" -eq 1 ] && [ -w "$FW_DEBUG" ] && due "$last_diag" "$DIAG_MIN_GAP"; then
            diag=1; fw_debug_start
        fi
        out=$(run_limited 60 nmcli --wait 45 connection up uuid "$uuid" 2>&1); rc=$?
        [ "$diag" -eq 1 ] && fw_debug_stop "$name" "$rc"
        if [ "$rc" -eq 0 ]; then
            log "connected to \"$name\""
            return 0
        fi
        log "  failed: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"
    done <<EOF
$list
EOF
    [ "$DRY_RUN" -eq 1 ] && return 0
    return 1
}

# variant <uuid> <name> <description> <property> <value>: change the profile in
# memory only (NetworkManager forgets it when it restarts), then connect.
variant() {
    local uuid="$1" name="$2" what="$3" out
    shift 3
    log "offline: connecting \"$name\" with $what"
    if ! run_limited 15 nmcli connection modify --temporary uuid "$uuid" "$@" >/dev/null 2>&1; then
        log "  could not change the profile"
        return 1
    fi
    if out=$(run_limited 60 nmcli --wait 45 connection up uuid "$uuid" 2>&1); then
        log "connected to \"$name\" with $what (kept until NetworkManager restarts)"
        return 0
    fi
    log "  failed: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"
    return 1
}

# The best network again, with settings this Pi doesn't normally need:
#   PMF off            rules out the router offering management-frame protection
#                      in a way this chip mishandles
#   + a different MAC  gets past a router that has stopped answering this Pi's
#                      own address ("stable": the same substitute every time)
# Keeps whichever connects. If neither does, puts the profile back as it was.
try_variants() {
    local best uuid name km old_pmf old_mac
    best=$(candidates | head -n 1)
    uuid=$(printf '%s\n' "$best" | cut -f3)
    name=$(printf '%s\n' "$best" | cut -f4)
    [ -n "$uuid" ] || return 1
    km=$(prop "$uuid" 802-11-wireless-security.key-mgmt)
    if [ "$DRY_RUN" -eq 1 ]; then
        [ "$km" = "wpa-psk" ] && log "would connect: \"$name\" with PMF off"
        log "would connect: \"$name\" with a different MAC address"
        return 1
    fi
    old_mac=$(prop "$uuid" 802-11-wireless.cloned-mac-address)
    if [ "$km" = "wpa-psk" ]; then
        old_pmf=$(prop "$uuid" 802-11-wireless-security.pmf)
        variant "$uuid" "$name" "PMF off" 802-11-wireless-security.pmf disable && return 0
    fi
    variant "$uuid" "$name" "a different MAC address" 802-11-wireless.cloned-mac-address stable && return 0
    if [ "$km" = "wpa-psk" ]; then
        run_limited 15 nmcli connection modify --temporary uuid "$uuid" \
            802-11-wireless-security.pmf "${old_pmf:-0}" 802-11-wireless.cloned-mac-address "$old_mac" >/dev/null 2>&1
    else
        run_limited 15 nmcli connection modify --temporary uuid "$uuid" \
            802-11-wireless.cloned-mac-address "$old_mac" >/dev/null 2>&1
    fi
    return 1
}

# Stop every attempt for a while, NetworkManager's own included: the device's
# autoconnect flag, which NetworkManager forgets when it restarts, so a break
# can't outlive the watchdog. The WiFi screen can still connect during a break.
start_break() {
    local mins n=0 m
    for m in $BREAK_MINS; do mins=$m; [ "$n" -eq "$breaks" ] && break; n=$((n + 1)); done
    log "still offline after $(( (now - offline_since) / 60 )) min: not trying for $mins min (earlier outages like this cleared after a break)"
    [ "$DRY_RUN" -eq 1 ] && return
    breaks=$((breaks + 1))
    break_until=$(( $(date +%s) + mins * 60 ))
    save_state
    run_limited 15 nmcli device set "$IFACE" autoconnect no >/dev/null 2>&1
}
end_break() {
    break_until=0
    [ "$DRY_RUN" -eq 1 ] && return
    run_limited 15 nmcli device set "$IFACE" autoconnect yes >/dev/null 2>&1
}

# Switch WiFi off long enough for the router to drop its record of the Pi, then
# back on: what a restart does to the link, without rebooting. If this run is
# killed while the radio is off, the next run finds it off and turns it back on.
radio_cycle() {
    log "switching WiFi off for ${RADIO_OFF_SECS}s ($1)"
    last_radio_cycle=$(date +%s)
    save_state   # before the long part, so a run cut short still counts toward the limit
    [ "$DRY_RUN" -eq 1 ] && return
    run_limited 15 nmcli radio wifi off
    sleep "$RADIO_OFF_SECS"
    run_limited 15 nmcli radio wifi on
    sleep 10
}

# Reload the WiFi driver, which reloads the chip's firmware: the part of a
# restart that clears a chip stuck able to scan but not connect. Then restart
# NetworkManager, which also clears its "wrong password" blocks.
# The vendor modules loaded on top of brcmfmac: whatever the kernel lists as
# holding it, plus any known one that's loaded.
chip_addons() {
    local m seen=" "
    for m in $(ls "$SYS_MODULE/$CHIP_DRIVER/holders" 2>/dev/null) $CHIP_DRIVER_ADDONS; do
        case "$seen" in *" $m "*) continue ;; esac
        case "$m" in *[!a-z0-9_]*) continue ;; esac
        [ -d "$SYS_MODULE/$m" ] || continue
        echo "$m"; seen="$seen$m "
    done
}

chip_reset() {
    local addons m i=0
    log "resetting the WiFi chip ($1)"
    last_chip_reset=$(date +%s)
    save_state   # before the long part, so a run cut short still counts toward the limit
    [ "$DRY_RUN" -eq 1 ] && return
    addons=$(chip_addons)
    for m in $addons "$CHIP_DRIVER"; do
        [ -d "$SYS_MODULE/$m" ] || continue
        run_limited 30 modprobe -r "$m" || log "  could not unload $m"
    done
    # Still loaded: the chip keeps running as it was, so this is only an NM restart.
    [ -d "$SYS_MODULE/$CHIP_DRIVER" ] && log "  the WiFi driver is still loaded, so the chip was NOT reset (holders: $(ls "$SYS_MODULE/$CHIP_DRIVER/holders" 2>/dev/null | tr '\n' ' '))"
    sleep 3
    run_limited 30 modprobe "$CHIP_DRIVER" || log "  could not load $CHIP_DRIVER"
    sleep 2
    for m in $addons; do
        [ -d "$SYS_MODULE/$m" ] || run_limited 30 modprobe "$m" || log "  could not load $m"
    done
    while [ ! -e "$SYS_NET/$IFACE" ] && [ "$i" -lt 30 ]; do sleep 1; i=$((i + 1)); done
    if [ -e "$SYS_NET/$IFACE" ]; then
        log "  WiFi chip is back"
    else
        log "  WiFi chip did NOT come back after the reset; only a restart will recover it"
    fi
    rfkill unblock wifi 2>/dev/null
    systemctl restart NetworkManager
}

# The chip's other firmware, for a Pi that has seen its network but failed every
# attempt to join it for an hour (a router that's off isn't a reason to switch).
# update-alternatives keeps the choice, so the firmware that connects stays.
try_firmware() {
    local alts cur other label i=0
    [ "$kick_tried" -gt 0 ] || return 1
    [ $(( now - offline_since )) -ge "$FW_SWAP_AFTER_SECS" ] || return 1
    due "$last_fw_swap" "$FW_SWAP_MIN_GAP" || return 1
    alts=$(run_limited 10 update-alternatives --query "$FW_ALT" 2>/dev/null)
    cur=$(printf '%s\n' "$alts" | sed -n 's/^Value: //p')
    other=$(printf '%s\n' "$alts" | sed -n 's/^Alternative: //p' | grep -vxF -- "$cur" | head -n 1)
    [ -n "$cur" ] && [ -n "$other" ] || return 1
    label=$(fw_label "$other")
    if [ "$DRY_RUN" -eq 1 ]; then
        log "would switch the WiFi firmware to $label"
        return 1
    fi
    log "still offline after $(( (now - offline_since) / 60 )) min: switching the WiFi firmware to $label (was $(fw_label "$cur"))"
    last_fw_swap=$(date +%s)
    save_state   # before the long part, so a run cut short still counts toward the limit
    if ! run_limited 30 update-alternatives --set "$FW_ALT" "$other" >/dev/null 2>&1; then
        log "  could not switch the firmware"
        return 1
    fi
    chip_reset "to load the $label firmware"
    # NetworkManager reconnects by itself after the reset when it can
    while [ "$i" -lt 6 ] && [ "$(iface_state)" != connected ]; do sleep 5; i=$((i + 1)); done
    if [ "$(iface_state)" = connected ] || kick; then
        log "  connected on the $label firmware: keeping it"
        return 0
    fi
    return 1
}
fw_label() { basename "$1" | sed -E 's/^.*-([a-z]+)\.bin$/\1/'; }

# Is the connected network passing traffic? Yes if the router answers ping, or the
# internet does, or (a router that ignores ping) the router answers a fresh ARP
# request. No default route over WiFi: nothing to test, counts as yes.
link_ok() {
    local gw nb
    gw=$(run_limited 5 ip -4 route show default dev "$IFACE" 2>/dev/null | awk '$1 == "default" { print $3; exit }')
    [ -n "$gw" ] || return 0
    run_limited 8 ping -c 2 -W 2 -q "$gw" >/dev/null 2>&1 && return 0
    run_limited 8 ping -c 1 -W 3 -q 1.1.1.1 >/dev/null 2>&1 && return 0
    # Forget the router's address and ask again: the reply (or none) decides.
    [ "$DRY_RUN" -eq 0 ] && run_limited 5 ip neigh flush to "$gw" dev "$IFACE" >/dev/null 2>&1
    run_limited 8 ping -c 3 -i 1 -W 1 -q "$gw" >/dev/null 2>&1
    nb=$(run_limited 5 ip neigh show to "$gw" dev "$IFACE" 2>/dev/null)
    case "$nb" in *REACHABLE*|*STALE*|*DELAY*|*PROBE*) return 0 ;; esac
    return 1
}

# Which side stopped? Counters before and after 5 pings to the router (each one
# sends an ARP request while the router's address is unknown):
#   if_*    the kernel's count of frames handed to / received from the WiFi driver
#   bus_*   frames between the Pi and the WiFi chip (brcmfmac's SDIO counters)
#   chip_*  the chip's own count for its link to the access point (station dump)
cutoff_counters() {
    local f s="$SYS_NET/$IFACE/statistics"
    for f in tx_packets rx_packets tx_dropped rx_dropped tx_errors; do
        printf 'if_%s=%s ' "$f" "$(cat "$s/$f" 2>/dev/null || echo ?)"
    done
    awk -F: '$1 ~ /^(fcqueued|tx_sderrs|rxc_errors|fc_xoff|fc_xon|f2txdata|f2rxdata|intrcount)$/ {
        gsub(/[^0-9]/, "", $2); printf "bus_%s=%s ", $1, $2 }' "$WIFI_DEBUGFS/counters" 2>/dev/null
    run_limited 5 tc -s qdisc show dev "$IFACE" 2>/dev/null | awk '
        /dropped/ && !d { if (match($0, /dropped [0-9]+/)) { d = 1; printf "q_dropped=%s ", substr($0, RSTART + 8, RLENGTH - 8) } }
        /backlog/ && !b { if (match($0, /[0-9]+p/)) { b = 1; printf "q_backlog=%s ", substr($0, RSTART, RLENGTH - 1) } }' 
    run_limited 5 iw dev "$IFACE" station dump 2>/dev/null | awk -F: '
        { v = $2; gsub(/^[ \t]+|[ \t]+$/, "", v) }
        $1 ~ /tx packets/    { printf "chip_tx=%d ", v }
        $1 ~ /rx packets/    { printf "chip_rx=%d ", v }
        $1 ~ /tx retries/    { printf "chip_retries=%d ", v }
        $1 ~ /tx failed/     { printf "chip_txfail=%d ", v }
        $1 ~ /beacon loss/   { printf "chip_bloss=%d ", v }
        $1 ~ /inactive time/ { printf "chip_idle_ms=%d ", v }'
}
# "k=+n ..." for the counters that changed between two cutoff_counters lines.
counter_change() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        n = split(a, x, " "); for (i = 1; i <= n; i++) { split(x[i], kv, "="); old[kv[1]] = kv[2] }
        n = split(b, y, " ")
        for (i = 1; i <= n; i++) { split(y[i], kv, "="); k = kv[1]
            if (k ~ /idle_ms/ || !(k in old) || kv[2] !~ /^[0-9]+$/ || old[k] !~ /^[0-9]+$/) continue
            d = kv[2] - old[k]; if (d != 0) printf "%s=%+d ", k, d }
    }'
}
# A one-line reading of the change (cutoff_reading <change> <counters after>).
cutoff_reading() {
    awk -v c="$1" -v after="$2" 'BEGIN {
        n = split(c, x, " "); for (i = 1; i <= n; i++) { split(x[i], kv, "="); d[kv[1]] = kv[2] + 0 }
        split(after, y, " "); for (i in y) { split(y[i], kv, "="); now[kv[1]] = kv[2] }
        if (now["bus_fc_xoff"] != "" && now["bus_fc_xoff"] + 0 > now["bus_fc_xon"] + 0)
                                                         r = "the WiFi chip told the Pi to stop sending and never said go again (flow control stuck): the Pi'"'"'s chip side, like Raspberry Pi bug 7723"
        else if (d["q_backlog"] > 0 && d["bus_f2txdata"] <= 0)
                                                         r = "frames pile up in the Pi waiting for the WiFi chip: the Pi'"'"'s chip side"
        else if (after !~ /chip_tx=/)                    r = "no counters from the WiFi chip (unclear)"
        else if (d["if_tx_packets"] <= 0)                     r = "the Pi sent nothing to its WiFi driver (unclear)"
        else if (d["chip_tx"] <= 0)                      r = "frames go to the WiFi chip but it sends nothing: the Pi'"'"'s chip side"
        else if (d["chip_txfail"] >= d["chip_tx"])       r = "the chip sends but the mesh unit acknowledges nothing: radio link"
        else if (d["chip_rx"] <= 0)                      r = "the chip sends and the mesh unit acknowledges, but nothing comes back: the mesh unit'"'"'s side (or a key mismatch)"
        else if (d["if_rx_packets"] <= 0)                r = "the chip receives frames but passes none to the Pi: the Pi'"'"'s chip side"
        else                                             r = "frames go both ways but the router doesn'"'"'t answer: beyond the mesh unit"
        print r
    }'
}
# The WiFi chip's own console (what Raspberry Pi asked for in bug 7723): its debug
# flag for 10 s, then its lines from the kernel log. Off again afterwards; a run
# cut short is caught by the fw_debug_on check at the start of the next run.
FWCON_FLAG=0x100000
fw_console() {
    local old t0
    [ -w "$FW_DEBUG" ] || return 0
    old=$(cat "$FW_DEBUG" 2>/dev/null); case "$old" in ''|*[!0-9]*) old=0 ;; esac
    t0=$(date +%s); fw_debug_on=1; save_state
    echo $(( old | FWCON_FLAG )) > "$FW_DEBUG" 2>/dev/null
    sleep 10
    echo "$old" > "$FW_DEBUG" 2>/dev/null; fw_debug_on=0; save_state
    echo "--- WiFi chip console (10 s)"
    run_limited 5 journalctl -k --since "@$t0" --no-pager -o short-precise 2>/dev/null | grep CONSOLE | tail -n 80
}
cutoff_snapshot() {   # cutoff_snapshot <when>
    local gw before after change
    [ "$DRY_RUN" -eq 1 ] && return
    gw=$(run_limited 5 ip -4 route show default dev "$IFACE" 2>/dev/null | awk '$1 == "default" { print $3; exit }')
    before=$(cutoff_counters)
    run_limited 8 ping -c 5 -i 0.5 -W 1 -q "${gw:-1.1.1.1}" >/dev/null 2>&1
    after=$(cutoff_counters)
    change=$(counter_change "$before" "$after")
    {
        echo "=== $(date '+%Y-%m-%d %H:%M:%S') cut off ($1): 5 pings to ${gw:-1.1.1.1}"
        echo "before: $before"
        echo "after:  $after"
        echo "change: $change"
        echo "reading: $(cutoff_reading "$change" "$after")"
        run_limited 5 iw dev "$IFACE" link 2>/dev/null
        run_limited 5 ip neigh show dev "$IFACE" 2>/dev/null
        run_limited 5 tc -s qdisc show dev "$IFACE" 2>/dev/null
        echo "--- driver counters"; cat "$WIFI_DEBUGFS/counters" "$WIFI_DEBUGFS/fws_stats" 2>/dev/null | tr -s ' ' | tr '\n' ';'; echo
        fw_console
        run_limited 5 journalctl -k --since "-10 min" --no-pager -o short-precise 2>/dev/null | grep -i brcmf | grep -v CONSOLE | tail -n 40
        run_limited 5 journalctl -u wpa_supplicant -u NetworkManager --since "-10 min" --no-pager -o short-precise 2>/dev/null | tail -n 40
    } >> "$DIAG_LOG" 2>/dev/null
    trim_log "$DIAG_LOG" 4000 2000
    log "  WiFi counters saved to $DIAG_LOG: $(cutoff_reading "$change" "$after")"
}

# After a step: wait for WiFi to show connected again, then see if traffic passes.
cutoff_recheck() {   # cutoff_recheck <step>
    local i=0
    [ "$DRY_RUN" -eq 1 ] && return
    while [ "$i" -lt 9 ] && [ "$(iface_state)" != connected ]; do sleep 5; i=$((i + 1)); done
    sleep 5
    if link_ok; then log "  the network answers again: $1 fixed it"
    else log "  still no answer after $1"; fi
}

cutoff_reconnect() {
    local uuid name out
    uuid=$(run_limited 10 nmcli -t -f UUID,DEVICE connection show --active 2>/dev/null \
        | awk -F: -v d="$IFACE" '$2 == d { print $1; exit }')
    if [ -z "$uuid" ]; then
        log "  can't tell which network is in use: no reconnect"
        return
    fi
    name=$(prop "$uuid" connection.id)
    if [ "$DRY_RUN" -eq 1 ]; then log "would reconnect \"$name\""; return; fi
    cutoff_snapshot "before reconnecting"
    log "cut off for $1 min: reconnecting \"$name\""
    if out=$(run_limited 60 nmcli --wait 45 connection up uuid "$uuid" 2>&1); then
        log "  reconnected"
        cutoff_recheck "reconnecting"
    else
        log "  failed: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"
    fi
}

cutoff_restart() {
    local last
    last=$(cat "$REBOOT_STAMP" 2>/dev/null)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if ! due "$last" "$CUTOFF_REBOOT_MIN_GAP"; then
        # once every ~30 min, not every run
        [ $(( cutoff_runs % 15 )) -eq 0 ] && log "still cut off after $1 min; restarted for this $(( (now - last) / 60 )) min ago, so not again yet"
        return
    fi
    if pgrep -f update.sh >/dev/null 2>&1; then
        log "still cut off after $1 min; an update is running, so the restart waits for the next run"
        return
    fi
    if [ "$DRY_RUN" -eq 1 ]; then log "would restart the Pi"; return; fi
    log "still cut off after $1 min (reconnecting and resetting the chip didn't help): restarting the Pi"
    echo "$now" > "$REBOOT_STAMP" 2>/dev/null
    cutoff_runs=0; cutoff_since=0
    save_state
    sync
    $REBOOT_CMD
}

# Connected: is anything getting through? If not, the steps at the top, in order.
check_cutoff() {
    if link_ok; then
        [ "$cutoff_since" -gt 0 ] && log "the network answers again (was cut off ~$(( (now - cutoff_since) / 60 )) min)"
        [ "$DRY_RUN" -eq 1 ] && log "the network answers"
        cutoff_runs=0; cutoff_since=0
        return
    fi
    cutoff_runs=$((cutoff_runs + 1))
    [ "$cutoff_since" -eq 0 ] && cutoff_since=$now
    local mins=$(( (now - cutoff_since) / 60 ))
    if [ "$cutoff_runs" -eq 1 ]; then
        log "connected, but the router doesn't answer"
        cutoff_snapshot "just noticed"
    fi
    if [ $(( now - cutoff_since )) -ge "$CUTOFF_REBOOT_AFTER_SECS" ]; then
        cutoff_restart "$mins"
    elif [ "$cutoff_runs" -ge "$CUTOFF_CHIP_RESET_AFTER" ] && due "$last_chip_reset" "$CHIP_RESET_MIN_GAP"; then
        chip_reset "connected but cut off for $mins min"
        cutoff_recheck "the chip reset"
    elif [ "$cutoff_runs" -eq "$CUTOFF_RECONNECT_AFTER" ] || [ "$DRY_RUN" -eq 1 ]; then
        cutoff_reconnect "$mins"
    fi
}

# ── Main ────────────────────────────────────────────────────────────────────────
if [ "$DRY_RUN" -eq 0 ]; then
    exec 9>"$LOCK_FILE" || exit 0
    command -v flock >/dev/null 2>&1 && { flock -n 9 || exit 0; }
fi
load_state

# A run cut short while the driver's debug log was on: turn it off.
if [ "$fw_debug_on" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    echo 0 > "$FW_DEBUG" 2>/dev/null
    fw_debug_on=0; save_state
    log "turned the WiFi driver's debug log back off (the last run was cut short)"
fi

if ! run_limited 15 nmcli -t general status >/dev/null 2>&1; then
    log "NetworkManager not responding — leaving it to systemd"
    exit 0
fi

# Someone else (the WiFi screen, update.sh) is talking to NetworkManager: stand down.
# Quick queries, like the field logger's every 5 min, are over within seconds, so
# wait those out; a connect from the WiFi screen takes longer than 20 s. (Standing
# down for the logger's queries skipped whole runs and delayed reconnects by 2 min.)
waited=0
while pgrep -x nmcli >/dev/null 2>&1; do
    if [ "$waited" -ge 20 ]; then
        [ "$DRY_RUN" -eq 1 ] && log "another nmcli is running — would stand down"
        exit 0
    fi
    sleep 2; waited=$((waited + 2))
done

state=$(iface_state)
now=$(date +%s)
[ "$DRY_RUN" -eq 1 ] && log "dry run: $IFACE is $state (offline_runs=$offline_runs failed_kicks=$failed_kicks breaks=$breaks)"

case "$state" in
    connected)
        if [ "$offline_since" -gt 0 ]; then
            if [ "$breaks" -gt 0 ]; then
                log "back online (offline ~$(( (now - offline_since) / 60 )) min, after $breaks break(s) from trying)"
            else
                log "back online (offline ~$(( (now - offline_since) / 60 )) min)"
            fi
        fi
        # e.g. connected from the WiFi screen during a break
        if [ "$break_until" -gt 0 ] || [ "$breaks" -gt 0 ]; then end_break; fi
        offline_runs=0; failed_kicks=0; connecting_runs=0; unavailable_runs=0; offline_since=0; breaks=0
        if [ "$DRY_RUN" -eq 1 ]; then
            log "connected. If it went offline, it would try:"
            kick
        fi
        check_cutoff
        ;;
    connecting)
        connecting_runs=$((connecting_runs + 1)); unavailable_runs=0
        [ "$offline_since" -eq 0 ] && offline_since=$now
        if [ "$connecting_runs" -ge "$MAX_CONNECTING_RUNS" ] && due "$last_chip_reset" "$CHIP_RESET_MIN_GAP"; then
            chip_reset "stuck connecting for $connecting_runs runs"
            connecting_runs=0
        fi
        ;;
    disconnected)
        connecting_runs=0; unavailable_runs=0
        offline_runs=$((offline_runs + 1))
        [ "$offline_since" -eq 0 ] && offline_since=$now
        if [ "$break_until" -gt "$now" ]; then
            # On a break: no attempts. Re-assert in case NetworkManager restarted.
            if [ "$DRY_RUN" -eq 1 ]; then
                log "on a break from trying: $(( (break_until - now + 59) / 60 )) min left"
            else
                run_limited 15 nmcli device set "$IFACE" autoconnect no >/dev/null 2>&1
            fi
        elif [ "$break_until" -gt 0 ]; then
            end_break
            log "break over: trying again"
            if kick || try_variants || try_firmware; then
                [ "$DRY_RUN" -eq 0 ] && failed_kicks=0
            elif [ "$kick_tried" -gt 0 ]; then
                start_break
            fi   # nothing saved in range: back to checking every run, no break
        elif [ "$offline_runs" -ge "$GRACE_RUNS" ] || [ "$DRY_RUN" -eq 1 ]; then
            if kick; then
                [ "$DRY_RUN" -eq 0 ] && failed_kicks=0
            else
                failed_kicks=$((failed_kicks + 1))
                if [ $(( now - offline_since )) -ge "$BREAK_AFTER_SECS" ] && [ "$kick_tried" -gt 0 ]; then
                    try_variants || try_firmware || start_break
                elif [ "$failed_kicks" -ge "$CHIP_RESET_AFTER" ] && due "$last_chip_reset" "$CHIP_RESET_MIN_GAP"; then
                    chip_reset "$failed_kicks reconnect rounds failed"
                    failed_kicks=0
                elif [ "$failed_kicks" -ge "$RADIO_CYCLE_AFTER" ] && due "$last_radio_cycle" "$RADIO_CYCLE_MIN_GAP"; then
                    radio_cycle "$failed_kicks reconnect rounds failed"
                    kick && failed_kicks=0
                fi
            fi
        fi
        ;;
    unavailable)
        unavailable_runs=$((unavailable_runs + 1))
        [ "$offline_since" -eq 0 ] && offline_since=$now
        # A kiosk's WiFi radio should never be off (and a reset wouldn't turn it
        # back on: NetworkManager remembers the radio state).
        if [ "$(run_limited 10 nmcli radio wifi 2>/dev/null)" = "disabled" ]; then
            log "WiFi radio was switched off — turning it on"
            [ "$DRY_RUN" -eq 0 ] && run_limited 10 nmcli radio wifi on
        elif [ "$unavailable_runs" -ge "$MAX_UNAVAILABLE_RUNS" ] && due "$last_chip_reset" "$CHIP_RESET_MIN_GAP"; then
            chip_reset "$IFACE unavailable for $unavailable_runs runs"
            unavailable_runs=0
        fi
        ;;
esac

save_state
exit 0
