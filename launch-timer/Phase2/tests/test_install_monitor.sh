#!/bin/bash
# Tests for install_monitor.sh with INSTALL_ROOT pointed at a scratch dir and
# fake sudo/systemctl/crontab first on PATH.
#   bash tests/test_install_monitor.sh

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="$HERE/../install_monitor.sh"
PHASE2="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

cat > "$T/bin/sudo" <<'EOF'
#!/bin/bash
[ "$1" = "-n" ] && shift
echo "sudo $*" >> "$W/calls"
[ -f "$W/sudo_denied" ] && { echo "sudo: a password is required" >&2; exit 1; }
exec "$@"
EOF
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$W/calls"
case "$1" in
  is-enabled|is-active) [ -f "$W/timer_on" ] ;;
  enable) touch "$W/timer_on" ;;
esac
EOF
cat > "$T/bin/crontab" <<'EOF'
#!/bin/bash
# Fake crontab: the table lives in $W/crontab
[ "$1" = "-u" ] && shift 2
echo "crontab $*" >> "$W/calls"
case "$1" in
  -l) [ -f "$W/crontab_unreadable" ] && exit 1; cat "$W/crontab" 2>/dev/null ;;
  -)  cat > "$W/crontab" ;;
esac
EOF
chmod +x "$T/bin/"*

new_root() {
    W="$T/r$RANDOM$RANDOM"; export W INSTALL_ROOT="$W/root"
    mkdir -p "$INSTALL_ROOT/etc/systemd/system"; : > "$W/calls"
    printf '%s\n' '0 * * * * bash /home/pi/x/update.sh >> /home/pi/update.log 2>&1' > "$W/crontab"
}
run() { PATH="$T/bin:$PATH" bash "$INSTALLER" > "$W/out" 2>&1; echo $? > "$W/rc"; }
calls() { grep -c -- "^$1" "$W/calls"; }
check() {
    if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok    $1"
    else FAIL=$((FAIL+1)); echo "  FAIL  $1"; echo "        expected: [$3]"; echo "        actual:   [$2]"; fi
}
SVC="etc/systemd/system/rangetrack-monitor.service"
TMR="etc/systemd/system/rangetrack-monitor.timer"

echo "1. fresh install"
new_root; run
check "exit 0" "$(cat "$W/rc")" "0"
check "service + timer written" "$(ls "$INSTALL_ROOT/$SVC" "$INSTALL_ROOT/$TMR" 2>/dev/null | wc -l | tr -d ' ')" "2"
check "runs the repo's monitor.sh as pi" "$(grep -E '^(User|ExecStart)=' "$INSTALL_ROOT/$SVC" | tr '\n' ' ')" "User=pi ExecStart=/bin/bash $PHASE2/monitor.sh "
check "every 5 min, first 2 min after boot" "$(grep -E '^On' "$INSTALL_ROOT/$TMR" | tr '\n' ' ')" "OnBootSec=2min OnUnitActiveSec=5min "
check "daemon-reload once, timer enabled" "$(calls 'systemctl daemon-reload')/$(calls 'systemctl enable --now rangetrack-monitor.timer')" "1/1"
check "says what it did" "$(tr '\n' '|' < "$W/out")" "field logger: systemd units installed|field logger: timer enabled|"

echo "2. second run: nothing changes, nothing printed"
: > "$W/calls"; run
check "silent" "$(cat "$W/out")" ""
check "no reload, no enable" "$(calls 'systemctl daemon-reload')/$(calls 'systemctl enable')" "0/0"

echo "3. old cron copy retired, other cron lines kept"
new_root
printf '%s\n' '0 * * * * bash /home/pi/x/update.sh >> /home/pi/update.log 2>&1' \
    '2-59/5 * * * * /bin/bash /home/pi/rtmon/rtmon.sh cron >/dev/null 2>>/home/pi/rtmon/cron.err #rtmon-monitor' \
    '@reboot /bin/sleep 120; /bin/bash /home/pi/rtmon/rtmon.sh boot #rtmon-monitor' > "$W/crontab"
run
check "rtmon lines gone" "$(grep -c rtmon-monitor "$W/crontab")" "0"
check "update line kept" "$(grep -c 'update.sh' "$W/crontab")" "1"
check "logged" "$(grep -c 'retired the old cron-based copy' "$W/out")" "1"

echo "4. crontab unreadable -> never rewritten"
new_root; touch "$W/crontab_unreadable"
printf '%s\n' 'keep me #rtmon-monitor' > "$W/crontab"
run
check "untouched" "$(cat "$W/crontab")" "keep me #rtmon-monitor"
check "no write attempted" "$(grep -c '^crontab -$' "$W/calls")" "0"

echo "5. no rtmon lines -> crontab not rewritten"
new_root; run
check "no write" "$(grep -c '^crontab -$' "$W/calls")" "0"

echo "6. sudo denied -> says so, exits 0"
new_root; touch "$W/sudo_denied"; run
check "exit 0" "$(cat "$W/rc")" "0"
check "explains" "$(grep -c 'needs passwordless sudo' "$W/out")" "2"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
