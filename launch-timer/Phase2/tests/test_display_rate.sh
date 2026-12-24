#!/bin/bash
# Tests for display_rate.sh with fake wlr-randr / nmcli / iw / ip / ping / sudo /
# timeout first on PATH.
#   bash tests/test_display_rate.sh
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../display_rate.sh"
PASS=0; FAIL=0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# wlr-randr: no arguments -> prints $W/randr (exit $W/list_rc); otherwise records
# the call in $W/calls (exit $W/set_rc).
cat > "$T/bin/wlr-randr" <<'EOF'
#!/bin/bash
if [ $# -eq 0 ]; then cat "$W/randr" 2>/dev/null; exit "$(cat "$W/list_rc" 2>/dev/null || echo 0)"; fi
echo "wlr-randr $*" >> "$W/calls"
exit "$(cat "$W/set_rc" 2>/dev/null || echo 0)"
EOF
# nmcli: answers from files in $W; records anything else in $W/calls.
cat > "$T/bin/nmcli" <<'EOF'
#!/bin/bash
case "$*" in
  "-t -f IN-USE,CHAN dev wifi list --rescan no")    cat "$W/inuse" 2>/dev/null ;;
  "-t -f UUID,TYPE con show")                       cat "$W/cons" 2>/dev/null ;;
  "-e no -g connection.autoconnect,802-11-wireless.band,802-11-wireless.ssid con show uuid "*) cat "$W/con_${!#}" 2>/dev/null ;;
  "-t -f SIGNAL,CHAN,SSID dev wifi list --rescan no") cat "$W/scan" 2>/dev/null ;;
  *) echo "nmcli $*" >> "$W/calls" ;;
esac
EOF
# ip: the default route via wlan0 from $W/route; the router's ARP entry from $W/neigh.
cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
case "$1" in neigh) [ -s "$W/neigh" ] && echo "192.168.1.1 dev wlan0 lladdr 02:00:00:00:00:01 $(cat "$W/neigh")" ;;
             *) cat "$W/route" 2>/dev/null ;; esac
EOF
# iw dev wlan0 info: the chip's channel from $W/iw_chan (none if the file is missing).
# iw dev wlan0 link: associated unless $W/iw_scanning (then info shows a scan channel).
cat > "$T/bin/iw" <<'EOF'
#!/bin/bash
if [ "$3" = link ]; then
    if [ -f "$W/iw_scanning" ]; then echo "Not connected."; else printf 'Connected to 00:11:22:33:44:55 (on wlan0)\n\tfreq: 2412.0\n'; fi
    exit 0
fi
printf 'Interface wlan0\n\tifindex 3\n\ttype managed\n'
[ -f "$W/iw_chan" ] && printf '\tchannel %s (2437 MHz), width: 20 MHz, center1: 2437 MHz\n' "$(cat "$W/iw_chan")"
exit 0
EOF
# ping: the router answers unless $W/gw_down; the internet unless $W/net_down.
# $W/break_on_set: neither answers once the rate has been changed.
cat > "$T/bin/ping" <<'EOF'
#!/bin/bash
[ -f "$W/break_on_set" ] && grep -q '^wlr-randr' "$W/calls" && exit 1
case "${!#}" in
  1.1.1.1) [ ! -f "$W/net_down" ] ;;
  *)       [ ! -f "$W/gw_down" ] ;;
esac
EOF
cat > "$T/bin/sudo" <<'EOF'
#!/bin/bash
[ "$1" = "-n" ] && shift
exec "$@"
EOF
cat > "$T/bin/timeout" <<'EOF'
#!/bin/bash
shift; exec "$@"
EOF
chmod +x "$T/bin/"*

dsi() {   # dsi <mode line> [enabled]
    printf '%s\n' 'DSI-1 "(null) (null) (DSI-1)"' '  Make: (null)' '  Physical size: 154x86 mm' \
        "  Enabled: ${2:-yes}" '  Modes:' "    $1" '  Position: 0,0'
}
AT60="800x480 px, 60.028999 Hz (preferred, current)"
AT55="800x480 px, 55.000000 Hz (current)"
hdmi() { printf '%s\n' 'HDMI-A-1 "Dell"' '  Enabled: yes' '  Modes:' '    1920x1080 px, 60.000000 Hz (preferred, current)'; }
saved() {   # saved <uuid> <autoconnect> <band> <ssid>
    echo "$1:802-11-wireless" >> "$W/cons"; printf '%s\n%s\n%s\n' "$2" "$3" "$4" > "$W/con_$1"
}
new() {   # new [mode line]: a fresh unit, connected to nothing
    W="$T/w$RANDOM$RANDOM"; export W; mkdir -p "$W/run"; : > "$W/calls"
    export XDG_RUNTIME_DIR="$W/run" DR_WIFI_UI="$W/wifi_ui"
    echo "lo:loopback" > "$W/cons"; : > "$W/inuse"
    echo "default via 192.168.1.1 dev wlan0 proto dhcp" > "$W/route"
    dsi "${1:-$AT60}" > "$W/randr"
}
on() { echo "*:$1" > "$W/inuse"; echo "$1" > "$W/iw_chan"; }   # connected on channel $1
moved() { echo "$1" > "$W/iw_chan"; }   # router moved to channel $1; NetworkManager still shows the old one
ago() { echo $(( $(date +%s) - $1 )); }
run() { PATH="$T/bin:$PATH" DR_SETTLE=0 DR_RECHECK=0 bash "$SCRIPT" "$@" > "$W/out" 2>&1; echo $? > "$W/rc"; sleep 0.3; }
calls() { cat "$W/calls"; }
said() { grep -c -- "$1" "$W/out"; }
SET55="wlr-randr --output DSI-1 --custom-mode 800x480@55Hz"
SET60="wlr-randr --output DSI-1 --preferred"
check() {
    if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok    $1"
    else FAIL=$((FAIL+1)); echo "  FAIL  $1"; echo "        expected: [$3]"; echo "        actual:   [$2]"; fi
}

echo "── connected, link working"
new; on 6; run
check "ch6 at 60 Hz: nothing, silent" "$(calls)|$(cat "$W/out")" "|"
new; on 2; run
check "ch2 at 60 Hz -> 55 Hz" "$(calls)" "$SET55"
check "  says why" "$(said 'set to 55 Hz (was 60 Hz): connected network is on channel 2')" "1"
check "  remembers when, as a table change" "$(awk '{print $2}' "$W/run/rangetrack-screen-rate")" "table"
new "$AT55"; on 6; run
check "ch6 at 55 Hz -> 60 Hz" "$(calls)" "$SET60"
new "$AT55"; on 157; run
check "5 GHz at 55 Hz -> 60 Hz" "$(calls)" "$SET60"
new; on 11; run
check "ch11 at 60 Hz -> 55 Hz" "$(calls)" "$SET55"
new "$AT55"; on 9; run
check "ch9 at 55 Hz -> 60 Hz" "$(calls)" "$SET60"
new "$AT55"; on 10; run
check "ch10 at 55 Hz: nothing" "$(calls)" ""
new; on 2; echo "$(ago 30) table" > "$W/run/rangetrack-screen-rate"; run
check "changed 30 s ago: waits" "$(calls)" ""
new; on 2; echo "2 60" > "$W/run/rangetrack-screen-keep"; run
check "60 Hz proven on ch2 earlier: kept" "$(calls)" ""
new; on 2; echo "$(ago 200) other" > "$W/run/rangetrack-screen-rate"; run
check "safety net's rate works on ch2: kept, not changed" "$(calls)" ""
check "  remembered for ch2" "$(cat "$W/run/rangetrack-screen-keep")" "2 60"
check "  says so" "$(said 'keeping 60 Hz on channel 2')" "1"
new; on 6; echo "$(ago 9)" > "$W/run/rangetrack-screen-trouble"; run
check "working again: trouble timer cleared" "$([ -e "$W/run/rangetrack-screen-trouble" ] && echo left || echo cleared)" "cleared"

echo "── router moved channel (same BSSID): NetworkManager still shows the old one"
new; on 1; moved 6; run
check "list says ch1, chip says ch6, at 60 Hz: nothing" "$(calls)" ""
new "$AT55"; on 1; moved 6; run
check "list says ch1, chip says ch6, at 55 Hz -> 60 Hz" "$(calls)" "$SET60"
check "  names the chip's channel" "$(said 'connected network is on channel 6')" "1"
new; on 6; moved 2; touch "$W/gw_down" "$W/net_down"; run
check "cut off: decides by the chip's channel (2) -> 55 Hz" "$(calls)" "$SET55"
new; on 2; rm -f "$W/iw_chan"; run
check "chip gives no channel: NetworkManager's is used" "$(calls)" "$SET55"
new; on 2; moved 120; touch "$W/iw_scanning"; run
check "chip not associated (scanning ch120): NetworkManager's is used" "$(calls)" "$SET55"

echo "── a change that breaks a working connection is undone"
new; on 1; rm -f "$W/iw_chan"; touch "$W/break_on_set"; run
check "ch1 (stale) at 60 -> 55 Hz, router stops answering -> back to 60 Hz" "$(calls)" "$SET55
$SET60"
check "  says so" "$(said 'router stopped answering at 55 Hz on channel 1: back to 60 Hz')" "1"
check "  60 Hz kept for that channel" "$(cat "$W/run/rangetrack-screen-keep")" "1 60"
check "  recorded as the other rate" "$(awk '{print $2}' "$W/run/rangetrack-screen-rate")" "other"
rm -f "$W/break_on_set"; : > "$W/calls"; dsi "$AT60" > "$W/randr"; run
check "  next minute: left alone" "$(calls)|$(cat "$W/out")" "|"
new; on 2; run
check "change that keeps the connection: stays (one change only)" "$(calls)" "$SET55"
check "  nothing kept" "$([ -e "$W/run/rangetrack-screen-keep" ] && echo kept || echo none)" "none"

echo "── connected but cut off (router doesn't answer)"
new; on 2; touch "$W/gw_down" "$W/net_down"; run
check "ch2 at 60 Hz, no answer -> 55 Hz" "$(calls)" "$SET55"
check "  says why" "$(said "connected network on channel 2 doesn't answer")" "1"
new; on 6; touch "$W/gw_down" "$W/net_down"; echo REACHABLE > "$W/neigh"; echo "$(ago 400)" > "$W/run/rangetrack-screen-trouble"; run
check "router and internet ignore ping, router answers ARP: working, nothing" "$(calls)" ""
check "  trouble timer cleared" "$([ -e "$W/run/rangetrack-screen-trouble" ] && echo left || echo cleared)" "cleared"
new; on 6; touch "$W/gw_down" "$W/net_down"; echo FAILED > "$W/neigh"; echo "$(ago 400)" > "$W/run/rangetrack-screen-trouble"; run
check "no ARP answer either: cut off as before" "$(calls)" "$SET55"
new; on 6; touch "$W/gw_down"; run
check "router ignores ping but internet works: nothing" "$(calls)" ""
new; on 6; touch "$W/gw_down" "$W/net_down"; echo "$(ago 400)" > "$W/run/rangetrack-screen-trouble"; run
check "ch6 at 60 Hz cut off 6+ min -> tries 55 Hz" "$(calls)" "$SET55"
check "  says it's trying the other rate" "$(said 'trying the other rate')" "1"
check "  remembered as the other rate" "$(awk '{print $2}' "$W/run/rangetrack-screen-rate")" "other"
new; on 36; touch "$W/gw_down" "$W/net_down"; echo "$(ago 400)" > "$W/run/rangetrack-screen-trouble"; run
check "5 GHz (ch36) at 60 Hz cut off 6+ min: no rate change (replay of 2026-11-28)" "$(calls)" ""
check "  and no trouble timer left" "$([ -e "$W/run/rangetrack-screen-trouble" ] && echo left || echo cleared)" "cleared"
new "$AT55"; on 36; touch "$W/gw_down" "$W/net_down"; run
check "5 GHz cut off at 55 Hz -> back to 60 Hz, nothing else" "$(calls)" "$SET60"

echo "── offline"
new; saved u1 yes "" "Home Net"; printf '%s\n' "90:6:Neighbour" "72:1:Home Net" > "$W/scan"; run
check "saved network on ch1 -> 55 Hz, then brings that profile up" "$(calls)" "$SET55
nmcli connection up uuid u1"
check "  says why" "$(said 'saved network in sight is on channel 1')" "1"
new; saved u1 yes "" "Home Net"; echo "72:1:Home Net" > "$W/scan"; date +%s > "$W/wifi_ui"; run
check "WiFi screen in use: rate set, but no nudge" "$(calls)" "$SET55"
new; saved u1 yes "" "Home"; printf '%s\n' "90:44:Home" "60:1:Home" > "$W/scan"; run
check "same network stronger on 5 GHz: its 2.4 GHz channel decides" "$(head -n 1 "$W/calls")" "$SET55"
new; saved u1 yes "a" "Home"; echo "80:1:Home" > "$W/scan"; run
check "profile limited to 5 GHz: its 2.4 GHz signal ignored" "$(calls)" ""
new; saved u1 yes "" "Home"; saved u2 yes "" "Phone"; printf '%s\n' "40:1:Home" "70:6:Phone" > "$W/scan"; run
check "two saved networks: the stronger (ch6) wins -> nothing" "$(calls)" ""
new; saved u1 no "" "Home"; echo "80:1:Home" > "$W/scan"; run
check "network not set to auto-connect: ignored" "$(calls)" ""
new; saved u1 yes "" "Home"; echo "80:1:Elsewhere" > "$W/scan"; echo "$(ago 900)" > "$W/run/rangetrack-screen-trouble"; run
check "nothing saved in sight: nothing" "$(calls)" ""
check "  and the 5-minute timer starts over" "$([ -e "$W/run/rangetrack-screen-trouble" ] && echo left || echo cleared)" "cleared"
new; saved u1 yes "" 'My:Net\x'; printf '%s\n' '80:3:My\:Net\\x' > "$W/scan"; run
check "SSID with ':' and '\\' (escaped by nmcli)" "$(head -n 1 "$W/calls")" "$SET55"

echo "── safety net"
new "$AT55"; saved u1 yes "" "Home"; echo "80:1:Home" > "$W/scan"; echo "$(ago 100)" > "$W/run/rangetrack-screen-trouble"; run
check "offline 100 s at the table's rate: waits" "$(calls)" ""
new "$AT55"; saved u1 yes "" "Home"; echo "80:1:Home" > "$W/scan"; echo "$(ago 400)" > "$W/run/rangetrack-screen-trouble"; run
check "offline 6+ min at the table's rate -> the other rate, then brings the profile up" "$(calls)" "$SET60
nmcli connection up uuid u1"
check "  timer restarted" "$(( $(date +%s) - $(cat "$W/run/rangetrack-screen-trouble") < 5 ))" "1"
new; saved u1 yes "" "Home"; echo "80:1:Home" > "$W/scan"; echo "$(ago 200) other" > "$W/run/rangetrack-screen-rate"; run
check "the other rate didn't help either -> back to the table's rate" "$(head -n 1 "$W/calls")" "$SET55"
new; saved u1 yes "" "Home"; echo "80:1:Home" > "$W/scan"; echo "1 60" > "$W/run/rangetrack-screen-keep"; run
check "rate proven on that channel earlier is used offline too" "$(calls)" ""
new; saved u1 yes "" "Home"; echo "80:1:Home" > "$W/scan"; touch "$W/run/rangetrack-screen-trouble"; run
check "empty timer file at the wrong rate -> table's rate" "$(head -n 1 "$W/calls")" "$SET55"

echo "── WiFi screen (--channel)"
new; on 6; echo "$(ago 10) table" > "$W/run/rangetrack-screen-rate"; run --channel 3
check "--channel 3 -> 55 Hz at once, even right after a change; no nudge" "$(calls)" "$SET55"
check "  says why" "$(said 'network to connect to is on channel 3')" "1"
new "$AT55"; run --channel 6
check "--channel 6 at 55 Hz -> 60 Hz" "$(calls)" "$SET60"
new; run --channel 44
check "--channel 44 (5 GHz): nothing" "$(calls)" ""
new; run --channel x
check "--channel x: exit 2, nothing" "$(cat "$W/rc")|$(calls)" "2|"

echo "── not this screen / no session / failures"
new; hdmi > "$W/randr"; on 2; run
check "HDMI only: nothing" "$(calls)" ""
new; dsi "$AT60" no > "$W/randr"; on 2; run
check "screen switched off: nothing" "$(calls)" ""
new; dsi "720x1280 px, 60.000000 Hz (preferred, current)" > "$W/randr"; on 2; run
check "other panel: nothing" "$(calls)" ""
new; { hdmi; dsi "$AT60"; } > "$W/randr"; on 1; run
check "HDMI listed first: only DSI-1 changes" "$(calls)" "$SET55"
new; echo 1 > "$W/list_rc"; on 2; run
check "no Wayland session: exit 0, nothing, silent" "$(cat "$W/rc")|$(calls)|$(cat "$W/out")" "0||"
new; echo 1 > "$W/set_rc"; saved u1 yes "" "Home"; echo "80:2:Home" > "$W/scan"; run
check "setting the rate fails: says so, exit 0" "$(cat "$W/rc")|$(said 'could not set DSI-1 to 55 Hz')" "0|1"
check "  no change recorded, no nudge" "$([ -e "$W/run/rangetrack-screen-rate" ] && echo yes || echo no)|$(grep -c 'connection up' "$W/calls")" "no|0"
new; on 2
mkdir -p "$T/nobin"; for c in timeout nmcli sudo ip ping; do ln -sf "$T/bin/$c" "$T/nobin/$c"; done
for c in bash awk grep sed date id cat printf rm; do p=$(command -v "$c") && ln -sf "$p" "$T/nobin/$c"; done
PATH="$T/nobin" bash "$SCRIPT" > "$W/out" 2>&1; echo $? > "$W/rc"
check "wlr-randr not installed: exit 0, silent" "$(cat "$W/rc")|$(cat "$W/out")" "0|"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
