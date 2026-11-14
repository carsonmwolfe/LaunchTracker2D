#!/bin/bash
# Installs the field logger (monitor.sh) as a systemd timer that runs it every
# 5 minutes as pi. Called by setup.sh and by update.sh every hour. Idempotent and
# quiet: a file is rewritten only when its content changed, and nothing is printed
# unless something changed or failed.
#
# Replaces the earlier hand-installed copy that ran from pi's crontab (lines
# tagged #rtmon-monitor). Its logs in /home/pi/rtmon are kept and carried on.

PHASE2="$(cd "$(dirname "$0")" && pwd)"
ROOT="${INSTALL_ROOT:-}"   # empty on a unit; a scratch dir in tests
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"
CHANGED=0

# install_if_changed <dest> <mode>   (new content on stdin) -> 0 if written
install_if_changed() {
    local tmp rc=1
    tmp=$(mktemp) || return 1
    cat > "$tmp"
    if ! cmp -s "$tmp" "$1" 2>/dev/null; then
        if $SUDO install -m "$2" "$tmp" "$1"; then rc=0
        else echo "field logger: could not write $1 (needs passwordless sudo)"; rc=2; fi
    fi
    rm -f "$tmp"
    return $rc
}

install_if_changed "$ROOT/etc/systemd/system/rangetrack-monitor.service" 644 <<UNIT && CHANGED=1
[Unit]
Description=RangeTrack field logger (WiFi, network, power and app health)
After=NetworkManager.service

[Service]
Type=oneshot
User=pi
ExecStart=/bin/bash $PHASE2/monitor.sh
TimeoutStartSec=120
Nice=10
IOSchedulingClass=idle
UNIT

install_if_changed "$ROOT/etc/systemd/system/rangetrack-monitor.timer" 644 <<'UNIT' && CHANGED=1
[Unit]
Description=Run the RangeTrack field logger every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT

if [ "$CHANGED" -eq 1 ]; then
    $SUDO systemctl daemon-reload
    echo "field logger: systemd units installed"
fi
if ! systemctl is-enabled --quiet rangetrack-monitor.timer 2>/dev/null \
   || ! systemctl is-active --quiet rangetrack-monitor.timer 2>/dev/null; then
    $SUDO systemctl enable --now rangetrack-monitor.timer >/dev/null 2>&1 \
        && echo "field logger: timer enabled" \
        || echo "field logger: could not enable the timer"
fi

# Retire the hand-installed copy. Only rewrites the crontab when it was read
# successfully and has those lines, so a failed read can never wipe it.
CRONTAB=(crontab); [ "$(id -u)" -eq 0 ] && CRONTAB=(crontab -u pi)
if CUR=$("${CRONTAB[@]}" -l 2>/dev/null) && grep -q '#rtmon-monitor' <<<"$CUR"; then
    grep -v '#rtmon-monitor' <<<"$CUR" | "${CRONTAB[@]}" - \
        && echo "field logger: retired the old cron-based copy"
fi
exit 0
