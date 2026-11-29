#!/bin/bash
# Field logger: what the unit's WiFi, network, power and app are doing, kept on
# the SD card so it survives restarts and can be read once the unit is back online.
# Run every 5 minutes by rangetrack-monitor.timer (install_monitor.sh) as pi.
# Observation only: no sudo, never triggers a WiFi scan, changes nothing on the
# system. Writes only under $RTMON_DIR (default /home/pi/rtmon).
#
#   outages.log    one plain line per WiFi outage: when, how long, what caused it,
#                  how the attempts to rejoin failed, and how it came back
#   outage_now.txt the outage in progress, if any
#   routers.log    each saved network's router: first sighting, and any change to
#                  its channel or security settings (fast roaming, PMF, WPA3, ...)
#   samples.log    one key=value line per run
#   nm.log         NetworkManager + wpa_supplicant journal, minus routine noise
#                  (older parts compressed: nm.log.1.gz, nm.log.2.gz, ...)
#   kern.log       kernel lines: voltage / WiFi driver / SD card / memory / crashes
#   boots.log      one record per boot, with the last sample before it
#   events/        snapshot on a connectivity/network change or a new boot
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
D=${RTMON_DIR:-/home/pi/rtmon}
LIB="$(cd "$(dirname "$0")" && pwd)/monitor_lib.py"
WATCHDOG_LOG=${RTMON_WATCHDOG_LOG:-/home/pi/wifi_watchdog.log}
MODE=${1:-timer}
SAMPLES_MAX=${RTMON_SAMPLES_MAX:-16000000}; SAMPLES_KEEP=${RTMON_SAMPLES_KEEP:-12000000}
EV_KEEP=${RTMON_EV_KEEP:-200}
KPAT='voltage|brcmf|wlan|mmc[0-9]|oom|out of memory|killed process|i/o error|ext4-fs error|hung task|segfault|watchdog|thermal|usb .*disconnect|panic|call trace'
# The WiFi driver's debug output ("brcmf_func text", on while the watchdog captures an
# outage, which saves it to wifi_diag.log). Its errors ("brcmf_func: text") are kept.
KDEBUG='brcmfmac: brcmf_[a-z0-9_]+ '
# Routine NetworkManager lines that say nothing about why WiFi failed
NM_NOISE='dispatcher: |policy: set |device \(p2p-dev-wlan0\)|bgscan simple|agent-manager: |dhcp[46] \(wlan0\): (activation: beginning|state changed new lease|state changed no lease|canceled DHCP)|ip:dhcp[46]: restarting|Config: added .(ssid|scan_ssid|bgscan|auth_alg|psk|freq_list).'

mkdir -p "$D/events" || exit 1
exec 9>"$D/.lock"
flock -n 9 || exit 0
T0=$(date +%s%3N)
TMP=$(mktemp -d /dev/shm/rtmon.XXXXXX 2>/dev/null || mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
elapsed() { echo $(( $(date +%s%3N) - T0 )); }

# ---- network probes, run in parallel (each hard-capped) ----
RT=$(ip -4 route show default 2>/dev/null | head -n 1)
GW=$(awk '{for(i=1;i<NF;i++) if($i=="via"){print $(i+1); exit}}' <<<"$RT")
if [ -n "$GW" ]; then
  ( timeout -k 1 4 ping -n -c1 -W2 "$GW" >"$TMP/ping" 2>&1; echo $? >"$TMP/ping.rc" ) &
fi
( s=$(date +%s%3N); timeout -k 1 4 getent hosts github.com >/dev/null 2>&1; rc=$?
  echo "$rc $(( $(date +%s%3N) - s ))" >"$TMP/dns" ) &
( timeout -k 1 7 curl -s -m 5 -o /dev/null -w '%{http_code} %{time_total}' \
    http://45.55.245.193/api/health >"$TMP/relay" 2>/dev/null ) &   # open; /api/units needs a login since 2026-11-26
( timeout -k 1 5 tailscale status --json --peers=false 2>/dev/null \
    | grep -m1 -o '"BackendState": *"[A-Za-z]*"' >"$TMP/ts" ) &

# ---- local reads ----
read -r UP _ </proc/uptime; UP=${UP%.*}
BOOTID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
NTP=n; [ -e /run/systemd/timesync/synchronized ] && NTP=y

W=$(timeout -k 1 3 nmcli -t -f IN-USE,SSID,SIGNAL,FREQ,CHAN,BSSID dev wifi list --rescan no 2>/dev/null | grep -m1 '^\*:')
W=${W//\\:/$'\x01'}
IFS=: read -r _ SSID SIG FREQ CHAN BSSID <<<"$W"
SSID=${SSID//$'\x01'/:}; SSID=${SSID//\"/}; BSSID=${BSSID//$'\x01'/:}; FREQ=${FREQ% MHz}
# wlan0 device state code (100=connected 30=disconnected 20=unavailable 40-90=connecting 120=failed),
# NM's reason code for the last state change, IPv4 connectivity, active profile.
DV=$(timeout -k 1 3 nmcli -t -f GENERAL.STATE,GENERAL.REASON,GENERAL.IP4-CONNECTIVITY,GENERAL.CONNECTION dev show wlan0 2>/dev/null)
DEVST=$(sed -n 's/^GENERAL.STATE:\([0-9]*\).*/\1/p' <<<"$DV"); [ -n "$DEVST" ] || DEVST='?'
REASON=$(sed -n 's/^GENERAL.REASON:\([0-9]*\).*/\1/p' <<<"$DV")
NMCONN=$(sed -n 's/^GENERAL.IP4-CONNECTIVITY:[0-9]* (\(.*\))$/\1/p' <<<"$DV")
CON=$(sed -n 's/^GENERAL.CONNECTION://p' <<<"$DV"); CON=${CON//\\:/:}; CON=${CON//\"/}

# Power-save state as cfg80211 reports it (SIOCGIWPOWER, a read-only ioctl; iw isn't installed)
PS=$(timeout -k 1 2 perl -e 'socket(S,2,2,0) or exit 1; $b=pack("a16 x16","wlan0"); ioctl(S,0x8B2D,$b) or exit 1; print((unpack("x16 l C C S",$b))[2] ? "off" : "on")' 2>/dev/null) || PS='?'
[ -n "$PS" ] || PS='?'
# /proc/net/wireless: link, level(dBm), retry(=tx_failed since assoc), misc, missed beacons
read -r LQ DBM TXF RXMISC BMISS <<<"$(timeout -k 1 2 awk '$1=="wlan0:"{sub(/\.$/,"",$3);sub(/\.$/,"",$4);print $3,$4,$9,$10,$11}' /proc/net/wireless 2>/dev/null)"

A=$(ip -4 -o addr show dev wlan0 2>/dev/null | head -n 1)
IP=$(awk '{print $4}' <<<"$A"); IP=${IP%/*}
LFT=$(grep -o 'valid_lft [0-9a-z]*' <<<"$A" | awk '{print $2}'); LFT=${LFT%sec}
GWN=''; [ -n "$GW" ] && GWN=$(ip neigh show "$GW" 2>/dev/null | awk '{print $NF; exit}')

THR=$(timeout -k 1 2 vcgencmd get_throttled 2>/dev/null); THR=${THR#throttled=}
MHZ=$(timeout -k 1 2 vcgencmd measure_clock arm 2>/dev/null); MHZ=${MHZ#*=}; if [[ $MHZ =~ ^[0-9]+$ ]]; then MHZ=$(( MHZ / 1000000 )); else MHZ=''; fi
UVA=''
for h in /sys/class/hwmon/hwmon*; do
  [ "$(cat "$h/name" 2>/dev/null)" = rpi_volt ] && UVA=$(cat "$h/in0_lcrit_alarm" 2>/dev/null)
done
TEMP=$(awk '{printf "%.1f", $1/1000}' /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
BL=''; for b in /sys/class/backlight/*/brightness; do [ -r "$b" ] && { BL=$(cat "$b" 2>/dev/null); break; }; done
read -r MEM SWAP <<<"$(awk '/^MemAvailable:/{m=$2} /^SwapTotal:/{t=$2} /^SwapFree:/{f=$2} END{printf "%d %d", m/1024, (t-f)/1024}' /proc/meminfo)"
read -r LOAD _ </proc/loadavg
DISK=$(df -P / 2>/dev/null | awk 'NR==2{print $5+0}')
SV=$(timeout -k 1 2 systemctl show -p ActiveState -p NRestarts rangetrack-server 2>/dev/null)
SRV=$(sed -n 's/^ActiveState=//p' <<<"$SV"); NR=$(sed -n 's/^NRestarts=//p' <<<"$SV"); [ -n "$SRV" ] || SRV='?'
PORTQ=$(ss -Hltn 'sport = :5001' 2>/dev/null | awk '{print $2; exit}'); [ -n "$PORTQ" ] || PORTQ='-'
read -r CHR REND CHRMB STARTSH <<<"$(timeout -k 1 3 ps -eo rss=,args= 2>/dev/null | awk '
  $2 ~ /^\/usr\/lib\/chromium[^ ]*\/chromium[^ ]*$/ { rss += $1; if ($3 == "--type=renderer") r++; else if ($0 !~ / --type=/) m++ }
  $2 ~ /bash$/ && $3 ~ /\/start\.sh$/ { s++ }
  END { printf "%d %d %d %d", m, r, rss/1024, s }')"

# ---- boot detection + incremental journal capture (cursor files make it resumable) ----
PREVBOOT=$(cat "$D/.bootid" 2>/dev/null)
NEWBOOT=''
if [ "$PREVBOOT" != "$BOOTID" ]; then
  NEWBOOT=1; rm -f "$D/.kcur" "$D/.ncur"
fi
UVN=0; JSKIP=0
if [ "$(elapsed)" -lt 15000 ]; then
  timeout -k 1 5 journalctl -k -b -q --no-pager -o short-iso-precise --cursor-file="$D/.kcur" >"$TMP/k" 2>/dev/null
  UVN=$(grep -c 'Undervoltage detected' "$TMP/k")
  grep -iE "$KPAT" "$TMP/k" | grep -vE "$KDEBUG" >>"$D/kern.log"
  timeout -k 1 5 journalctl -b -q --no-pager -o short-iso-precise -u NetworkManager -u wpa_supplicant \
    --cursor-file="$D/.ncur" >"$TMP/n" 2>/dev/null
  grep -vE "$NM_NOISE" "$TMP/n" >>"$D/nm.log"
  # Outage log (it notices a restart itself, from the boot id)
  timeout -k 1 10 python3 "$LIB" outages "$D/.outages.json" "$D/outages.log" "$D/outage_now.txt" \
    "$WATCHDOG_LOG" "$BOOTID" <"$TMP/n" 2>>"$D/monitor.err"
else
  JSKIP=1
fi

# ---- router watch: the saved networks (refreshed hourly) and what their routers advertise ----
if [ ! -s "$D/.ssids" ] || [ -n "$(find "$D/.ssids" -mmin +60 2>/dev/null)" ]; then
  timeout -k 1 3 nmcli -t -f UUID,TYPE connection show 2>/dev/null | awk -F: '$2=="802-11-wireless"{print $1}' \
    | while read -r u; do timeout -k 1 3 nmcli -g 802-11-wireless.ssid connection show uuid "$u" 2>/dev/null; done \
    | sed -e 's/\\:/:/g' -e 's/\\\\/\\/g' | grep -v '^$' | sort -u >"$D/.ssids.tmp" && mv -f "$D/.ssids.tmp" "$D/.ssids"
fi
SAVED=(); [ -f "$D/.ssids" ] && mapfile -t SAVED <"$D/.ssids"
[ "${#SAVED[@]}" -gt 0 ] && timeout -k 1 20 python3 "$LIB" routers "$D/.routers.json" "$D/routers.log" "${SAVED[@]}" 2>>"$D/monitor.err"

wait   # network probes
GWP='-'; GWMS=''
if [ -n "$GW" ]; then
  [ "$(cat "$TMP/ping.rc" 2>/dev/null)" = 0 ] && GWP=1 || GWP=0
  GWMS=$(grep -o 'time=[0-9.]*' "$TMP/ping" 2>/dev/null | head -n 1 | cut -d= -f2)
fi
read -r DNSRC DNSMS 2>/dev/null <"$TMP/dns"; DNSOK=0; [ "$DNSRC" = 0 ] && DNSOK=1
read -r RELAY RELAYS 2>/dev/null <"$TMP/relay"; [ -n "$RELAY" ] || RELAY=000
RELAYMS=$(awk -v s="$RELAYS" 'BEGIN{ if (s != "") printf "%d", s*1000 }')
TSC=$(sed -E 's/.*"([A-Za-z]*)"$/\1/' "$TMP/ts" 2>/dev/null); [ -n "$TSC" ] || TSC='?'

NET=down
{ [ -n "$SSID" ] || [ "$DEVST" = 100 ]; } && NET=wifi
{ [ "$GWP" = 1 ] || [ "$GWN" = REACHABLE ]; } && NET=lan
[ "$DNSOK" = 1 ] && NET=inet
[ "$RELAY" = 200 ] && NET=up

CUR="$NET|$SSID"
PREV=$(cat "$D/.state" 2>/dev/null)
EV=''
if [ -n "$NEWBOOT" ]; then
  if [ -z "$PREVBOOT" ] && [ ! -s "$D/samples.log" ]; then EV=install; else EV=boot; fi
elif [ "$CUR" != "$PREV" ]; then
  EV=net
fi
MS=$(elapsed)

LINE="t=$(date +%FT%T%z) ep=$(date +%s) up=$UP net=$NET ssid=\"$SSID\" bssid=$BSSID sig=$SIG dbm=$DBM freq=$FREQ ch=$CHAN txf=$TXF bmiss=$BMISS dev=$DEVST why=$REASON conn=$NMCONN con=\"$CON\" ps=$PS ip=$IP lft=$LFT gw=$GW gwp=$GWP gwms=$GWMS gwn=$GWN dns=$DNSOK dnsms=$DNSMS relay=$RELAY relayms=$RELAYMS ts=$TSC thr=$THR uva=$UVA uvn=$UVN temp=$TEMP mhz=$MHZ bl=$BL mem=$MEM swap=$SWAP load=$LOAD disk=$DISK srv=$SRV nr=$NR port=$PORTQ chr=$CHR rend=$REND chrmb=$CHRMB startsh=$STARTSH ntp=$NTP boot=${BOOTID:0:8} jskip=$JSKIP ms=$MS mode=$MODE ev=$EV"

[ -s "$D/samples.log" ] || echo "# samples (key=value; net=up|inet|lan|wifi|down; txf=tx_failed since assoc; uva=under-voltage now; uvn=new UV kernel msgs since last run)" >>"$D/samples.log"

if [ -n "$NEWBOOT" ]; then
  {
    echo "boot_seen at=$(date +%FT%T%z) up=$UP btime=$(awk '/^btime/{print $2}' /proc/stat) ntp=$NTP bootid=$BOOTID prev_bootid=${PREVBOOT:-none} mode=$MODE tag=$EV"
    echo "  last_sample_before: $(grep -v '^#' "$D/samples.log" 2>/dev/null | tail -n 1)"
  } >>"$D/boots.log"
  echo "$BOOTID" >"$D/.bootid"
fi

if [ -n "$EV" ]; then
  P0=${PREV%%|*}; [ -n "$P0" ] || P0=none
  F="$D/events/$(date +%Y%m%d-%H%M%S)_${EV}_${P0}-to-${NET}.txt"
  {
    echo "# event=$EV at $(date +%FT%T%z) prev='$PREV' cur='$CUR'"
    echo "## previous sample"; grep -v '^#' "$D/samples.log" 2>/dev/null | tail -n 1
    echo "## this sample"; echo "$LINE"
    echo "## nmcli general / dev"; timeout -k 1 3 nmcli general 2>&1; timeout -k 1 3 nmcli dev 2>&1
    echo "## nmcli dev wifi list --rescan no (cached results only, no scan)"
    timeout -k 1 3 nmcli -f IN-USE,BSSID,SSID,CHAN,FREQ,SIGNAL,SECURITY dev wifi list --rescan no 2>&1
    echo "## ip"; ip -4 addr show dev wlan0 2>&1; ip route 2>&1; ip neigh 2>&1
    echo "## journal NetworkManager + wpa_supplicant, last 10 min"
    timeout -k 1 5 journalctl -q --no-pager -o short-iso-precise -u NetworkManager -u wpa_supplicant --since "-10 min" 2>&1 | tail -n 400
    echo "## kernel (voltage/brcmf/wlan/mmc/...), last 10 min"
    timeout -k 1 5 journalctl -k -b -q --no-pager -o short-iso-precise --since "-10 min" 2>&1 | grep -iE "$KPAT" | grep -vE "$KDEBUG" | tail -n 300
  } >"$F" 2>&1
fi

echo "$LINE" >>"$D/samples.log"
echo "$CUR" >"$D/.state"

# ---- keep everything bounded ----
size() { wc -c <"$1" 2>/dev/null || echo 0; }
cap() { # file max_bytes keep_bytes  -> keep the newest keep_bytes, cut at a line boundary
  local f=$1
  [ "$(size "$f")" -gt "$2" ] || return 0
  tail -c "$3" "$f" | tail -n +2 >"$f.tmp" && mv -f "$f.tmp" "$f"
}
rotate() { # file max_bytes keep -> compress into file.1.gz, shifting older ones (keeps history for weeks)
  local f=$1 i
  [ "$(size "$f")" -gt "$2" ] || return 0
  for ((i = $3 - 1; i >= 1; i--)); do [ -f "$f.$i.gz" ] && mv -f "$f.$i.gz" "$f.$((i + 1)).gz"; done
  gzip -c "$f" >"$f.1.gz" && : >"$f"
}
cap "$D/samples.log" "$SAMPLES_MAX" "$SAMPLES_KEEP"
rotate "$D/nm.log" 2000000 10
rotate "$D/kern.log" 1000000 5
rotate "$D/outages.log" 500000 4
rotate "$D/routers.log" 500000 4
cap "$D/boots.log" 1000000 500000
cap "$D/monitor.err" 200000 100000
n=$(find "$D/events" -maxdepth 1 -type f -name '*.txt' | wc -l)
if [ "$n" -gt "$EV_KEEP" ]; then
  find "$D/events" -maxdepth 1 -type f -name '*.txt' -printf '%f\n' | sort | head -n $(( n - EV_KEEP )) \
    | while read -r f; do rm -f "$D/events/$f"; done
fi
exit 0
