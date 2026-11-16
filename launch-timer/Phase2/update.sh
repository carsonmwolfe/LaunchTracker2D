#!/bin/bash
# Auto-updater for RangeTrack OS
# Runs hourly via cron. Pulls latest from GitHub, restarts server, clears cache.
#
# Cron setup (crontab -e on Pi):
#   0 * * * * /home/pi/Desktop/LaunchTracker2D/launch-timer/Phase2/update.sh >> /home/pi/update.log 2>&1

REPO_DIR="/home/pi/Desktop/LaunchTracker2D"
# Phase4 is the branch every Pi 3B+ runs. Override per unit by writing a branch
# name to /home/pi/.rangetrack_branch (the relay's set_branch command does that).
BRANCH="Phase4"
if [ -f /home/pi/.rangetrack_branch ]; then
    BRANCH=$(cat /home/pi/.rangetrack_branch | tr -d '[:space:]')
fi
LOG_PREFIX="[$(date '+%Y-%m-%d %H:%M:%S')]"
UPDATE_LOG="/home/pi/.rangetrack_updates.json"
LOCK_FILE="/tmp/rangetrack_update.lock"

# ── Lock — prevent supervisor and cron colliding ───────────────────────────────
if [ -e "$LOCK_FILE" ]; then
    echo "$LOG_PREFIX Already running (lock exists) — skipping"
    exit 0
fi
trap 'rm -f "$LOCK_FILE"' EXIT
touch "$LOCK_FILE"
date -u '+%Y-%m-%dT%H:%M:%SZ' > /home/pi/.rangetrack_last_check

# ── Retire the nightly 4am reboot ──────────────────────────────────────────────
# On these units the 4am reboot was the moment they dropped offline (some boots
# come up without network until the next one), and start.sh now restarts a dead
# browser itself. This runs on every hourly check, before the up-to-date exit,
# because the run that pulls this change is still executing the old copy of this
# script (bash keeps reading the file it opened), which re-adds the line once.
# Only rewrites the crontab when it was read successfully and has the line, so a
# failed `crontab -l` can never wipe the hourly update entry.
if CURRENT_CRON=$(crontab -l 2>/dev/null) && echo "$CURRENT_CRON" | grep -q "rangetrack nightly reboot"; then
    echo "$CURRENT_CRON" | grep -v "rangetrack nightly reboot" | crontab - \
        && echo "$LOG_PREFIX Removed nightly 4am reboot from crontab"
fi

# ── WiFi watchdog ──────────────────────────────────────────────────────────────
# Reconnects when NetworkManager has given up on every network (see
# wifi_watchdog.sh). Also runs on every hourly check, before the up-to-date exit,
# for the same reason as above. The installer writes only what changed, so it's
# silent unless something was installed or failed.
WD_INSTALLER="$REPO_DIR/launch-timer/Phase2/install_wifi_watchdog.sh"
[ -f "$WD_INSTALLER" ] && bash "$WD_INSTALLER" 2>&1 | sed "s/^/$LOG_PREFIX /"

# ── Field logger ───────────────────────────────────────────────────────────────
# WiFi outage / router / power history in /home/pi/rtmon that survives restarts
# (see monitor.sh). Installed the same way as the watchdog, for the same reason.
MON_INSTALLER="$REPO_DIR/launch-timer/Phase2/install_monitor.sh"
[ -f "$MON_INSTALLER" ] && bash "$MON_INSTALLER" 2>&1 | sed "s/^/$LOG_PREFIX /"

# ── Screen refresh rate ────────────────────────────────────────────────────────
# Keeps the 7" screen's radio noise off the WiFi channel in use (55 Hz while the
# network is on 2.4 GHz channels 1-4 or 10-11, else the panel's own 60 Hz; see
# display_rate.sh). start.sh re-checks every minute; this covers a start.sh that
# was already running before the update. Silent unless it changes something.
SCREEN_RATE="$REPO_DIR/launch-timer/Phase2/display_rate.sh"
[ -f "$SCREEN_RATE" ] && bash "$SCREEN_RATE" 2>&1 | sed "s/^/$LOG_PREFIX /"

# ── Sanity checks ──────────────────────────────────────────────────────────────

if [ ! -d "$REPO_DIR/.git" ]; then
    echo "$LOG_PREFIX ERROR: $REPO_DIR is not a git repo — aborting"
    exit 1
fi

cd "$REPO_DIR" || { echo "$LOG_PREFIX ERROR: cannot cd to $REPO_DIR"; exit 1; }

# Check git is working
if ! git status --short > /dev/null 2>&1; then
    echo "$LOG_PREFIX ERROR: git not working in $REPO_DIR — aborting"
    exit 1
fi

# Check we are on the right branch (or switch to it). Force the switch, discarding
# local changes to tracked files (e.g. settings.json the app writes) — we hard-reset
# to origin below anyway, so a dirty tree must not block a channel switch.
SWITCHED=""
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ "$CURRENT_BRANCH" != "$BRANCH" ]; then
    echo "$LOG_PREFIX WARNING: on branch '$CURRENT_BRANCH', switching to '$BRANCH'"
    git fetch origin "$BRANCH" --quiet 2>/dev/null
    git checkout -f -B "$BRANCH" "origin/$BRANCH" --quiet || { echo "$LOG_PREFIX ERROR: cannot checkout $BRANCH"; exit 1; }
    SWITCHED=1
fi

# ── Fetch ──────────────────────────────────────────────────────────────────────

echo "$LOG_PREFIX Fetching origin/$BRANCH..."
if ! git fetch origin "$BRANCH" --quiet 2>&1; then
    echo "$LOG_PREFIX ERROR: git fetch failed — no internet? Skipping update."
    exit 1
fi

LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse "origin/$BRANCH" 2>/dev/null)

if [ -z "$REMOTE" ]; then
    echo "$LOG_PREFIX ERROR: could not resolve origin/$BRANCH — skipping"
    exit 1
fi

# Right after a branch switch HEAD already matches the remote, but the app that's
# running is still the old branch's: carry on so the steps below run and restart it.
if [ "$LOCAL" = "$REMOTE" ] && [ -z "$SWITCHED" ]; then
    echo "$LOG_PREFIX Already up to date ($LOCAL)"
    exit 0
fi

echo "$LOG_PREFIX Update available: $LOCAL → $REMOTE"

# ── Apply update ───────────────────────────────────────────────────────────────

# Preserve user settings across the hard reset. settings.json is now untracked
# (git won't touch it), but this also covers the one-time transition update where
# it's still tracked and would otherwise be wiped back to repo defaults.
cp "$REPO_DIR/launch-timer/Phase2/settings.json" /tmp/rangetrack_settings.bak 2>/dev/null

# Hard reset — always matches remote exactly, no conflicts possible
git reset --hard "origin/$BRANCH"
RESET_EXIT=$?

if [ $RESET_EXIT -ne 0 ]; then
    echo "$LOG_PREFIX ERROR: git reset --hard failed (exit $RESET_EXIT) — aborting"
    exit 1
fi

# Restore user settings if the reset removed them (transition update)
if [ ! -f "$REPO_DIR/launch-timer/Phase2/settings.json" ] && [ -f /tmp/rangetrack_settings.bak ]; then
    cp /tmp/rangetrack_settings.bak "$REPO_DIR/launch-timer/Phase2/settings.json"
    echo "$LOG_PREFIX Restored user settings after reset"
fi

# Back up server.py BEFORE the reset so corruption recovery has a fallback
BACKUP_PY="/home/pi/.rangetrack_server_backup.py"
cp "$REPO_DIR/launch-timer/Phase2/server.py" "$BACKUP_PY" 2>/dev/null
# Ensure key files are owned by pi so server.py can write settings etc.
chown pi:pi "$REPO_DIR/launch-timer/Phase2/settings.json" 2>/dev/null
chown pi:pi "$REPO_DIR/launch-timer/Phase2/data_cache.json" 2>/dev/null

# Verify server.py wasn't corrupted (SD card write failure during power cut)
SERVER_PY="$REPO_DIR/launch-timer/Phase2/server.py"
if [ ! -s "$SERVER_PY" ]; then
    echo "$LOG_PREFIX ERROR: server.py is empty after git reset (SD card corruption?) — retrying fetch"
    git fetch origin "$BRANCH" --quiet
    git reset --hard "origin/$BRANCH"
    if [ ! -s "$SERVER_PY" ]; then
        echo "$LOG_PREFIX ERROR: server.py still empty after retry — aborting update"
        exit 1
    fi
    echo "$LOG_PREFIX server.py recovered successfully"
fi

# Verify we actually got to the right commit
NEW_HEAD=$(git rev-parse HEAD)
if [ "$NEW_HEAD" != "$REMOTE" ]; then
    echo "$LOG_PREFIX ERROR: after reset, HEAD=$NEW_HEAD but expected $REMOTE — something is wrong"
    exit 1
fi

echo "$LOG_PREFIX Successfully updated to $NEW_HEAD"

# Re-apply execute permission (lost on every git reset --hard)
chmod +x "$REPO_DIR/launch-timer/Phase2/update.sh"
chmod +x "$REPO_DIR/launch-timer/Phase2/start.sh"

# ── Provision — sync system configs that may have changed in setup.sh ─────────
# This runs on every successful pull so existing Pis don't need reimaging.

PHASE2="$REPO_DIR/launch-timer/Phase2"

# Strip retired cron jobs. The nightly 4am reboot is no longer installed (see the
# note near the top). health.py is intentionally NOT re-added: Flask is now
# supervised by systemd (rangetrack-server.service), and health.py would fight it.
CRON_TMP=$(mktemp)
crontab -l 2>/dev/null | grep -v "health.py" | grep -v "webkit_launch" | grep -v "rangetrack nightly reboot" > "$CRON_TMP"
crontab "$CRON_TMP" && echo "$LOG_PREFIX Cron jobs provisioned"
rm -f "$CRON_TMP"

# Passwordless sudo for pi — this is an appliance, and provisioning (installing
# packages, writing /etc, managing systemd) must work non-interactively. Written
# to a temp file and validated with visudo before install so a bad line can never
# lock out sudo.
echo 'pi ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/rangetrack.tmp > /dev/null
if sudo visudo -c -f /etc/sudoers.d/rangetrack.tmp >/dev/null 2>&1; then
    sudo mv /etc/sudoers.d/rangetrack.tmp /etc/sudoers.d/rangetrack
    sudo chmod 440 /etc/sudoers.d/rangetrack
    echo "$LOG_PREFIX sudoers updated (passwordless)"
else
    sudo rm -f /etc/sudoers.d/rangetrack.tmp
fi

# Flask runs under systemd (Restart=always) — install/refresh the unit + enable it.
sudo tee /etc/systemd/system/rangetrack-server.service >/dev/null <<UNIT
[Unit]
Description=RangeTrack countdown server
After=network.target

[Service]
User=pi
WorkingDirectory=$PHASE2
ExecStart=/usr/bin/python3 server.py
Restart=always
RestartSec=3
Nice=-10
StandardOutput=append:/home/pi/server.log
StandardError=append:/home/pi/server.log

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable rangetrack-server >/dev/null 2>&1
echo "$LOG_PREFIX rangetrack-server.service provisioned"

# WiFi power-save is kept off by NetworkManager's own config (wifi.powersave=2,
# written by install_wifi_watchdog.sh). The dispatcher script this used to install
# called /usr/sbin/iw, which isn't installed, so it failed on every WiFi event and
# its failure lines ended up as the WiFi screen's error message. Remove it.
sudo rm -f /etc/NetworkManager/dispatcher.d/99-wifi-powersave-off

# Ensure WiFi country is set — REQUIRED for 5GHz to work on Raspberry Pi.
# Without a regulatory country the radio refuses ALL 5GHz channels, so any
# 5GHz network fails to connect (and often mis-reports as a wrong password).
WIFI_COUNTRY="US"
CUR_REG=$(iw reg get 2>/dev/null | grep -m1 '^country' | awk '{print $2}' | tr -d ':')
if [ "$CUR_REG" != "$WIFI_COUNTRY" ]; then
    command -v raspi-config >/dev/null 2>&1 && sudo raspi-config nonint do_wifi_country "$WIFI_COUNTRY" 2>/dev/null
    sudo iw reg set "$WIFI_COUNTRY" 2>/dev/null || true
    sudo rfkill unblock wifi 2>/dev/null || true
    echo "$LOG_PREFIX WiFi country set to $WIFI_COUNTRY (enables 5GHz)"
fi

# WiFi reliability: on every saved wifi profile, disable power-save and retry
# autoconnect forever. NOTE: autoconnect-retries does NOT stop NetworkManager from
# giving up after a timed-out reconnect: that failure blocks the network as
# "no-secrets", which this setting doesn't touch (seen on a field unit
# 2026-10-16: a network that had it still sat blocked for 16 hours).
# wifi_watchdog.sh is what handles that. Also, the WiFi screen recreates a
# profile when you connect, which drops these settings until the next update.
# nmcli only — on some units sudo is passwordless ONLY for a whitelist (nmcli,
# systemctl restart NM, reboot...), so sudo tee/iw writes silently fail.
nmcli -t -f NAME,TYPE con show 2>/dev/null | awk -F: '$2=="802-11-wireless"{print $1}' | while read -r P; do
    sudo nmcli connection modify "$P" 802-11-wireless.powersave 2 connection.autoconnect-retries 0 2>/dev/null || true
done
echo "$LOG_PREFIX WiFi reliability applied to saved profiles (powersave off, infinite retries)"

# Ensure Tailscale restarts after failure and waits for NetworkManager
# (tailscaled starts before WiFi is connected at boot and fails silently)
TAILSCALE_OVERRIDE="/etc/systemd/system/tailscaled.service.d/rangetrack.conf"
if [ ! -f "$TAILSCALE_OVERRIDE" ] || ! grep -q "network-online" "$TAILSCALE_OVERRIDE" 2>/dev/null; then
    sudo mkdir -p "$(dirname "$TAILSCALE_OVERRIDE")"
    printf '[Unit]\nAfter=NetworkManager-wait-online.service\nWants=NetworkManager-wait-online.service\n\n[Service]\nRestart=on-failure\nRestartSec=10s\n' | sudo tee "$TAILSCALE_OVERRIDE" > /dev/null
    sudo systemctl daemon-reload
    echo "$LOG_PREFIX Tailscale systemd override installed"
fi

# Ensure gnome-keyring is permanently disabled
CHANGED_KR=0
for KR in gnome-keyring-secrets gnome-keyring-ssh gnome-keyring-pkcs11 gnome-keyring-gpg; do
    KR_FILE="/home/pi/.config/autostart/${KR}.desktop"
    if [ ! -f "$KR_FILE" ] || ! grep -q "Hidden=true" "$KR_FILE" 2>/dev/null; then
        mkdir -p /home/pi/.config/autostart
        printf '[Desktop Entry]\nType=Application\nHidden=true\n' > "$KR_FILE"
        CHANGED_KR=1
    fi
done
[ "$CHANGED_KR" -eq 1 ] && echo "$LOG_PREFIX gnome-keyring disabled"

# ── Clear cache + restart ──────────────────────────────────────────────────────

# Rotate server log — keep last 500 lines to prevent SD card fill
if [ -f /home/pi/server.log ]; then
    tail -500 /home/pi/server.log > /tmp/server.log.tmp && mv /tmp/server.log.tmp /home/pi/server.log
fi

# Restart the Flask server. It runs under systemd (rangetrack-server.service,
# Restart=always). This used to start its own copy instead, which raced systemd
# for port 5001: whenever the copy won, the service failed and restarted every
# ~10 s until the next reboot (53,084 times on a field unit, ~6 s of CPU each).
echo "$LOG_PREFIX Restarting server..."
pkill -f "python3 server.py" 2>/dev/null   # a copy left by an older version of this script
sudo systemctl restart rangetrack-server
for i in $(seq 1 20); do
    if curl -s -o /dev/null http://localhost:5001/ --max-time 1 2>/dev/null; then
        echo "$LOG_PREFIX Server ready (PID $(systemctl show -p MainPID --value rangetrack-server))"
        break
    fi
    sleep 1.5
done
systemctl is-active --quiet rangetrack-server \
    || echo "$LOG_PREFIX ERROR: server failed to start — check server.log"

# Restart the browser so it loads the new pages. start.sh (run by the desktop
# session) supervises it and relaunches it within ~15 s. This used to launch one
# itself as well, and when the two overlapped a second browser was left running.
if pgrep -f "launch-timer/Phase2/start.sh" >/dev/null; then
    pkill -f webkit_launch.py 2>/dev/null
    pkill -f chromium 2>/dev/null
    echo "$LOG_PREFIX Browser stopped; start.sh relaunches it"
else
    echo "$LOG_PREFIX WARNING: start.sh isn't running, so the browser wasn't restarted"
fi

# ── Log the update ─────────────────────────────────────────────────────────────

SHORT=$(git -C "$REPO_DIR" log -1 --pretty="%s" 2>/dev/null)
TIME=$(date '+%Y-%m-%d %H:%M:%S')
COMMIT_MSG="$SHORT" COMMIT_TIME="$TIME" COMMIT_FROM="$LOCAL" COMMIT_TO="$NEW_HEAD" \
python3 - <<'PYEOF'
import json, os
log_file = os.environ['HOME'] + '/.rangetrack_updates.json'
entry = {
    'time':   os.environ.get('COMMIT_TIME', ''),
    'commit': os.environ.get('COMMIT_MSG',  ''),
    'from':   os.environ.get('COMMIT_FROM', ''),
    'to':     os.environ.get('COMMIT_TO',   ''),
}
try:
    with open(log_file) as f:
        updates = json.load(f)
except Exception:
    updates = []
updates.append(entry)
updates = updates[-20:]
with open(log_file, 'w') as f:
    json.dump(updates, f)
print('Update logged.')
PYEOF

echo "$LOG_PREFIX Done: $SHORT"
curl -s -X POST http://localhost:5001/api/notify-push \
    -H "Content-Type: application/json" \
    -d "{\"title\":\"UPDATE COMPLETE\",\"msg\":\"$SHORT\"}" > /dev/null 2>&1
