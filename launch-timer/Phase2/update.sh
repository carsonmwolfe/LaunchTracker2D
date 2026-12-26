#!/bin/bash
# Auto-updater for RangeTrack OS
# Runs hourly via cron. Pulls latest from GitHub, restarts server, clears cache.
#
# Cron setup (crontab -e on Pi):
#   0 * * * * /home/pi/Desktop/LaunchTracker2D/launch-timer/Phase2/update.sh >> /home/pi/update.log 2>&1

# RT_HOME / RT_REPO / RT_PORT / RT_TMP are only for tests/test_update.sh, which runs this in a sandbox.
RT_HOME="${RT_HOME:-/home/pi}"
RT_TMP="${RT_TMP:-/tmp}"
REPO_DIR="${RT_REPO:-$RT_HOME/Desktop/LaunchTracker2D}"
PORT="${RT_PORT:-5001}"
# Phase4 is the branch every Pi 3B+ runs. Override per unit by writing a branch
# name to /home/pi/.rangetrack_branch (the relay's set_branch command does that).
BRANCH="Phase4"
if [ -f "$RT_HOME/.rangetrack_branch" ]; then
    BRANCH=$(tr -d '[:space:]' < "$RT_HOME/.rangetrack_branch")
fi
LOG_PREFIX="[$(date '+%Y-%m-%d %H:%M:%S')]"
# Where a fresh copy of the code comes from if git on the card is damaged beyond repair
# (used only when the checkout's own record of it can't be read).
REPO_URL="${RT_REPO_URL:-https://github.com/carsonmwolfe/LaunchTracker2D.git}"
# The unit's own files in the app folder: git doesn't track them, a fresh copy keeps them.
OWN_FILES="settings.json settings.json.bak data_cache.json data_cache_year.json email_config.json t0_history.json"
UPDATE_LOG="$RT_HOME/.rangetrack_updates.json"
PENDING="$RT_HOME/.rangetrack_update_pending"     # "<from> <to>" while a new version is unproven
BAD_LIST="$RT_HOME/.rangetrack_bad_versions"      # versions that failed their health check
STATUS_FILE="$RT_HOME/.rangetrack_update_status"  # last result, for the watchdog / relay

# ── Lock — prevent supervisor and cron colliding ───────────────────────────────
# flock is let go by the kernel when this script ends, however it ends. (The old lock
# file outlived a killed run and blocked every update until the next reboot.)
exec 9> "$RT_TMP/rangetrack_update.lock"
if ! flock -n 9; then
    echo "$LOG_PREFIX Already running — skipping"
    exit 0
fi
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$RT_HOME/.rangetrack_last_check"

# ── Helpers: restart the app, prove a version works, roll back ─────────────────

write_status() {  # <result> <version> <detail>
    local detail
    detail=$(printf '%s' "$3" | tr -d '"\\')
    printf '{"time":"%s","result":"%s","version":"%s","detail":"%s"}\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" "$detail" > "$STATUS_FILE"
}

restart_app() {
    # Restart the Flask server. It runs under systemd (rangetrack-server.service,
    # Restart=always). This used to start its own copy instead, which raced systemd
    # for port 5001: whenever the copy won, the service failed and restarted every
    # ~10 s until the next reboot (53,084 times on a field unit, ~6 s of CPU each).
    echo "$LOG_PREFIX Restarting server..."
    pkill -f "python3 server.py" 2>/dev/null   # a copy left by an older version of this script
    sudo systemctl restart rangetrack-server
    for i in $(seq 1 20); do
        if curl -s -o /dev/null "http://localhost:$PORT/" --max-time 1 2>/dev/null; then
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
}

# Proves the version on disk works. Passes when, within 5 minutes (10 on 512 MB units):
#   - the server's /api/health reports the version on disk, so the new code is what's running
#   - /api/data answers with a launch list, so the main screen has its data
#   - on units with a screen, the page checked in within the last minute (it asks every 10 s)
#   - the update.sh on disk is valid, so the next update can still run
# "lenient" (used after a roll back) also accepts older versions that have no /api/health.
health_check() {
    local mode=$1 want wait_s deadline screen why="the server never answered" tmp mem
    want=$(git -C "$REPO_DIR" rev-parse --short HEAD)
    if ! bash -n "$REPO_DIR/launch-timer/Phase2/update.sh" 2>/dev/null; then
        echo "$LOG_PREFIX Health check FAILED: update.sh has a syntax error"
        return 1
    fi
    wait_s=${RT_HEALTH_WAIT:-300}
    mem=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
    if [ -z "$RT_HEALTH_WAIT" ] && [ -n "$mem" ] && [ "$mem" -lt 800 ]; then
        wait_s=600
    fi
    deadline=$(( $(date +%s) + wait_s ))
    screen=""; pgrep -f "launch-timer/Phase2/start.sh" >/dev/null && screen=1
    tmp=$(mktemp)
    while :; do
        rm -f "$tmp.h" "$tmp.d" "$tmp.v"
        if curl -s -m 5 -o "$tmp.h" "http://localhost:$PORT/api/health" \
           && curl -s -m 30 -o "$tmp.d" "http://localhost:$PORT/api/data"; then
            curl -s -m 5 -o "$tmp.v" "http://localhost:$PORT/api/version"
            MODE="$mode" WANT="$want" SCREEN="$screen" python3 - "$tmp" > "$tmp.r" <<'HC'
import json, os, sys
def load(p):
    try:
        return json.load(open(p))
    except Exception:
        return None
t = sys.argv[1]
h, d, v = load(t + '.h'), load(t + '.d'), load(t + '.v')
if not isinstance(h, dict):
    if os.environ['MODE'] != 'lenient' or not isinstance(v, dict):
        print('the server has no working /api/health')
        sys.exit()
    h = {'version': v.get('version'), 'page_age': 0}   # an older version: no page check possible
if h.get('version') != os.environ['WANT']:
    print('the server is running %s, not %s' % (h.get('version'), os.environ['WANT']))
elif not isinstance(d, dict) or not isinstance(d.get('launches'), list):
    print('/api/data is broken')
elif os.environ['SCREEN'] and (h.get('page_age') is None or h['page_age'] > 60):
    print('the screen page never checked in')
else:
    print('ok')
HC
            why=$(cat "$tmp.r")
        fi
        [ "$why" = ok ] && break
        [ "$(date +%s)" -ge "$deadline" ] && break
        sleep "${RT_HEALTH_STEP:-10}"
    done
    rm -f "$tmp" "$tmp.h" "$tmp.d" "$tmp.v" "$tmp.r"
    if [ "$why" = ok ]; then
        echo "$LOG_PREFIX Health check passed ($want)"
        return 0
    fi
    echo "$LOG_PREFIX Health check FAILED: $why"
    return 1
}

roll_back() {  # <last good version> <version that failed>
    echo "$LOG_PREFIX Rolling back to ${1:0:7}; ${2:0:7} won't be installed again"
    { cat "$BAD_LIST" 2>/dev/null; echo "$2"; } | tail -20 > "$BAD_LIST.tmp" && mv "$BAD_LIST.tmp" "$BAD_LIST"
    cp "$REPO_DIR/launch-timer/Phase2/settings.json" "$RT_TMP/rangetrack_settings.bak" 2>/dev/null
    if ! git -C "$REPO_DIR" reset --hard "$1" --quiet; then
        echo "$LOG_PREFIX ERROR: could not roll back to ${1:0:7}"
        rm -f "$PENDING"
        write_status rollback_failed "${2:0:7}" "git could not go back to ${1:0:7}"
        return 1
    fi
    [ -f "$REPO_DIR/launch-timer/Phase2/settings.json" ] \
        || cp "$RT_TMP/rangetrack_settings.bak" "$REPO_DIR/launch-timer/Phase2/settings.json" 2>/dev/null
    chmod +x "$REPO_DIR/launch-timer/Phase2/update.sh" "$REPO_DIR/launch-timer/Phase2/start.sh" 2>/dev/null
    restart_app
    rm -f "$PENDING"
    if health_check lenient; then
        write_status rolled_back "${1:0:7}" "${2:0:7} failed its health check"
    else
        write_status rollback_unhealthy "${1:0:7}" "${2:0:7} failed its health check and ${1:0:7} is not healthy either"
    fi
    curl -s -X POST "http://localhost:$PORT/api/notify-push" -H "Content-Type: application/json" \
        -d "{\"title\":\"UPDATE ROLLED BACK\",\"msg\":\"${2:0:7} failed its check, back on ${1:0:7}\"}" > /dev/null 2>&1
}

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

# ── Check the code a minute after every start-up, not just hourly ─────────────────
# So a power cut that damaged the code is repaired at the next start-up instead of up to
# an hour later. The line checks update.sh itself first: if the cut left it empty or
# broken, it's put back from git before it runs. Only a crontab that was read
# successfully and already has the hourly update is rewritten.
BOOT_LINE="@reboot sleep 60; cd $REPO_DIR && { [ -s launch-timer/Phase2/update.sh ] && bash -n launch-timer/Phase2/update.sh || git checkout -f HEAD -- launch-timer/Phase2/update.sh; }; bash launch-timer/Phase2/update.sh >> $RT_HOME/update.log 2>&1"
if CURRENT_CRON=$(crontab -l 2>/dev/null) && echo "$CURRENT_CRON" | grep -q '^[^#].*update\.sh' \
        && ! echo "$CURRENT_CRON" | grep -qxF "$BOOT_LINE"; then
    { echo "$CURRENT_CRON" | grep -v '^@reboot.*update\.sh'; echo "$BOOT_LINE"; } | crontab - \
        && echo "$LOG_PREFIX Added the start-up code check to crontab"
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

# ── OS settings ────────────────────────────────────────────────────────────────
# Holds the kernel, firmware and browser at their tested versions, turns off the
# daily package-list downloads, and writes the SD card's journal less often (see
# install_os_settings.sh). Every hourly check, like the installers above.
OS_INSTALLER="$REPO_DIR/launch-timer/Phase2/install_os_settings.sh"
[ -f "$OS_INSTALLER" ] && bash "$OS_INSTALLER" 2>&1 | sed "s/^/$LOG_PREFIX /"

# ── Sanity checks ──────────────────────────────────────────────────────────────

if [ ! -d "$REPO_DIR/.git" ]; then
    echo "$LOG_PREFIX ERROR: $REPO_DIR is not a git repo — aborting"
    exit 1
fi

cd "$REPO_DIR" || { echo "$LOG_PREFIX ERROR: cannot cd to $REPO_DIR"; exit 1; }

# ── Repair the code if a power cut damaged it ──────────────────────────────────
# A cut while git is writing (an update, or the hourly check refreshing its index) can
# leave a code file empty or half-written, git's index damaged, or git's stored copy
# of the code damaged. git then failed every hour from then on, or worse, git was fine
# but a file the app needs was empty and every run stopped at "already up to date".
# Every run (hourly, and a minute after every start-up) now checks, in this order:
#   1. git's index damaged: rebuilt from the installed version (no download needed)
#   2. code files that differ from the installed version: put back from git's copy,
#      then the app restarts on the repaired files
#   3. git's own copy damaged: a fresh copy is downloaded beside it, this unit's own
#      files (settings, saved data) are carried over, and the two are swapped
# File modes are ignored: units add the execute bit that git doesn't store.
GIT="git -c core.fileMode=false"

fresh_copy() {  # <why>
    local url new="$REPO_DIR.new" old="$REPO_DIR.damaged" f
    echo "$LOG_PREFIX git's copy of the code is damaged ($1): downloading a fresh copy"
    url=$(git -C "$REPO_DIR" config --get remote.origin.url 2>/dev/null)
    rm -rf "$new"
    if ! git clone -q --branch "$BRANCH" "${url:-$REPO_URL}" "$new" 2>&1 | sed "s/^/$LOG_PREFIX /" \
            || ! git -C "$new" rev-parse -q --verify HEAD >/dev/null; then
        rm -rf "$new"
        echo "$LOG_PREFIX ERROR: couldn't download a fresh copy (no internet?); trying again next run"
        return 1
    fi
    for f in $OWN_FILES; do
        [ -s "$REPO_DIR/launch-timer/Phase2/$f" ] && cp -p "$REPO_DIR/launch-timer/Phase2/$f" "$new/launch-timer/Phase2/$f"
    done
    chmod +x "$new/launch-timer/Phase2/update.sh" "$new/launch-timer/Phase2/start.sh"
    sync
    rm -rf "$old"
    if ! mv "$REPO_DIR" "$old"; then
        rm -rf "$new"; echo "$LOG_PREFIX ERROR: couldn't move the damaged copy aside"; return 1
    fi
    if ! mv "$new" "$REPO_DIR"; then
        mv "$old" "$REPO_DIR"; echo "$LOG_PREFIX ERROR: couldn't put the fresh copy in place"; return 1
    fi
    sync
    rm -rf "$old"
    cd "$REPO_DIR" || return 1
    echo "$LOG_PREFIX Fresh copy installed ($(git rev-parse --short HEAD)); unit's settings kept"
    write_status repaired "$(git rev-parse --short HEAD)" "fresh copy of the code after damage: $1"
    restart_app
}

repair_code() {
    local changed locks
    # A cut mid-write leaves git's lock files behind, and git then refuses every change
    # ("index.lock: File exists"). This run holds the update lock, so any left are stale.
    locks=$(find .git -maxdepth 4 -name '*.lock' -mmin +2 2>/dev/null)
    if [ -n "$locks" ]; then
        echo "$LOG_PREFIX Removing git lock files left by an interrupted write: $(echo $locks)"
        rm -f $locks
    fi
    if ! git rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1 || ! git cat-file -e 'HEAD^{tree}' 2>/dev/null; then
        fresh_copy "the installed version can't be read"; return
    fi
    if ! $GIT status --porcelain --untracked-files=no >/dev/null 2>&1; then
        echo "$LOG_PREFIX git's index is damaged (power cut?): rebuilding it"
        rm -f .git/index .git/index.lock
        if ! git reset -q 2>/dev/null || ! $GIT status --porcelain --untracked-files=no >/dev/null 2>&1; then
            fresh_copy "the index couldn't be rebuilt"; return
        fi
    fi
    changed=$($GIT status --porcelain --untracked-files=no 2>/dev/null)
    [ -z "$changed" ] && return 0
    echo "$LOG_PREFIX Code files differ from the installed version (power cut?): $(echo "$changed" | awk '{ print $NF }' | head -5 | tr '\n' ' ')- putting them back"
    cp "$REPO_DIR/launch-timer/Phase2/settings.json" "$RT_TMP/rangetrack_settings.bak" 2>/dev/null
    if ! $GIT reset -q --hard HEAD 2>&1 | sed "s/^/$LOG_PREFIX /" || [ -n "$($GIT status --porcelain --untracked-files=no 2>/dev/null)" ]; then
        fresh_copy "files couldn't be restored from it"; return
    fi
    sync
    chmod +x "$REPO_DIR/launch-timer/Phase2/update.sh" "$REPO_DIR/launch-timer/Phase2/start.sh"
    write_status repaired "$(git rev-parse --short HEAD)" "code files put back after damage"
    restart_app
}
repair_code

# ── Finish an unproven update ──────────────────────────────────────────────────
# A run cut off (power loss, reboot, killed) after installing a new version but before
# its health check leaves PENDING behind. Finish that check first.
if [ -f "$PENDING" ]; then
    read -r P_FROM P_TO < "$PENDING"
    if [ -n "$P_TO" ] && [ "$(git rev-parse HEAD)" = "$P_TO" ]; then
        echo "$LOG_PREFIX The update to ${P_TO:0:7} was never confirmed — checking it now"
        if health_check strict; then
            rm -f "$PENDING"; write_status ok "${P_TO:0:7}" "confirmed by a later run"
        else
            roll_back "$P_FROM" "$P_TO"
            exit 0
        fi
    else
        rm -f "$PENDING"
    fi
fi

# Check we are on the right branch (or switch to it). Force the switch, discarding
# local changes to tracked files (e.g. settings.json the app writes) — we hard-reset
# to origin below anyway, so a dirty tree must not block a channel switch.
SWITCHED=""
FROM=$(git rev-parse HEAD)   # the version running now: what a failed update rolls back to
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ "$CURRENT_BRANCH" != "$BRANCH" ]; then
    echo "$LOG_PREFIX WARNING: on branch '$CURRENT_BRANCH', switching to '$BRANCH'"
    git fetch origin "$BRANCH" --quiet 2>/dev/null
    echo "$FROM $(git rev-parse "origin/$BRANCH" 2>/dev/null)" > "$PENDING"
    git checkout -f -B "$BRANCH" "origin/$BRANCH" --quiet || { rm -f "$PENDING"; echo "$LOG_PREFIX ERROR: cannot checkout $BRANCH"; exit 1; }
    SWITCHED=1
fi

# ── Fetch ──────────────────────────────────────────────────────────────────────

echo "$LOG_PREFIX Fetching origin/$BRANCH..."
if ! git fetch origin "$BRANCH" --quiet 2>&1; then
    # GitHub answering while the fetch fails means git's copy on the card is damaged
    if git ls-remote --exit-code "$(git config --get remote.origin.url 2>/dev/null || echo "$REPO_URL")" "$BRANCH" >/dev/null 2>&1; then
        fresh_copy "the download failed although GitHub answers"
        exit 0
    fi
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

if [ -z "$SWITCHED" ] && grep -qx "$REMOTE" "$BAD_LIST" 2>/dev/null; then
    echo "$LOG_PREFIX Skipping ${REMOTE:0:7}: it failed its health check before (staying on ${LOCAL:0:7})"
    exit 0
fi

echo "$LOG_PREFIX Update available: $LOCAL → $REMOTE"

# ── Apply update ───────────────────────────────────────────────────────────────

# Preserve user settings across the hard reset. settings.json is now untracked
# (git won't touch it), but this also covers the one-time transition update where
# it's still tracked and would otherwise be wiped back to repo defaults.
cp "$REPO_DIR/launch-timer/Phase2/settings.json" "$RT_TMP/rangetrack_settings.bak" 2>/dev/null

# Hard reset — always matches remote exactly, no conflicts possible.
# PENDING marks the new version as unproven until its health check passes.
echo "$FROM $REMOTE" > "$PENDING"
sync "$PENDING" 2>/dev/null || sync   # on the card before any code changes, so a cut mid-update still gets the health check
git reset --hard "origin/$BRANCH"
RESET_EXIT=$?
sync   # the SD card journal is written every 60 s; make the new files safe from a power cut now

if [ $RESET_EXIT -ne 0 ]; then
    echo "$LOG_PREFIX ERROR: git reset --hard failed (exit $RESET_EXIT)"
    rm -f "$PENDING"
    fresh_copy "installing the new version failed"   # lands on the new version itself
    exit 0
fi

# Restore user settings if the reset removed them (transition update)
if [ ! -f "$REPO_DIR/launch-timer/Phase2/settings.json" ] && [ -f "$RT_TMP/rangetrack_settings.bak" ]; then
    cp "$RT_TMP/rangetrack_settings.bak" "$REPO_DIR/launch-timer/Phase2/settings.json"
    echo "$LOG_PREFIX Restored user settings after reset"
fi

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
StandardOutput=append:$RT_HOME/server.log
StandardError=append:$RT_HOME/server.log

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
if [ ! -f "$TAILSCALE_OVERRIDE" ] || ! grep -q "NetworkManager-wait-online" "$TAILSCALE_OVERRIDE" 2>/dev/null; then
    sudo mkdir -p "$(dirname "$TAILSCALE_OVERRIDE")"
    printf '[Unit]\nAfter=NetworkManager-wait-online.service\nWants=NetworkManager-wait-online.service\n\n[Service]\nRestart=on-failure\nRestartSec=10s\n' | sudo tee "$TAILSCALE_OVERRIDE" > /dev/null
    sudo systemctl daemon-reload
    echo "$LOG_PREFIX Tailscale systemd override installed"
fi

# Ensure gnome-keyring is permanently disabled
CHANGED_KR=0
for KR in gnome-keyring-secrets gnome-keyring-ssh gnome-keyring-pkcs11 gnome-keyring-gpg; do
    KR_FILE="$RT_HOME/.config/autostart/${KR}.desktop"
    if [ ! -f "$KR_FILE" ] || ! grep -q "Hidden=true" "$KR_FILE" 2>/dev/null; then
        mkdir -p "$RT_HOME/.config/autostart"
        printf '[Desktop Entry]\nType=Application\nHidden=true\n' > "$KR_FILE"
        CHANGED_KR=1
    fi
done
[ "$CHANGED_KR" -eq 1 ] && echo "$LOG_PREFIX gnome-keyring disabled"

# ── Clear cache + restart ──────────────────────────────────────────────────────

# Rotate server log — keep last 500 lines to prevent SD card fill. The copy is written
# beside it and flushed to the card before the rename: it used to be made in /tmp (RAM)
# and copied across, and a power cut within the next minute left server.log empty.
if [ -f "$RT_HOME/server.log" ]; then
    tail -500 "$RT_HOME/server.log" > "$RT_HOME/server.log.tmp" \
        && { sync "$RT_HOME/server.log.tmp" 2>/dev/null || sync; } \
        && mv "$RT_HOME/server.log.tmp" "$RT_HOME/server.log"
fi

restart_app

# ── Prove the new version works, or go back ────────────────────────────────────
if health_check strict; then
    rm -f "$PENDING"
    write_status ok "${NEW_HEAD:0:7}" "updated from ${FROM:0:7}"
else
    roll_back "$FROM" "$NEW_HEAD"
    exit 0
fi

# ── Log the update ─────────────────────────────────────────────────────────────

SHORT=$(git -C "$REPO_DIR" log -1 --pretty="%s" 2>/dev/null)
TIME=$(date '+%Y-%m-%d %H:%M:%S')
COMMIT_MSG="$SHORT" COMMIT_TIME="$TIME" COMMIT_FROM="$FROM" COMMIT_TO="$NEW_HEAD" UPDATE_LOG="$UPDATE_LOG" \
python3 - <<'PYEOF'
import json, os
log_file = os.environ['UPDATE_LOG']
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
if not isinstance(updates, list):
    updates = []
updates.append(entry)
updates = updates[-20:]
with open(log_file + '.tmp', 'w') as f:   # whole or not at all: a power cut can't leave it half-written
    json.dump(updates, f)
    f.flush()
    os.fsync(f.fileno())
os.replace(log_file + '.tmp', log_file)
print('Update logged.')
PYEOF

echo "$LOG_PREFIX Done: $SHORT"
curl -s -X POST "http://localhost:$PORT/api/notify-push" \
    -H "Content-Type: application/json" \
    -d "{\"title\":\"UPDATE COMPLETE\",\"msg\":\"$SHORT\"}" > /dev/null 2>&1
