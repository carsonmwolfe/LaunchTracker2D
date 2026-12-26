#!/bin/bash
# Tests for update.sh's health check and automatic roll back. Each case builds a sandbox:
# a local "GitHub" (bare repo), a clone as the unit's checkout, a fake app server that the
# fake systemctl restarts, and fake sudo/crontab/pgrep/pkill/flock first on PATH. The real
# update.sh runs against it exactly as cron runs it.
#   bash tests/test_update.sh

HERE="$(cd "$(dirname "$0")" && pwd)"
UPDATER="$HERE/../update.sh"
PASS=0; FAIL=0
T=$(mktemp -d)
cleanup() { for f in "$T"/*/server.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done; pkill -f "$T/" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/bin"

check() {  # <name> <got> <want>
    if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  ok   $1"
    else FAIL=$((FAIL + 1)); echo "  FAIL $1: got '$2', want '$3'"; fi
}

# ── fakes ─────────────────────────────────────────────────────────────────────
cat > "$T/bin/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >> "$W/calls"
case "$1" in
  systemctl) shift; exec systemctl "$@" ;;
  tee) cat > /dev/null ;;   # never write the Mac's / Pi's real /etc
esac
exit 0
EOF
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
# Fake systemd for rangetrack-server: the server is $RT_REPO/launch-timer/Phase2/server.py
echo "systemctl $*" >> "$W/calls"
pidf="$W/server.pid"
case "$1" in
  restart)
    [ -f "$pidf" ] && { kill "$(cat "$pidf")" 2>/dev/null; while kill -0 "$(cat "$pidf")" 2>/dev/null; do sleep 0.1; done; }
    (cd "$RT_REPO/launch-timer/Phase2" && exec python3 server.py > /dev/null 2>&1) &
    echo $! > "$pidf" ;;
  is-active) [ -f "$pidf" ] && kill -0 "$(cat "$pidf")" 2>/dev/null ;;
  show) cat "$pidf" 2>/dev/null ;;
esac
exit 0
EOF
cat > "$T/bin/crontab" <<'EOF'
#!/bin/bash
case "$1" in -l) cat "$W/crontab" 2>/dev/null ;; -) cat > "$W/crontab" ;; *) cat "$1" > "$W/crontab" ;; esac
EOF
cat > "$T/bin/pgrep" <<'EOF'
#!/bin/bash
case "$*" in *start.sh*) [ -f "$W/screen" ] ;; *) exit 1 ;; esac
EOF
cat > "$T/bin/pkill" <<'EOF'
#!/bin/bash
echo "pkill $*" >> "$W/calls"; exit 0
EOF
cat > "$T/bin/flock" <<'EOF'
#!/bin/bash
[ ! -f "$W/locked" ]
EOF
for c in nmcli iw raspi-config rfkill visudo; do printf '#!/bin/bash\nexit 0\n' > "$T/bin/$c"; done
chmod +x "$T/bin/"*

# A fake app server. MODE: good | crash (exits at start) | baddata (/api/data fails)
#                          | nohealth (an older version: no /api/health)
fake_server() {
    cat <<EOF
import http.server, json, os, subprocess, sys, time
MODE = "$1"
if MODE == "crash":
    sys.exit(1)
V = subprocess.check_output(['git', 'rev-parse', '--short', 'HEAD'], text=True,
                            cwd=os.path.dirname(os.path.abspath(__file__))).strip()
seen = [0]
class H(http.server.BaseHTTPRequestHandler):
    def send(self, code, body, ctype='application/json'):
        b = body.encode(); self.send_response(code); self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        p = self.path
        if p.startswith('/api/data?_wd='):   # like server.py: only _wd=page is the screen's page
            if p.startswith('/api/data?_wd=page'):
                seen[0] = time.time()
            return self.send(200, '{"ok": true}')
        if p == '/api/version':
            return self.send(200, json.dumps({'version': V}))
        if p == '/api/health' and MODE != 'nohealth':
            return self.send(200, json.dumps({'version': V, 'page_age': int(time.time() - seen[0]) if seen[0] else None}))
        if p == '/api/data':
            return self.send(500, '{"error": "boom"}') if MODE == 'baddata' else self.send(200, '{"launches": []}')
        if p == '/':
            return self.send(200, 'ok', 'text/html')
        self.send(404, '<h1>Not Found</h1>', 'text/html')
    def do_POST(self):
        self.send(200, '{"ok": true}')
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(os.environ['RT_PORT'])), H).serve_forever()
EOF
}

# ── sandbox helpers ───────────────────────────────────────────────────────────
new_unit() {  # fresh sandbox with v1 (good) installed and running
    W="$T/u$RANDOM$RANDOM"; mkdir -p "$W/home/Desktop"; : > "$W/calls"
    export W RT_HOME="$W/home" RT_REPO="$W/home/Desktop/LaunchTracker2D" RT_PORT=$((20000 + RANDOM % 9000))
    export RT_HEALTH_WAIT=6 RT_HEALTH_STEP=1 RT_TMP="$W/tmp"; mkdir -p "$W/tmp"
    git init -q --bare "$W/origin.git"
    git clone -q "$W/origin.git" "$W/work" 2>/dev/null
    git -C "$W/work" checkout -q -b Phase4
    V1=$(commit_version good)
    git clone -q -b Phase4 "$W/origin.git" "$RT_REPO" 2>/dev/null
    echo '{"brightness": 7}' > "$RT_REPO/launch-timer/Phase2/settings.json"   # the user's own settings (untracked)
    PATH="$T/bin:$PATH" systemctl restart rangetrack-server
    wait_up
    check "sandbox: v1 running before the update" "$(serving)" "${V1:0:7}"
}
commit_version() {  # <server mode> [update.sh to ship] [app.js marker]  -> prints the new commit id
    local d="$W/work/launch-timer/Phase2"
    mkdir -p "$d/static/js"
    fake_server "$1" > "$d/server.py"
    cp "${2:-$UPDATER}" "$d/update.sh"
    printf '#!/bin/bash\n' > "$d/start.sh"
    echo "// app ${3:-fine} $RANDOM" > "$d/static/js/app.js"
    printf 'settings.json\n' > "$W/work/.gitignore"
    git -C "$W/work" add -A
    git -C "$W/work" -c user.email=t@t -c user.name=t commit -q -m "version $1 $RANDOM"
    git -C "$W/work" push -q origin Phase4 2>/dev/null
    git -C "$W/work" rev-parse HEAD
}
wait_up() { for _ in $(seq 1 50); do curl -s -o /dev/null -m 1 "http://localhost:$RT_PORT/" && return; sleep 0.1; done; }
run() { PATH="$T/bin:$PATH" bash "$RT_REPO/launch-timer/Phase2/update.sh" > "$W/out" 2>&1; echo $? > "$W/rc"; }
head_is() { git -C "$RT_REPO" rev-parse HEAD; }
serving() { curl -s -m 2 "http://localhost:$RT_PORT/api/version" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])' 2>/dev/null; }
status() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"])' "$RT_HOME/.rangetrack_update_status" 2>/dev/null; }
start_page() {  # a fake screen: the page asks /api/data?_wd=page every second unless app.js is broken
    touch "$W/screen"
    ( while [ -f "$W/screen" ]; do
        grep -q BROKEN "$RT_REPO/launch-timer/Phase2/static/js/app.js" 2>/dev/null \
            || curl -s -o /dev/null -m 1 "http://localhost:$RT_PORT/api/data?_wd=page"
        sleep 1
      done ) &
}
stop_page() { rm -f "$W/screen"; }
end_unit() { stop_page; [ -f "$W/server.pid" ] && kill "$(cat "$W/server.pid")" 2>/dev/null; }

# ── cases ─────────────────────────────────────────────────────────────────────
echo "1. good update -> installed, confirmed, nothing pending"
new_unit; V2=$(commit_version good); run
check "exit 0" "$(cat "$W/rc")" "0"
check "on the new version" "$(head_is)" "$V2"
check "server runs it" "$(serving)" "${V2:0:7}"
check "status ok" "$(status)" "ok"
check "nothing pending" "$(ls "$RT_HOME/.rangetrack_update_pending" 2>/dev/null)" ""
check "history logged" "$(grep -c "$V2" "$RT_HOME/.rangetrack_updates.json")" "1"
check "settings kept" "$(cat "$RT_REPO/launch-timer/Phase2/settings.json")" '{"brightness": 7}'

echo "2. new version crashes -> rolled back, marked bad"
V3=$(commit_version crash); run
check "exit 0" "$(cat "$W/rc")" "0"
check "back on the good version" "$(head_is)" "$V2"
check "server runs the good version" "$(serving)" "${V2:0:7}"
check "status rolled_back" "$(status)" "rolled_back"
check "bad version listed" "$(grep -cx "$V3" "$RT_HOME/.rangetrack_bad_versions")" "1"
check "says why" "$(grep -c 'Health check FAILED: the server never answered' "$W/out")" "1"
check "settings kept" "$(cat "$RT_REPO/launch-timer/Phase2/settings.json")" '{"brightness": 7}'

echo "3. same bad version still on GitHub -> skipped, server left alone"
PID_BEFORE=$(cat "$W/server.pid"); run
check "skipped" "$(grep -c "Skipping ${V3:0:7}" "$W/out")" "1"
check "still on the good version" "$(head_is)" "$V2"
check "server not restarted" "$(cat "$W/server.pid")" "$PID_BEFORE"

echo "4. a newer fixed version after the bad one -> installed"
V4=$(commit_version good); run
check "on the fixed version" "$(head_is)" "$V4"
check "status ok" "$(status)" "ok"
end_unit

echo "5. new version breaks /api/data -> rolled back"
new_unit; V2=$(commit_version baddata); run
check "back on v1" "$(head_is)" "$V1"
check "says why" "$(grep -c 'Health check FAILED: /api/data is broken' "$W/out")" "1"
check "status rolled_back" "$(status)" "rolled_back"
end_unit

echo "6. unit with a screen: page never loads on the new version -> rolled back; a working page passes"
new_unit; start_page; sleep 1.5
V2=$(commit_version good "" BROKEN)
( for _ in $(seq 1 40); do curl -s -o /dev/null -m 1 "http://localhost:$RT_PORT/api/data?_wd=1"; sleep 0.5; done ) &   # a monitor checking the server
run
check "back on v1 (a monitor's check doesn't count as the page)" "$(head_is)" "$V1"
check "says why" "$(grep -c 'Health check FAILED: the screen page never checked in' "$W/out")" "1"
V3=$(commit_version good); run
check "working page -> installed" "$(head_is)" "$V3"
check "status ok" "$(status)" "ok"
end_unit

echo "7. new update.sh has a syntax error -> rolled back (so updates can't break themselves)"
new_unit; printf 'if true; then\n  echo broken\n' > "$W/bad_update.sh"
V2=$(commit_version good "$W/bad_update.sh"); run
check "back on v1" "$(head_is)" "$V1"
check "says why" "$(grep -c 'update.sh has a syntax error' "$W/out")" "1"
check "v1's update.sh restored" "$(bash -n "$RT_REPO/launch-timer/Phase2/update.sh" && echo valid)" "valid"
end_unit

echo "8. a run cut off before its health check -> the next run finishes the check"
new_unit; V2=$(commit_version crash)
git -C "$RT_REPO" fetch -q origin Phase4; git -C "$RT_REPO" reset -q --hard "$V2"   # installed, then power cut
echo "$V1 $V2" > "$RT_HOME/.rangetrack_update_pending"
PATH="$T/bin:$PATH" systemctl restart rangetrack-server; run
check "bad unconfirmed version rolled back" "$(head_is)" "$V1"
check "bad version listed" "$(grep -cx "$V2" "$RT_HOME/.rangetrack_bad_versions")" "1"
check "pending cleared" "$(ls "$RT_HOME/.rangetrack_update_pending" 2>/dev/null)" ""
V3=$(commit_version good)
git -C "$RT_REPO" fetch -q origin Phase4; git -C "$RT_REPO" reset -q --hard "$V3"
echo "$V1 $V3" > "$RT_HOME/.rangetrack_update_pending"
PATH="$T/bin:$PATH" systemctl restart rangetrack-server; wait_up; run
check "good unconfirmed version kept" "$(head_is)" "$V3"
check "confirmed" "$(grep -c "was never confirmed" "$W/out")" "1"
check "status ok" "$(status)" "ok"
end_unit

echo "9. another run holds the lock -> skips without touching anything"
new_unit; V2=$(commit_version good); touch "$W/locked"; run
check "exit 0" "$(cat "$W/rc")" "0"
check "skipped" "$(grep -c 'Already running' "$W/out")" "1"
check "not updated" "$(head_is)" "$V1"
rm -f "$W/locked"; end_unit

echo "10. rolling back to an older version without /api/health still counts as healthy"
new_unit; V2=$(commit_version nohealth)
git -C "$RT_REPO" fetch -q origin Phase4; git -C "$RT_REPO" reset -q --hard "$V2"
PATH="$T/bin:$PATH" systemctl restart rangetrack-server; wait_up
V3=$(commit_version crash); run
check "back on the older version" "$(head_is)" "$V2"
check "status rolled_back (not unhealthy)" "$(status)" "rolled_back"
end_unit

echo "11. power cut left a code file empty on an up-to-date unit -> put back, app restarted"
new_unit; : > "$RT_REPO/launch-timer/Phase2/static/js/app.js"; PID_BEFORE=$(cat "$W/server.pid"); run
check "exit 0" "$(cat "$W/rc")" "0"
check "says so" "$(grep -c 'Code files differ from the installed version' "$W/out")" "1"
check "file restored" "$(grep -c '// app' "$RT_REPO/launch-timer/Phase2/static/js/app.js")" "1"
check "app restarted" "$([ "$(cat "$W/server.pid")" != "$PID_BEFORE" ] && echo yes)" "yes"
check "status repaired" "$(status)" "repaired"
check "settings kept" "$(cat "$RT_REPO/launch-timer/Phase2/settings.json")" '{"brightness": 7}'
PID_BEFORE=$(cat "$W/server.pid"); run
check "next run: nothing to repair, app left alone" "$(grep -c 'differ' "$W/out")/$([ "$(cat "$W/server.pid")" = "$PID_BEFORE" ] && echo same)" "0/same"
end_unit

echo "12. the execute bit units add isn't counted as damage"
new_unit; chmod +x "$RT_REPO/launch-timer/Phase2/update.sh" "$RT_REPO/launch-timer/Phase2/start.sh"; run
check "no repair" "$(grep -c 'differ' "$W/out")" "0"
end_unit

echo "13. git's index damaged -> rebuilt, and the update still installs"
new_unit; V2=$(commit_version good); head -c 100 /dev/urandom > "$RT_REPO/.git/index"; run
check "says so" "$(grep -c "index is damaged" "$W/out")" "1"
check "updated" "$(head_is)" "$V2"
check "server runs it" "$(serving)" "${V2:0:7}"
end_unit

echo "14. lock file left by a cut mid-write -> removed, the update installs"
new_unit; V2=$(commit_version good); touch "$RT_REPO/.git/index.lock"; touch -t 202001010000 "$RT_REPO/.git/index.lock"; run
check "says so" "$(grep -c 'Removing git lock files' "$W/out")" "1"
check "updated" "$(head_is)" "$V2"
end_unit

echo "15. git's stored code damaged -> fresh copy downloaded, settings kept, app runs it"
new_unit; echo '{"brightness": 9}' > "$RT_REPO/launch-timer/Phase2/settings.json.bak"
rm -rf "$RT_REPO/.git/objects/pack" "$RT_REPO/.git/objects/"??; run
check "exit 0" "$(cat "$W/rc")" "0"
check "says so" "$(grep -c 'downloading a fresh copy' "$W/out")" "1"
check "git works again" "$(git -C "$RT_REPO" rev-parse HEAD)" "$V1"
check "settings kept" "$(cat "$RT_REPO/launch-timer/Phase2/settings.json")" '{"brightness": 7}'
check "settings backup kept" "$(cat "$RT_REPO/launch-timer/Phase2/settings.json.bak")" '{"brightness": 9}'
check "server runs it" "$(serving)" "${V1:0:7}"
check "no leftovers" "$(ls -d "$RT_REPO".* 2>/dev/null)" ""
check "status repaired" "$(status)" "repaired"
end_unit

echo "16. damaged git and no internet -> nothing deleted, tries again next run"
new_unit; rm -rf "$RT_REPO/.git/objects/pack" "$RT_REPO/.git/objects/"??
mv "$W/origin.git" "$W/origin.off"; run
check "says why" "$(grep -c "couldn't download a fresh copy" "$W/out")" "1"
check "code folder still there" "$([ -s "$RT_REPO/launch-timer/Phase2/server.py" ] && echo yes)" "yes"
check "server still running" "$(serving)" "${V1:0:7}"
mv "$W/origin.off" "$W/origin.git"; run
check "next run with internet: repaired" "$(git -C "$RT_REPO" rev-parse HEAD)" "$V1"
end_unit

echo "17. start-up check: added to crontab once, only next to the hourly update"
new_unit; printf '0 * * * * bash %s/launch-timer/Phase2/update.sh >> %s/update.log 2>&1\n' "$RT_REPO" "$RT_HOME" > "$W/crontab"; run
check "added" "$(grep -c '^@reboot.*update.sh' "$W/crontab")" "1"
check "hourly line kept" "$(grep -c '^0 \* \* \* \*' "$W/crontab")" "1"
run
check "not added twice" "$(grep -c '^@reboot' "$W/crontab")" "1"
check "quiet when present" "$(grep -c 'start-up code check' "$W/out")" "0"
: > "$W/crontab"; run
check "no crontab update line -> crontab left alone" "$(cat "$W/crontab")" ""
end_unit

echo "18. the start-up line repairs an empty update.sh before running it"
new_unit; printf '0 * * * * bash %s/launch-timer/Phase2/update.sh\n' "$RT_REPO" > "$W/crontab"; run
BOOT=$(grep '^@reboot' "$W/crontab" | sed 's/^@reboot sleep 60; //')
: > "$RT_REPO/launch-timer/Phase2/update.sh"; : > "$RT_REPO/launch-timer/Phase2/server.py"
PATH="$T/bin:$PATH" sh -c "$BOOT"
check "update.sh back" "$(bash -n "$RT_REPO/launch-timer/Phase2/update.sh" && [ -s "$RT_REPO/launch-timer/Phase2/update.sh" ] && echo valid)" "valid"
check "and it then repaired server.py" "$([ -s "$RT_REPO/launch-timer/Phase2/server.py" ] && echo yes)" "yes"
check "server runs" "$(serving)" "${V1:0:7}"
end_unit

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
