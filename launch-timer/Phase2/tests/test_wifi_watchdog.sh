#!/bin/bash
# Tests for wifi_watchdog.sh against a simulated NetworkManager.
#   bash tests/test_wifi_watchdog.sh
# Fake nmcli/systemctl/pgrep/rfkill/sleep are put first on PATH; every command the
# watchdog issues is recorded in $W/calls so each test can assert what it did.
# Plain bash 3.2 (macOS) as well as bash 5 (the Pi).

HERE="$(cd "$(dirname "$0")" && pwd)"
WATCHDOG="$HERE/../wifi_watchdog.sh"
PASS=0; FAIL=0

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# ── Fake nmcli: reads/writes the simulated world in $W ─────────────────────────
cat > "$T/bin/nmcli" <<'NMCLI'
#!/bin/bash
echo "nmcli $*" >> "$W/calls"
esc() { sed -e 's/\\/\\\\/g' -e 's/:/\\:/g'; }      # nmcli terse escaping
args=" $* "
case "$args" in
  *" device set wlan0 autoconnect "*) echo "${!#}" > "$W/dev_autoconnect"; exit 0 ;;
  *" connection modify --temporary uuid "*)
      [ -f "$W/modify_fails" ] && exit 1
      while [ "$1" != uuid ]; do shift; done; d="$W/profiles/$2"; shift 2
      while [ $# -ge 2 ]; do
        case "$1" in
          802-11-wireless-security.pmf) echo "$2" > "$d/pmf" ;;
          802-11-wireless.cloned-mac-address) printf '%s\n' "$2" > "$d/cloned_mac" ;;
          *) echo "UNHANDLED nmcli modify $1" >> "$W/calls"; exit 99 ;;
        esac
        shift 2
      done
      exit 0 ;;
  *" general status "*) [ -f "$W/nm_running" ] && { echo "connected:full"; exit 0; }; exit 8 ;;
  *" -f DEVICE,STATE device "*)
      if [ "$(cat "$W/radio" 2>/dev/null)" = disabled ]; then echo "wlan0:unavailable"
      elif [ -d "$W/sys/class/net/wlan0" ]; then echo "wlan0:$(cat "$W/state")"; fi
      echo "lo:connected (externally)"; exit 0 ;;
  *" device wifi list "*) cat "$W/visible" 2>/dev/null | esc; exit 0 ;;
  *" device wifi rescan "*) exit 0 ;;
  *" -f UUID,DEVICE connection show --active "*)
      [ -f "$W/active_uuid" ] && echo "$(cat "$W/active_uuid"):wlan0"
      echo "lo-uuid-0000:lo"; exit 0 ;;
  *" -f UUID,TYPE connection show "*)
      for d in "$W"/profiles/*/; do u=$(basename "$d"); echo "$u:$(cat "$d/type")"; done
      echo "lo-uuid-0000:loopback"; exit 0 ;;
  *" -g "*" connection show uuid "*)
      prop=$2; uuid=${!#}; d="$W/profiles/$uuid"
      case "$prop" in
        connection.id) f=id ;; 802-11-wireless.ssid) f=ssid ;;
        connection.autoconnect-priority) f=priority ;; connection.autoconnect) f=autoconnect ;;
        802-11-wireless.hidden) f=hidden ;; connection.timestamp) f=timestamp ;;
        802-11-wireless-security.key-mgmt) f=keymgmt ;; 802-11-wireless-security.pmf) f=pmf ;;
        802-11-wireless.cloned-mac-address) f=cloned_mac ;;
        *) exit 10 ;;
      esac
      [ -f "$d/$f" ] && cat "$d/$f" | esc || echo ""; exit 0 ;;
  *" connection up uuid "*)
      uuid=${!#}; d="$W/profiles/$uuid"; rc=$(cat "$W/up_rc_$uuid" 2>/dev/null || echo 4)
      # A router that only answers another MAC / only works with PMF off
      [ -f "$W/fixed_by_mac" ] && [ "$(cat "$d/cloned_mac" 2>/dev/null)" = stable ] && rc=0
      [ -f "$W/fixed_by_pmf" ] && [ "$(cat "$d/pmf" 2>/dev/null)" = disable ] && rc=0
      echo "attempt $uuid fwdebug=$(cat "$W/fw_debug" 2>/dev/null) autoconnect=$(cat "$W/dev_autoconnect")" >> "$W/calls"
      # A cut-off link that a reconnect clears
      [ "$rc" = 0 ] && [ -f "$W/fixed_by_reconnect" ] && rm -f "$W/gw_down" "$W/net_down" && echo REACHABLE > "$W/neigh"
      if [ "$rc" = 0 ]; then echo connected > "$W/state"; echo "Connection successfully activated"
      else echo "Error: Connection activation failed: (7) Secrets were required, but not provided." >&2; fi
      exit "$rc" ;;
  *" radio wifi on "*) echo enabled > "$W/radio"
      [ -f "$W/fixed_by_radio_cycle" ] && for d in "$W"/profiles/*/; do echo 0 > "$W/up_rc_$(basename "$d")"; done
      exit 0 ;;
  *" radio wifi off "*) echo disabled > "$W/radio"; exit 0 ;;
  *" radio wifi "*) cat "$W/radio" 2>/dev/null || echo enabled; exit 0 ;;
esac
echo "UNHANDLED nmcli $*" >> "$W/calls"; exit 99
NMCLI
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$W/calls"
EOF
cat > "$T/bin/pgrep" <<'EOF'
#!/bin/bash
# update.sh running: $W/update_running
case "$*" in *update.sh*) [ -f "$W/update_running" ]; exit ;; esac
# Another nmcli is running: for good (other_nmcli), or for the next N checks (other_nmcli_checks)
n=$(cat "$W/other_nmcli_checks" 2>/dev/null)
if [ "${n:-0}" -gt 0 ]; then echo $((n - 1)) > "$W/other_nmcli_checks"; exit 0; fi
[ -f "$W/other_nmcli" ]
EOF
cat > "$T/bin/update-alternatives" <<'EOF'
#!/bin/bash
# Fake firmware choice: $W/fw_value is the current one; no file = no such group
echo "update-alternatives $*" >> "$W/calls"
FW=/lib/firmware/cypress/cyfmac43455-sdio
case "$1" in
  --query) [ -f "$W/fw_value" ] || exit 2
      printf 'Name: cyfmac43455-sdio.bin\nStatus: auto\nBest: %s\nValue: %s\n\n' "$FW-standard.bin" "$(cat "$W/fw_value")"
      printf 'Alternative: %s\nPriority: 10\n\nAlternative: %s\nPriority: 50\n' "$FW-minimal.bin" "$FW-standard.bin" ;;
  --set) [ -f "$W/fw_value" ] || exit 2; echo "$3" > "$W/fw_value"
      # A router this Pi can only join on the other firmware
      [ -f "$W/fixed_by_firmware" ] && [ "$3" = "$(cat "$W/fixed_by_firmware")" ] \
          && for d in "$W"/profiles/*/; do echo 0 > "$W/up_rc_$(basename "$d")"; done
      exit 0 ;;
  *) exit 2 ;;
esac
EOF
cat > "$T/bin/rfkill" <<'EOF'
#!/bin/bash
echo "rfkill $*" >> "$W/calls"
EOF
cat > "$T/bin/modprobe" <<'EOF'
#!/bin/bash
# Fake driver: a vendor module (brcmfmac_wcc, or the one named in $W/addon) holds
# brcmfmac and is listed in its holders/, like the real kernel modules.
echo "modprobe $*" >> "$W/calls"
M="${W:?}/sys/module"; N="${W:?}/sys/class/net"; ADDON=$(cat "$W/addon" 2>/dev/null || echo brcmfmac_wcc)
if [ "$1" = "-r" ]; then
    m="${2:?}"
    [ -d "$M/$m" ] || { echo "modprobe: FATAL: Module $m not found." >&2; exit 1; }
    if [ "$m" = brcmfmac ]; then
        for a in $(ls "$M/brcmfmac/holders" 2>/dev/null); do
            [ -d "$M/$a" ] && { echo "modprobe: FATAL: Module brcmfmac is in use." >&2; exit 1; }
        done
        rm -r "${M:?}/brcmfmac"; rmdir "${N:?}/wlan0" 2>/dev/null || rm -r "${N:?}/wlan0" 2>/dev/null
        exit 0
    fi
    [ -f "$W/addon_stuck" ] && { echo "modprobe: FATAL: Module $m is in use." >&2; exit 1; }
    rmdir "${M:?}/$m"; rm -f "${M:?}/brcmfmac/holders/$m"
    exit 0
fi
mkdir -p "$M/$1"
case "$1" in brcmfmac_*) mkdir -p "$M/brcmfmac/holders"; touch "$M/brcmfmac/holders/$1" ;; esac
if [ "$1" = brcmfmac ]; then
    [ -f "$W/no_addon_autoload" ] || { mkdir -p "$M/$ADDON" "$M/brcmfmac/holders"; touch "$M/brcmfmac/holders/$ADDON"; }
    [ -f "$W/chip_dead" ] || mkdir -p "$N/wlan0"
    [ -f "$W/fixed_by_chip_reset" ] && for d in "$W"/profiles/*/; do echo 0 > "$W/up_rc_$(basename "$d")"; done
    [ -f "$W/cutoff_fixed_by_chip_reset" ] && rm -f "$W/gw_down" "$W/net_down" "$W/arp_down" && echo REACHABLE > "$W/neigh"
fi
exit 0
EOF
cat > "$T/bin/journalctl" <<'EOF'
#!/bin/bash
echo "journalctl $*" >> "$W/calls"
case " $* " in *" -k "*) cat "$W/kernel_log" 2>/dev/null ;; esac
EOF
# ip: the default route from $W/route; the router's ARP state from $W/neigh
# (a chip reset or a flush forgets it until the router answers again).
cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
echo "ip $*" >> "$W/calls"
case "$*" in
  "-4 route show default dev wlan0") cat "$W/route" 2>/dev/null ;;
  "neigh flush to "*) [ -f "$W/arp_down" ] && echo FAILED > "$W/neigh" ;;
  "neigh show to "*|"neigh show dev wlan0") [ -s "$W/neigh" ] && echo "192.168.1.1 dev wlan0 lladdr 02:00:00:00:00:01 $(cat "$W/neigh")" ;;
  *) echo "UNHANDLED ip $*" >> "$W/calls"; exit 99 ;;
esac
exit 0
EOF
# ping: the router answers unless $W/gw_down; the internet unless $W/net_down.
cat > "$T/bin/ping" <<'EOF'
#!/bin/bash
echo "ping $*" >> "$W/calls"
# $W/scenario: what each ping does to the counters while cut off
bump() { echo $(( $(cat "$1") + 1 )) > "$1"; }
if [ -f "$W/scenario" ] && [ "${!#}" != 1.1.1.1 ]; then
    S="$W/sys/class/net/wlan0/statistics"; bump "$S/tx_packets"
    case "$(cat "$W/scenario")" in
      chip_stuck) ;;
      ap_noack)   bump "$W/chip_tx"; bump "$W/chip_txfail" ;;
      ap_silent)  bump "$W/chip_tx" ;;
      rx_stuck)   bump "$W/chip_tx"; bump "$W/chip_rx" ;;
      beyond)     bump "$W/chip_tx"; bump "$W/chip_rx"; bump "$S/rx_packets" ;;
    esac
fi
case "${!#}" in
  1.1.1.1) [ ! -f "$W/net_down" ] ;;
  *)       [ ! -f "$W/gw_down" ] ;;
esac
EOF
# iw: the chip's counters for its link to the access point, from $W/chip_* (none if unset)
cat > "$T/bin/iw" <<'EOF'
#!/bin/bash
echo "iw $*" >> "$W/calls"
case "$*" in
  "dev wlan0 station dump")
      [ -f "$W/chip_tx" ] || exit 0
      printf 'Station 02:00:00:00:00:aa (on wlan0)\n\tinactive time:\t%s ms\n\trx packets:\t%s\n\ttx packets:\t%s\n\ttx failed:\t%s\n\tsignal:  \t-29 dBm\n\tauthorized:\tyes\n' \
          "$(cat "$W/chip_idle" 2>/dev/null || echo 0)" "$(cat "$W/chip_rx")" "$(cat "$W/chip_tx")" "$(cat "$W/chip_txfail")" ;;
  "dev wlan0 link") echo "Connected to 02:00:00:00:00:aa (on wlan0)" ;;
  *) echo "UNHANDLED iw $*" >> "$W/calls"; exit 99 ;;
esac
EOF
cat > "$T/bin/reboot-fake" <<'EOF'
#!/bin/bash
echo "REBOOT" >> "$W/calls"
EOF
cat > "$T/bin/sleep" <<'EOF'
#!/bin/bash
# Instant; optionally kills the watchdog during its 60s WiFi-off (simulates being cut short)
if [ "$1" = 60 ] && [ -f "$W/kill_during_radio_off" ]; then rm -f "$W/kill_during_radio_off"; kill -9 $PPID; fi
[ "$1" = 10 ] && [ -f "$W/fw_debug" ] && echo "fw_debug during 10s wait: $(cat "$W/fw_debug")" >> "$W/calls"
exit 0
EOF
chmod +x "$T/bin/"*

# ── Helpers ────────────────────────────────────────────────────────────────────
new_world() {   # fresh simulated unit: NM up, wlan0 in state $1
    W="$T/w$RANDOM$RANDOM"; export W
    mkdir -p "$W/profiles"; : > "$W/calls"
    touch "$W/nm_running"; echo "${1:-connected}" > "$W/state"; : > "$W/visible"; echo enabled > "$W/radio"
    echo yes > "$W/dev_autoconnect"
    mkdir -p "$W/sys/module/brcmfmac/holders" "$W/sys/module/brcmfmac_wcc" "$W/sys/module/brcmutil" "$W/sys/class/net/wlan0"
    touch "$W/sys/module/brcmfmac/holders/brcmfmac_wcc"
    export WATCHDOG_STATE="$W/wd.state" WATCHDOG_LOCK="$W/wd.lock" WATCHDOG_LOG="$W/wd.log"
    export WATCHDOG_SYS_MODULE="$W/sys/module" WATCHDOG_SYS_NET="$W/sys/class/net"
    # Never the real driver: no debug parameter unless a test creates this file
    export WATCHDOG_FW_DEBUG="$W/fw_debug" WATCHDOG_DIAG_LOG="$W/wd_diag.log"
    # The router and internet answer; restarts are recorded, never real
    echo "default via 192.168.1.1 dev wlan0 proto dhcp metric 600" > "$W/route"; echo REACHABLE > "$W/neigh"
    export WATCHDOG_REBOOT_STAMP="$W/last_restart" WATCHDOG_REBOOT_CMD="$T/bin/reboot-fake"
    export WATCHDOG_DEBUGFS="$W/debugfs"
}
chip_world() {  # chip_world <scenario>: counters the snapshot can read, and what pings do to them
    local S="$W/sys/class/net/wlan0/statistics"; mkdir -p "$S" "$W/debugfs"
    echo 1000 > "$S/tx_packets"; echo 2000 > "$S/rx_packets"; for f in tx_dropped rx_dropped tx_errors; do echo 0 > "$S/$f"; done
    echo 100 > "$W/chip_tx"; echo 200 > "$W/chip_rx"; echo 0 > "$W/chip_txfail"
    printf 'intrcount:    5043\nfcqueued:     4870\ntx_sderrs:    0\nfc_xoff:      0\n' > "$W/debugfs/counters"
    echo "$1" > "$W/scenario"
}
use_addon() {   # use_addon <module>: this vendor module holds brcmfmac instead of brcmfmac_wcc
    rmdir "${W:?}/sys/module/brcmfmac_wcc"; rm -f "${W:?}/sys/module/brcmfmac/holders/brcmfmac_wcc"
    mkdir -p "$W/sys/module/$1"; touch "$W/sys/module/brcmfmac/holders/$1"; echo "$1" > "$W/addon"
}
cut_off() {     # connected on "HomeNet 2.4", but nothing gets through, not even ARP
    echo u24 > "$W/active_uuid"; touch "$W/gw_down" "$W/net_down" "$W/arp_down"; echo FAILED > "$W/neigh"
}
cut_since() {   # cut_since <seconds ago> <runs so far>
    printf 'cutoff_since=%s\ncutoff_runs=%s\nlast_chip_reset=%s\n' $(( $(date +%s) - $1 )) "$2" "${3:-0}" > "$WATCHDOG_STATE"
}
restarts() { exact 'REBOOT'; }
profile() {     # profile <uuid> <name> <ssid> <priority> [timestamp] [autoconnect] [hidden] [key-mgmt]
    local d="$W/profiles/$1"; mkdir -p "$d"
    echo 802-11-wireless > "$d/type"; echo "$2" > "$d/id"; echo "$3" > "$d/ssid"
    echo "$4" > "$d/priority"; echo "${5:-0}" > "$d/timestamp"
    echo "${6:-yes}" > "$d/autoconnect"; echo "${7:-no}" > "$d/hidden"
    echo "${8-wpa-psk}" > "$d/keymgmt"; echo 0 > "$d/pmf"; echo "" > "$d/cloned_mac"
}
offline_20min() {   # state of a unit offline 21+ min, WiFi off/on and chip reset already done
    local n; n=$(date +%s)
    printf 'offline_runs=10\nfailed_kicks=2\noffline_since=%s\nlast_radio_cycle=%s\nlast_chip_reset=%s\n' \
        $((n - 1300)) "$n" "$n" > "$WATCHDOG_STATE"
}
offline_hour() {    # a unit offline 70 min whose second break just ended
    local n; n=$(date +%s)
    printf 'offline_runs=30\nfailed_kicks=2\noffline_since=%s\nlast_radio_cycle=%s\nlast_chip_reset=%s\nbreak_until=%s\nbreaks=2\n' \
        $((n - 4200)) "$n" "$n" $((n - 1)) > "$WATCHDOG_STATE"
    echo no > "$W/dev_autoconnect"
}
FWDIR=/lib/firmware/cypress/cyfmac43455-sdio
firmwares() { echo "$FWDIR-standard.bin" > "$W/fw_value"; }   # the chip's two firmwares, standard in use
fw_now()    { basename "$(cat "$W/fw_value")"; }
fw_sets()   { count 'update-alternatives --set'; }
on_break() {        # state of a unit partway through a break
    printf 'break_until=%s\nbreaks=1\noffline_runs=12\noffline_since=%s\n' \
        $(( $(date +%s) + 600 )) $(( $(date +%s) - 1500 )) > "$WATCHDOG_STATE"
}
break_ends() { sed -i.bak "s/^break_until=.*/break_until=$(( $(date +%s) - 1 ))/" "$WATCHDOG_STATE"; }
break_mins() { echo $(( ($(st break_until) - $(date +%s) + 30) / 60 )); }
visible() { printf '%s\n' "$@" > "$W/visible"; }
up_ok()   { echo 0 > "$W/up_rc_$1"; }
run()     { PATH="$T/bin:$PATH" bash "$WATCHDOG" "$@" > "$W/out" 2>&1; }
ups()     { grep -o 'connection up uuid [^ ]*' "$W/calls" | awk '{print $4}' | tr '\n' ' ' | sed 's/ $//'; }
count()   { grep -c -- "$1" "$W/calls"; }
exact()   { grep -cx -- "$1" "$W/calls"; }
radio_cycles() { exact 'nmcli radio wifi off'; }
chip_resets()  { exact 'modprobe brcmfmac'; }
st()      { grep "^$1=" "$WATCHDOG_STATE" 2>/dev/null | cut -d= -f2; }
check() {       # check <description> <actual> <expected>
    if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok    $1"
    else FAIL=$((FAIL+1)); echo "  FAIL  $1"; echo "        expected: [$3]"; echo "        actual:   [$2]"; fi
}
field_networks() {   # a real field setup
    profile u24 "HomeNet 2.4" "HomeNet 2.4" 20 1792195000
    profile uent "HomeNet Guest" "HomeNet Guest" 10 1792195800
    profile ux "Phone Hotspot" "Phone Hotspot" 0 1791000000
}

# ── Tests ──────────────────────────────────────────────────────────────────────
echo "1. connected: does nothing"
new_world connected; field_networks; visible "HomeNet 2.4" "HomeNet Guest"
run; run
check "no connection attempts" "$(ups)" ""
check "no restarts" "$(count 'systemctl restart')" "0"
check "offline counter stays 0" "$(st offline_runs)" "0"

echo "2. disconnected: waits one run, then connects the best network in range"
new_world disconnected; field_networks; visible "HomeNet Guest" "HomeNet 2.4" "Neighbor-WiFi"; up_ok u24
run
check "run 1: grace, no attempt" "$(ups)" ""
run
check "run 2: tries highest priority first" "$(ups)" "u24"
check "rescans before choosing" "$(count 'device wifi rescan')" "1"
check "logged success" "$(grep -c 'connected to "HomeNet 2.4"' "$WATCHDOG_LOG")" "1"
run
check "run 3: connected -> counters reset" "$(st offline_runs),$(st failed_kicks)" "0,0"
check "logged back-online" "$(grep -c 'back online' "$WATCHDOG_LOG")" "1"

echo "3. best network fails -> falls back to the next one in the same run"
new_world disconnected; field_networks; visible "HomeNet 2.4" "HomeNet Guest"; up_ok uent
run; run
check "order: 2.4 then Entry" "$(ups)" "u24 uent"
check "failure reason logged" "$(grep -c 'failed: Error: Connection activation failed' "$WATCHDOG_LOG")" "1"
check "failed_kicks not counted on success" "$(st failed_kicks)" "0"

echo "4. equal priority -> most recently used first"
new_world disconnected
profile old "Old" "NetOld" 5 1000; profile new "New" "NetNew" 5 9000; visible NetOld NetNew
run; run
check "newer first" "$(ups)" "new old"

echo "5. saved network not in range -> not attempted"
new_world disconnected; field_networks; visible "Neighbor-WiFi" "SomeoneElse"
run; run
check "no attempts" "$(ups)" ""
check "logs why" "$(grep -c 'no saved network in range' "$WATCHDOG_LOG")" "1"

echo "6. hidden network -> attempted even though a scan can't see it"
new_world disconnected; profile hid "Hidden" "HiddenNet" 0 0 yes yes; visible "Neighbor-WiFi"
run; run
check "hidden attempted" "$(ups)" "hid"

echo "7. autoconnect=no -> left alone"
new_world disconnected; profile manual "Manual" "ManualNet" 50 0 no; profile auto "Auto" "AutoNet" 1
visible ManualNet AutoNet
run; run
check "only the auto profile" "$(ups)" "auto"

echo "8. awkward names: apostrophe, colon, spaces"
new_world disconnected
profile q "I don't know" "I don't know" 3; profile c "Weird:Net" "Weird:Net" 2; profile s "My Home  WiFi" "My Home  WiFi" 1
visible "I don't know" "Weird:Net" "My Home  WiFi"
run; run
check "all three matched, in priority order" "$(ups)" "q c s"
check "name with apostrophe logged intact" "$(grep -c "connecting \"I don't know\"" "$WATCHDOG_LOG")" "1"

echo "9. stuck connecting -> one chip reset, then rate limited"
new_world "connecting (configuring)"; field_networks
i=0; while [ $i -lt 8 ]; do run; i=$((i+1)); done
check "chip reset after 8 runs" "$(chip_resets)" "1"
check "NetworkManager restarted with it" "$(count 'systemctl restart NetworkManager')" "1"
i=0; while [ $i -lt 8 ]; do run; i=$((i+1)); done
check "no second reset within the hour" "$(chip_resets)" "1"

echo "10. WiFi screen (another nmcli) running -> stands down completely"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/other_nmcli"
run; run; run
check "no attempts" "$(ups)" ""
check "counters untouched" "$(st offline_runs)" ""

echo "10b. a quick nmcli query (the field logger's) is waited out, not a reason to skip the run"
new_world disconnected; field_networks; visible "HomeNet 2.4"; echo 3 > "$W/other_nmcli_checks"
run
check "the run counted" "$(st offline_runs)" "1"
check "waited for it to finish" "$(cat "$W/other_nmcli_checks")" "0"
echo 3 > "$W/other_nmcli_checks"; up_ok u24; run
check "and acts on schedule" "$(ups)" "u24"

echo "11. every attempt fails -> WiFi off/on after 3 rounds, chip reset after 6, both rate limited"
new_world disconnected; field_networks; visible "HomeNet 2.4" "HomeNet Guest"
i=0; while [ $i -lt 3 ]; do run; i=$((i+1)); done          # grace + 2 failed rounds
check "nothing drastic yet" "$(radio_cycles)/$(chip_resets)" "0/0"
run                                                          # 3rd failed round
check "WiFi switched off and back on" "$(radio_cycles)/$(exact 'nmcli radio wifi on')" "1/1"
check "radio left on" "$(cat "$W/radio")" "enabled"
check "retried straight after the off/on" "$(grep -c 'connecting "HomeNet 2.4"' "$WATCHDOG_LOG")" "4"
i=0; while [ $i -lt 3 ]; do run; i=$((i+1)); done          # rounds 4-6
check "chip reset after 6 rounds" "$(chip_resets)" "1"
check "driver unloaded in the right order, then reloaded" "$(grep -E '^modprobe' "$W/calls" | tr '\n' '|')" "modprobe -r brcmfmac_wcc|modprobe -r brcmfmac|modprobe brcmfmac|"
check "rfkill unblock + NetworkManager restart" "$(exact 'rfkill unblock wifi')/$(count 'systemctl restart NetworkManager')" "1/1"
check "logged the chip came back" "$(grep -c 'WiFi chip is back' "$WATCHDOG_LOG")" "1"
i=0; while [ $i -lt 12 ]; do run; i=$((i+1)); done
check "no repeats inside their limits" "$(radio_cycles)/$(chip_resets)" "1/1"
sed -i.bak "s/^last_radio_cycle=.*/last_radio_cycle=$(( $(date +%s) - 1900 ))/" "$WATCHDOG_STATE"; run
check "WiFi off/on allowed again after 30 min" "$(radio_cycles)" "2"
sed -i.bak "s/^last_chip_reset=.*/last_chip_reset=$(( $(date +%s) - 3700 ))/" "$WATCHDOG_STATE"; run
check "chip reset allowed again after an hour" "$(chip_resets)" "2"

echo "12. NetworkManager not running -> no action"
new_world disconnected; field_networks; visible "HomeNet 2.4"; rm "$W/nm_running"
run; run
check "no attempts" "$(ups)" ""
check "exit quietly with a log line" "$(grep -c 'not responding' "$WATCHDOG_LOG")" "2"

echo "13. wlan0 unavailable"
new_world unavailable; echo disabled > "$W/radio"
run
check "radio off -> turned on" "$(exact 'nmcli radio wifi on')" "1"
new_world unavailable
i=0; while [ $i -lt 5 ]; do run; i=$((i+1)); done
check "radio on but device unavailable for 5 runs -> chip reset" "$(chip_resets)" "1"

echo "14. log stays bounded"
new_world disconnected; field_networks; visible "ATT"
i=0; while [ $i -lt 2500 ]; do echo "old line $i"; i=$((i+1)); done > "$WATCHDOG_LOG"
run; run
lines=$(wc -l < "$WATCHDOG_LOG" | tr -d ' ')
check "trimmed to <=1001 lines" "$([ "$lines" -le 1001 ] && echo yes || echo "no ($lines)")" "yes"

echo "15. corrupt/hostile state file is ignored"
new_world disconnected; field_networks; visible "HomeNet 2.4"
printf 'offline_runs=1;touch %s/pwned\nfailed_kicks=$(touch %s/pwned2)\ngarbage\noffline_runs=1\n' "$W" "$W" > "$WATCHDOG_STATE"
run
check "nothing executed from state file" "$([ -e "$W/pwned" ] || [ -e "$W/pwned2" ] && echo EXECUTED || echo safe)" "safe"
check "valid value still read (1 -> 2 -> acts)" "$(ups)" "u24"

echo "16. replay of 2026-10-16: every attempt fails for 6 rounds, then works"
new_world disconnected; field_networks; visible "HomeNet Guest" "HomeNet 2.4"
i=0; while [ $i -lt 7 ]; do run; i=$((i+1)); done      # grace + 6 failed rounds
check "still offline; 1 WiFi off/on and 1 chip reset so far" "$(cat "$W/state"),$(radio_cycles),$(chip_resets)" "disconnected,1,1"
up_ok u24                                             # it starts working
run
check "reconnects on the next run" "$(cat "$W/state")" "connected"

echo "17. --dry-run changes nothing"
new_world disconnected; field_networks; visible "HomeNet 2.4" "HomeNet Guest"; up_ok u24
run --dry-run
check "no connection up / rescan / restart / driver / radio" "$(ups)|$(count 'device wifi rescan')|$(count 'systemctl')|$(count 'modprobe')|$(count 'radio wifi')" "|0|0|0|0"
check "no state or log written" "$([ -e "$WATCHDOG_STATE" ] || [ -e "$WATCHDOG_LOG" ] && echo written || echo none)" "none"
check "prints the plan" "$(grep -c 'would connect: "HomeNet 2.4"' "$W/out")" "1"
new_world connected; field_networks; visible "HomeNet 2.4"
run --dry-run
check "dry run while connected shows fallback plan" "$(grep -c 'would connect' "$W/out")" "1"

echo "18. at most 3 networks tried per round"
new_world disconnected
for n in 1 2 3 4 5; do profile "p$n" "Net$n" "Net$n" "$n"; done; visible Net1 Net2 Net3 Net4 Net5
run; run
check "3 highest only" "$(ups)" "p5 p4 p3"

echo "19. recovers straight from connecting -> outage still logged"
new_world "connecting (configuring)"; field_networks
run; echo connected > "$W/state"; run
check "back-online line written" "$(grep -c 'back online' "$WATCHDOG_LOG")" "1"
check "no attempts needed" "$(ups)" ""

echo "20. add-on module doesn't come back by itself -> watchdog loads it"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/no_addon_autoload"
printf 'failed_kicks=5\noffline_runs=5\n' > "$WATCHDOG_STATE"; run
check "brcmfmac_wcc loaded explicitly" "$(exact 'modprobe brcmfmac_wcc')" "1"
check "both modules present after" "$([ -d "$W/sys/module/brcmfmac" ] && [ -d "$W/sys/module/brcmfmac_wcc" ] && echo yes)" "yes"

echo "21. kernel without the add-on module -> only brcmfmac touched"
new_world disconnected; field_networks; visible "HomeNet 2.4"; rmdir "$W/sys/module/brcmfmac_wcc"; touch "$W/no_addon_autoload"
printf 'failed_kicks=5\noffline_runs=5\n' > "$WATCHDOG_STATE"; run
check "unload/load brcmfmac only" "$(grep -E '^modprobe' "$W/calls" | tr '\n' '|')" "modprobe -r brcmfmac|modprobe brcmfmac|"
check "logged the chip came back" "$(grep -c 'WiFi chip is back' "$WATCHDOG_LOG")" "1"

echo "22. chip doesn't come back -> says so, no reset storm"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/chip_dead"
printf 'failed_kicks=5\noffline_runs=5\n' > "$WATCHDOG_STATE"; run
check "logged that only a restart will recover it" "$(grep -c 'did NOT come back' "$WATCHDOG_LOG")" "1"
check "NetworkManager still restarted" "$(count 'systemctl restart NetworkManager')" "1"
i=0; while [ $i -lt 10 ]; do run; i=$((i+1)); done
check "no further resets within the hour" "$(chip_resets)" "1"

echo "23. replay of 2026-10-25: chip stuck until it's reset"
new_world disconnected; field_networks; visible "HomeNet 2.4" "HomeNet Guest"; touch "$W/fixed_by_chip_reset"
n=0; while [ "$(cat "$W/state")" != connected ] && [ $n -lt 20 ]; do run; n=$((n+1)); done
check "back online without a reboot" "$(cat "$W/state")" "connected"
check "8 runs (~16 min): grace, 6 failed rounds + reset, reconnect" "$n" "8"
check "one WiFi off/on, one chip reset" "$(radio_cycles)/$(chip_resets)" "1/1"

echo "24. WiFi off/on is enough -> back in the same run, no chip reset"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/fixed_by_radio_cycle"
n=0; while [ "$(cat "$W/state")" != connected ] && [ $n -lt 20 ]; do run; n=$((n+1)); done
check "connected on run 4" "$(cat "$W/state"),$n" "connected,4"
check "no chip reset" "$(chip_resets)" "0"
check "failure counter cleared" "$(st failed_kicks)" "0"

echo "25. cut short while WiFi is off -> turned back on next run, limit still holds"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/kill_during_radio_off"
printf 'failed_kicks=2\noffline_runs=3\n' > "$WATCHDOG_STATE"; run
check "run died with WiFi off" "$(cat "$W/radio")" "disabled"
check "off/on was recorded before the long part" "$([ "$(st last_radio_cycle)" -gt 0 ] 2>/dev/null && echo saved || echo lost)" "saved"
run
check "next run turns WiFi back on" "$(cat "$W/radio"),$(exact 'nmcli radio wifi on')" "enabled,1"
run; run; run
check "no second off/on inside 30 min" "$(radio_cycles)" "1"

echo "26. offline 20+ min, every round failing -> PMF off, then a different MAC, then a 15-min break"
new_world disconnected; field_networks; visible "HomeNet 2.4" "HomeNet Guest"; offline_20min
run
check "normal round, then both variants on the best network" "$(ups)" "u24 uent u24 u24"
check "PMF off first, then MAC, then put back" "$(grep -o 'modify --temporary uuid u24 [^ ]*' "$W/calls" | awk '{print $NF}' | tr '\n' ' ')" "802-11-wireless-security.pmf 802-11-wireless.cloned-mac-address 802-11-wireless-security.pmf "
check "profile back as it was" "$(cat "$W/profiles/u24/pmf"),$(cat "$W/profiles/u24/cloned_mac")" "0,"
check "NetworkManager's own attempts paused" "$(cat "$W/dev_autoconnect")" "no"
check "15 min break" "$(break_mins)" "15"
check "logged the break" "$(grep -c 'not trying for 15 min' "$WATCHDOG_LOG")" "1"
check "no WiFi off/on or chip reset" "$(radio_cycles)/$(chip_resets)" "0/0"

echo "27. during the break: no attempts at all"
run; run; run
check "no new attempts" "$(ups)" "u24 uent u24 u24"
check "still paused" "$(cat "$W/dev_autoconnect")" "no"

echo "28. break over, still failing -> tries again; next breaks 30, 60, 60 min"
break_ends; run
check "a normal round and the variants again" "$(ups)" "u24 uent u24 u24 u24 uent u24 u24"
check "pause lifted before retrying (no attempt while paused)" "$(grep -c 'attempt .* autoconnect=no' "$W/calls")" "0"
check "second break 30 min" "$(break_mins)" "30"
break_ends; run
check "third break 60 min" "$(break_mins)" "60"
break_ends; run
check "then 60 min again" "$(break_mins),$(st breaks)" "60,4"
check "no WiFi off/on or chip reset during breaks" "$(radio_cycles)/$(chip_resets)" "0/0"

echo "29. network answers again at a retry -> connected; break state cleared"
up_ok u24; break_ends; run
check "connected" "$(cat "$W/state")" "connected"
run
check "breaks cleared, NetworkManager auto-connect on" "$(st breaks),$(st break_until),$(cat "$W/dev_autoconnect")" "0,0,yes"
check "logged back online after the breaks" "$(grep -c 'back online (offline ~2[0-9] min, after 4 break' "$WATCHDOG_LOG")" "1"

echo "30. router only answers a different MAC -> connects with it and keeps it"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/fixed_by_mac"; offline_20min
run
check "connected" "$(cat "$W/state")" "connected"
check "normal, PMF off, different MAC" "$(ups)" "u24 u24 u24"
check "different MAC kept in memory" "$(cat "$W/profiles/u24/cloned_mac")" "stable"
check "logged which one worked" "$(grep -c 'connected to "HomeNet 2.4" with a different MAC address' "$WATCHDOG_LOG")" "1"
check "no break" "$(st break_until)" "0"

echo "31. works with PMF off -> stops there, MAC left alone"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/fixed_by_pmf"; offline_20min
run
check "connected after normal + PMF off" "$(cat "$W/state"),$(ups)" "connected,u24 u24"
check "PMF off kept, MAC untouched" "$(cat "$W/profiles/u24/pmf"),$(cat "$W/profiles/u24/cloned_mac")" "disable,"
check "logged" "$(grep -c 'with PMF off (kept until NetworkManager restarts)' "$WATCHDOG_LOG")" "1"

echo "32. open network -> no PMF variant, MAC variant only, then put back"
new_world disconnected; profile op "Cafe" "Cafe" 0 0 yes no ""; visible Cafe; offline_20min
run
check "normal + different MAC" "$(ups)" "op op"
check "PMF never touched" "$(count 'security.pmf')" "0"
check "MAC put back" "$(cat "$W/profiles/op/cloned_mac")" ""

echo "33. nothing saved in range for 20+ min -> no break (it may reappear any minute)"
new_world disconnected; field_networks; visible "Neighbor-WiFi"; offline_20min
run
check "no break, auto-connect left on" "$(st break_until),$(cat "$W/dev_autoconnect")" "0,yes"
check "no variants" "$(count 'modify --temporary')" "0"

echo "34. connected from the WiFi screen during a break -> auto-connect back on"
new_world connected; field_networks; on_break; echo no > "$W/dev_autoconnect"
run
check "auto-connect on, break cleared" "$(cat "$W/dev_autoconnect"),$(st break_until),$(st breaks)" "yes,0,0"

echo "35. NetworkManager restarted during a break -> pause applied again, still no attempts"
new_world disconnected; field_networks; visible "HomeNet 2.4"; on_break
run
check "paused, no attempts" "$(cat "$W/dev_autoconnect"),$(ups)" "no,"

echo "36. driver's own reason saved (at most once per 30 min), debug switched back off"
new_world disconnected; field_networks; visible "HomeNet 2.4"; echo 0 > "$W/fw_debug"
cat > "$W/kernel_log" <<'KLOG'
Nov 05 21:30:01.000001 rangetrack1 kernel: brcmfmac: brcmf_fweh_event_worker event ESCAN_RESULT (69) ifidx 0 bsscfg 0 addr 00:00:00:00:00:00
Nov 05 21:30:01.000002 rangetrack1 kernel: brcmfmac: brcmf_fweh_event_worker   version 2 flags 0 status 8 reason 0
Nov 05 21:30:01.000003 rangetrack1 kernel: brcmfmac: brcmf_cfg80211_escan_handler result for 02:00:00:00:00:b8
Nov 05 21:30:01.000004 rangetrack1 kernel: brcmfmac: brcmf_rx_event Enter: mmc1:0001:1: rxp=fa4e30ec
Nov 05 21:30:01.000005 rangetrack1 kernel: brcmfmac: brcmf_inform_single_bss bssid: 02:00:00:00:00:c1
Nov 05 21:30:01.000006 rangetrack1 kernel: brcmfmac: brcmf_cfg80211_get_station RSSI -42 dBm
Nov 05 21:30:02.100000 rangetrack1 kernel: brcmfmac: brcmf_cfg80211_connect Applied Vndr IEs for Assoc request
Nov 05 21:30:02.400000 rangetrack1 kernel: brcmfmac: brcmf_fweh_event_worker event SET_SSID (0) ifidx 0 bsscfg 0 addr 02:00:00:00:00:b8
Nov 05 21:30:02.400001 rangetrack1 kernel: brcmfmac: brcmf_fweh_event_worker   version 2 flags 0 status 2 reason 0
Nov 05 21:30:02.400100 rangetrack1 kernel: brcmfmac: brcmf_bss_connect_done Report connect result - connection failed
Nov 05 21:30:02.500000 rangetrack1 kernel: usb 1-1.3: some unrelated line
KLOG
run; run
check "debug on for that attempt only" "$(grep -o 'attempt u24 fwdebug=[^ ]*' "$W/calls" | tr '\n' ' ')" "attempt u24 fwdebug=0x8400 "
check "switched back off" "$(cat "$W/fw_debug"),$(st fw_debug_on)" "0,0"
check "firmware status and join event saved" "$(grep -c 'status 2 reason 0' "$W/wd_diag.log"),$(grep -c 'event SET_SSID' "$W/wd_diag.log")" "1,1"
check "connect request and result saved" "$(grep -c 'brcmf_cfg80211_connect Applied' "$W/wd_diag.log"),$(grep -c 'brcmf_bss_connect_done' "$W/wd_diag.log")" "1,1"
check "scan noise and unrelated lines left out" "$(grep -ci 'escan\|status 8\|unrelated\|rx_event\|inform_single_bss\|get_station' "$W/wd_diag.log")" "0"
run
check "not again within 30 min" "$(grep -c 'fwdebug=0x8400' "$W/calls")" "1"

echo "37. run cut short with debug on -> next run turns it off"
new_world connected; echo 33792 > "$W/fw_debug"; printf 'fw_debug_on=1\n' > "$WATCHDOG_STATE"
run
check "debug off" "$(cat "$W/fw_debug"),$(st fw_debug_on)" "0,0"
check "logged" "$(grep -c 'debug log back off' "$WATCHDOG_LOG")" "1"

echo "38. kernel without the debug parameter -> plain attempt, no driver log"
new_world disconnected; field_networks; visible "HomeNet 2.4"
run; run
check "attempted" "$(ups)" "u24"
check "no driver log written" "$([ -e "$W/wd_diag.log" ] && echo written || echo none)" "none"

echo "39. --dry-run during a break changes nothing"
new_world disconnected; field_networks; visible "HomeNet 2.4"; on_break; echo no > "$W/dev_autoconnect"
run --dry-run
check "no NetworkManager changes, no attempts" "$(count 'device set')|$(ups)" "0|"
check "says it's on a break" "$(grep -c 'on a break from trying' "$W/out")" "1"

echo "40. offline an hour, network in range, every attempt failing -> other firmware, kept once it connects"
new_world disconnected; field_networks; visible "HomeNet 2.4"; firmwares; echo "$FWDIR-minimal.bin" > "$W/fixed_by_firmware"; offline_hour
run
check "switched to minimal" "$(fw_now)" "cyfmac43455-sdio-minimal.bin"
check "chip reset to load it" "$(chip_resets)" "1"
check "connected" "$(cat "$W/state")" "connected"
check "normal, PMF off, MAC, then after the switch" "$(ups)" "u24 u24 u24 u24"
check "logged" "$(grep -c 'switching the WiFi firmware to minimal (was standard)' "$WATCHDOG_LOG")/$(grep -c 'connected on the minimal firmware: keeping it' "$WATCHDOG_LOG")" "1/1"
check "no break" "$(st break_until)" "0"
run
check "stays on it" "$(fw_now),$(fw_sets)" "cyfmac43455-sdio-minimal.bin,1"

echo "41. still failing after the switch -> break; switches back no sooner than 3 hours later"
new_world disconnected; field_networks; visible "HomeNet 2.4"; firmwares; offline_hour
run
check "switched, still offline, 60 min break" "$(fw_now),$(cat "$W/state"),$(break_mins)" "cyfmac43455-sdio-minimal.bin,disconnected,60"
break_ends; run
check "not again within 3 hours" "$(fw_sets)" "1"
sed -i.bak "s/^last_fw_swap=.*/last_fw_swap=$(( $(date +%s) - 10900 ))/" "$WATCHDOG_STATE"; break_ends; run
check "back to standard after 3 hours" "$(fw_now),$(fw_sets)" "cyfmac43455-sdio-standard.bin,2"

echo "42. offline under an hour -> no firmware switch yet"
new_world disconnected; field_networks; visible "HomeNet 2.4"; firmwares; offline_20min
run; break_ends; run
check "no switch" "$(fw_sets)" "0"

echo "43. router off (no saved network in range) for over an hour -> never switches firmware"
new_world disconnected; field_networks; visible "Neighbor-WiFi"; firmwares; offline_hour
run; run
check "no switch" "$(fw_sets)" "0"

echo "44. chip without a firmware choice -> skipped, break as before"
new_world disconnected; field_networks; visible "HomeNet 2.4"; offline_hour
run
check "no switch, 60 min break" "$(fw_sets),$(break_mins)" "0,60"

echo "46. connected and the router answers -> nothing, no ARP flush"
new_world connected; field_networks; echo u24 > "$W/active_uuid"
run; run; run
check "no reconnect, reset or restart" "$(ups)|$(chip_resets)|$(restarts)" "|0|0"
check "no ARP flush" "$(count 'neigh flush')" "0"
check "nothing logged" "$([ -s "$WATCHDOG_LOG" ] && echo logged || echo quiet)" "quiet"

echo "47. router ignores ping, internet works -> fine"
new_world connected; field_networks; echo u24 > "$W/active_uuid"; touch "$W/gw_down"
run; run; run
check "nothing done" "$(ups)|$(chip_resets)|$(restarts)|$(st cutoff_runs)" "|0|0|0"

echo "48. router ignores ping, internet down, router answers ARP (an internet outage) -> fine"
new_world connected; field_networks; echo u24 > "$W/active_uuid"; touch "$W/gw_down" "$W/net_down"
run; run; run; run; run; run; run
check "nothing done" "$(ups)|$(chip_resets)|$(restarts)|$(st cutoff_runs)" "|0|0|0"
check "asked the router's address afresh" "$(count 'neigh flush to 192.168.1.1 dev wlan0')" "7"

echo "49. replay of 2026-11-28: connected but cut off -> reconnect, chip reset, then restart"
new_world connected; field_networks; cut_off
run; run
check "runs 1-2: noticed, nothing done yet" "$(ups)|$(chip_resets)|$(st cutoff_runs)" "|0|2"
check "  logged once" "$(grep -c "connected, but the router doesn't answer" "$WATCHDOG_LOG")" "1"
run
check "run 3 (~5 min): reconnects the network in use" "$(ups)" "u24"
check "  logged" "$(grep -c 'reconnecting "HomeNet 2.4"' "$WATCHDOG_LOG")" "1"
run; run
check "runs 4-5: nothing more" "$(ups)|$(chip_resets)" "u24|0"
run
check "run 6 (~11 min): chip reset" "$(chip_resets)" "1"
check "  logged why" "$(grep -c 'resetting the WiFi chip (connected but cut off' "$WATCHDOG_LOG")" "1"
run; run; run
check "no second reset or restart before 20 min" "$(chip_resets)|$(restarts)" "1|0"
sed -i.bak "s/^cutoff_since=.*/cutoff_since=$(( $(date +%s) - 1210 ))/" "$WATCHDOG_STATE"; run
check "20 min: restarts the Pi" "$(restarts)" "1"
check "  logged" "$(grep -c 'restarting the Pi' "$WATCHDOG_LOG")" "1"
check "  time of the restart kept on the SD card" "$(( $(date +%s) - $(cat "$WATCHDOG_REBOOT_STAMP") < 5 ))" "1"
check "  counters cleared before it" "$(st cutoff_runs),$(st cutoff_since)" "0,0"

echo "50. after the restart, cut off again within 6 hours -> no second restart"
rm -f "$WATCHDOG_STATE"; : > "$W/calls"          # /run is empty after a restart
cut_since 1300 9; run
check "no restart" "$(restarts)" "0"
i=0; while [ $i -lt 15 ]; do run; i=$((i+1)); done
check "says why, but not every run" "$(grep -c 'so not again yet' "$WATCHDOG_LOG")" "1"
echo $(( $(date +%s) - 21700 )) > "$WATCHDOG_REBOOT_STAMP"; run
check "allowed again after 6 hours" "$(restarts)" "1"

echo "51. reconnect fixes it -> stops there"
new_world connected; field_networks; cut_off; up_ok u24; touch "$W/fixed_by_reconnect"
run; run; run; run
check "reconnected once, no chip reset" "$(ups)|$(chip_resets)" "u24|0"
check "counters cleared" "$(st cutoff_runs),$(st cutoff_since)" "0,0"
check "logged how long it lasted" "$(grep -c 'the network answers again (was cut off ~' "$WATCHDOG_LOG")" "1"
i=0; while [ $i -lt 12 ]; do run; i=$((i+1)); done
check "no restart later" "$(restarts)" "0"

echo "52. chip reset fixes it -> no restart"
new_world connected; field_networks; cut_off; touch "$W/cutoff_fixed_by_chip_reset"
i=0; while [ $i -lt 12 ]; do run; i=$((i+1)); done
sed -i.bak "s/^cutoff_since=.*/cutoff_since=$(( $(date +%s) - 1300 ))/" "$WATCHDOG_STATE"; run
check "one chip reset, no restart" "$(chip_resets)|$(restarts)" "1|0"
check "back to normal" "$(st cutoff_runs)" "0"

echo "53. chip reset done in the last hour -> skipped; restart still comes at 20 min"
new_world connected; field_networks; cut_off
cut_since 1250 8 "$(( $(date +%s) - 600 ))"; run
check "no chip reset, restart" "$(chip_resets)|$(restarts)" "0|1"

echo "54. an update is running -> the restart waits a run"
new_world connected; field_networks; cut_off; touch "$W/update_running"
cut_since 1300 9; run
check "no restart, logged" "$(restarts)|$(grep -c 'an update is running' "$WATCHDOG_LOG")" "0|1"
rm "$W/update_running"; run
check "restart once it's done" "$(restarts)" "1"

echo "55. no default route over WiFi -> nothing to test, nothing done"
new_world connected; field_networks; cut_off; : > "$W/route"
run; run; run; run; run; run
check "nothing done, no pings" "$(ups)|$(chip_resets)|$(count '^ping')" "|0|0"

echo "56. cut off, then a real disconnect -> the offline steps take over, cut-off clock kept"
new_world connected; field_networks; cut_off
run; run
echo disconnected > "$W/state"; run
check "cut-off count kept while disconnected" "$(st cutoff_runs)" "2"
echo connected > "$W/state"; rm -f "$W/gw_down" "$W/net_down" "$W/arp_down"; echo REACHABLE > "$W/neigh"; run
check "connected and answering -> cleared" "$(st cutoff_runs),$(st cutoff_since)" "0,0"

echo "57. --dry-run while cut off -> prints the plan, changes nothing"
new_world connected; field_networks; cut_off
run --dry-run
check "no flush, reconnect, reset, restart or state" "$(count 'neigh flush')|$(count 'connection up')|$(chip_resets)|$(restarts)|$([ -e "$WATCHDOG_STATE" ] && echo state || echo none)" "0|0|0|0|none"
check "prints the reconnect it would do" "$(grep -c 'would reconnect "HomeNet 2.4"' "$W/out")" "1"
cut_since 1300 9; run --dry-run
check "prints the restart it would do" "$(grep -c 'would restart the Pi' "$W/out")|$(restarts)" "1|0"

echo "58. kernel 6.18 (brcmfmac_cyw on top of brcmfmac) -> chip reset unloads it first"
new_world disconnected; field_networks; visible "HomeNet 2.4"; use_addon brcmfmac_cyw
printf 'failed_kicks=5\noffline_runs=5\n' > "$WATCHDOG_STATE"; run
check "cyw, then brcmfmac, then reload" "$(grep -E '^modprobe' "$W/calls" | tr '\n' '|')" "modprobe -r brcmfmac_cyw|modprobe -r brcmfmac|modprobe brcmfmac|"
check "no 'could not unload', chip back" "$(grep -c 'could not unload' "$WATCHDOG_LOG")/$(grep -c 'WiFi chip is back' "$WATCHDOG_LOG")" "0/1"
check "cyw loaded again" "$([ -d "$W/sys/module/brcmfmac_cyw" ] && echo yes)" "yes"

echo "59. a vendor module only the kernel's holders list names -> unloaded too"
new_world disconnected; field_networks; visible "HomeNet 2.4"; use_addon brcmfmac_new; touch "$W/no_addon_autoload"
printf 'failed_kicks=5\noffline_runs=5\n' > "$WATCHDOG_STATE"; run
check "brcmfmac_new, then brcmfmac, then both back" "$(grep -E '^modprobe' "$W/calls" | tr '\n' '|')" "modprobe -r brcmfmac_new|modprobe -r brcmfmac|modprobe brcmfmac|modprobe brcmfmac_new|"

echo "60. driver won't unload -> says the chip was NOT reset (2026-11-28 on a 6.18 unit)"
new_world disconnected; field_networks; visible "HomeNet 2.4"; touch "$W/addon_stuck"
printf 'failed_kicks=5\noffline_runs=5\n' > "$WATCHDOG_STATE"; run
check "says so, names what holds it" "$(grep -c 'chip was NOT reset (holders: brcmfmac_wcc' "$WATCHDOG_LOG")" "1"

echo "61. cut off: counters saved when noticed and before reconnecting, with a reading"
for sc in "chip_stuck|it sends nothing: the Pi's chip side" "ap_noack|acknowledges nothing: radio link" \
          "ap_silent|nothing comes back: the mesh unit's side" "rx_stuck|passes none to the Pi: the Pi's chip side" \
          "beyond|beyond the mesh unit"; do
    name=${sc%%|*}; want=${sc#*|}
    new_world connected; field_networks; cut_off; chip_world "$name"; run
    check "$name: reading in the log" "$(grep -c -- "$want" "$WATCHDOG_LOG")" "1"
done
check "  snapshot saved with the change" "$(grep -c '^=== .* cut off (just noticed)' "$W/wd_diag.log")/$(grep -c '^change: if_tx_packets=+1 ' "$W/wd_diag.log")" "1/1"
run; run
check "  second snapshot right before the reconnect" "$(grep -c '^=== .* cut off (before reconnecting)' "$W/wd_diag.log")" "1"
run; run; run; run
check "  no more snapshots after that" "$(grep -c '^=== ' "$W/wd_diag.log")" "2"

echo "62. no counters from the chip -> says it can't tell"
new_world connected; field_networks; cut_off; run
check "unclear" "$(grep -c 'no counters from the WiFi chip' "$WATCHDOG_LOG")" "1"

echo "63. after each step: says whether it fixed it"
new_world connected; field_networks; cut_off; up_ok u24; touch "$W/fixed_by_reconnect"; run; run; run
check "reconnect fixed it" "$(grep -c 'the network answers again: reconnecting fixed it' "$WATCHDOG_LOG")" "1"
new_world connected; field_networks; cut_off; up_ok u24; run; run; run
check "reconnect didn't" "$(grep -c 'still no answer after reconnecting' "$WATCHDOG_LOG")" "1"
run; run; run
check "chip reset didn't" "$(grep -c 'still no answer after the chip reset' "$WATCHDOG_LOG")" "1"
new_world connected; field_networks; cut_off; touch "$W/cutoff_fixed_by_chip_reset"; cut_since 700 5; run
check "chip reset fixed it" "$(grep -c 'the network answers again: the chip reset fixed it' "$WATCHDOG_LOG")" "1"

echo "64. flow control stuck (Raspberry Pi bug 7723's signature) -> named as the chip side"
new_world connected; field_networks; cut_off; chip_world chip_stuck
printf 'intrcount:    5043\nfcqueued:     4870\ntx_sderrs:    0\nfc_xoff:      7\nfc_xon:       6\nf2txdata:     77\n' > "$W/debugfs/counters"
run
check "reading" "$(grep -c 'flow control stuck): the Pi.s chip side, like Raspberry Pi bug 7723' "$WATCHDOG_LOG")" "1"
check "raw driver counters saved" "$(grep -c '^--- driver counters' "$W/wd_diag.log")" "1"

echo "65. the chip's console is recorded for 10 s, then switched back off"
new_world connected; field_networks; cut_off; chip_world ap_silent; echo 0 > "$W/fw_debug"
printf 'Nov 28 18:41:02.000001 rangetrack5 kernel: brcmfmac: CONSOLE: 012345.678 wl0: wlc_prep_sdu: allocfrag failed\n' > "$W/kernel_log"
run
check "console lines saved" "$(grep -c 'CONSOLE: .*allocfrag failed' "$W/wd_diag.log")" "1"
check "debug flag back to what it was" "$(cat "$W/fw_debug"),$(st fw_debug_on)" "0,0"
check "it was on meanwhile (0x100000)" "$(grep '^fw_debug during 10s wait' "$W/calls" | awk '{print $NF}')" "1048576"

echo "45. nmcli calls the fake didn't understand (would mean a wrong command)"
grep -h "UNHANDLED" "$T"/w*/calls 2>/dev/null | sort -u
check "no unhandled nmcli invocations" "$(cat "$T"/w*/calls | grep -c UNHANDLED)" "0"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
