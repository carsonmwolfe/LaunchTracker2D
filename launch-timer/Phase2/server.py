#!/usr/bin/env python3
"""
LaunchTracker2D — Backend Server
Single data source: Launch Library 2 (LL2)
Weather:           MET Norway, through the relay (credit: Settings > Credits)

One background thread refreshes all data every 5 minutes.
All pages read from /api/data — single source of truth.
"""

import threading
import time
import requests
import json
import re
import hashlib
import subprocess
from datetime import datetime, timezone, timedelta
from flask import Flask, jsonify, send_from_directory, request, redirect
import os
import sys
import logging
import signal
import atexit

def _log_exit(sig=None, frame=None):  # noqa: ARG001
    label = f'signal {sig}' if sig else 'normal exit'
    try:
        with open('/home/pi/server.log', 'a') as f:
            f.write(f'[{datetime.now().strftime("%H:%M:%S")}] Server process exiting ({label})\n')
    except Exception:
        pass
    if sig:
        sys.exit(0)

atexit.register(_log_exit)
for _s in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(_s, _log_exit)

if getattr(sys, 'frozen', False):
    BASE_DIR = os.path.dirname(sys.executable)
else:
    BASE_DIR = os.path.dirname(os.path.abspath(__file__))

app = Flask(__name__, static_folder=os.path.join(BASE_DIR, 'static'))
logging.getLogger('werkzeug').setLevel(logging.ERROR)

@app.after_request
def _cors(response):
    response.headers['Access-Control-Allow-Origin']  = '*'
    response.headers['Access-Control-Allow-Methods'] = 'GET, POST, OPTIONS'
    response.headers['Access-Control-Allow-Headers'] = 'Content-Type'
    response.headers['Access-Control-Allow-Private-Network'] = 'true'
    if request.path.startswith('/api/'):
        # Live data: don't let the browser save a copy. Chromium was writing every
        # ~4 MB /api/data answer into its disk cache on the SD card (~1 GB/day).
        response.headers.setdefault('Cache-Control', 'no-store')
    return response

_STARTED   = time.time()
_page_seen = 0.0   # last time the screen's page checked in (see /api/health)

@app.before_request
def _watchdog_check():
    # The page asks /api/data?_wd=1 every 10 s only to see if the server is up. The full
    # answer is ~4 MB (year_launches) and costs ~0.7 s of CPU on a Pi 3B+, so answer small.
    # The screen's own page sends _wd=page, which proves it loaded and its code runs.
    # Other checkers (the watchdog, scripts) send _wd=1 so they don't count as the page.
    global _page_seen
    if request.path == '/api/data' and request.args.get('_wd'):
        if request.args.get('_wd') == 'page':
            _page_seen = time.time()
        return jsonify({'ok': True})

SETTINGS_FILE = os.path.join(BASE_DIR, 'settings.json')
SETTINGS_BACKUP = SETTINGS_FILE + '.bak'   # second copy, in case the card loses the first
LL2_BASE      = 'https://ll.thespacedevs.com/2.3.0'
LL2_TIMEOUT   = 15
RELAY_URL     = os.environ.get('RANGETRACK_RELAY', 'http://45.55.245.193')  # DO relay — Pi fetches from here instead of LL2 directly
_wake_until   = 0  # Unix timestamp set by /api/wake — holds brightness after tap-to-wake

# ── Email alerts ──────────────────────────────────────────────────────────────
ALERT_TO      = 'carzspam001@gmail.com'
ALERT_MIN_GAP = 7200      # minimum seconds between alerts (2 hours)
_alert_state  = {'last_sent': 0, 'fail_count': 0}
try:
    _ecfg      = json.load(open(os.path.join(BASE_DIR, 'email_config.json')))
    ALERT_FROM = _ecfg.get('from', '')
    ALERT_PASS = _ecfg.get('pass', '')
except Exception:
    ALERT_FROM = ''
    ALERT_PASS = ''

def _send_alert(subject, body):
    """Send an email alert; rate-limited to once per ALERT_MIN_GAP seconds."""
    if not ALERT_FROM or not ALERT_PASS:
        return  # not configured
    now = time.time()
    if now - _alert_state['last_sent'] < ALERT_MIN_GAP:
        return
    try:
        import smtplib
        from email.mime.text import MIMEText
        msg = MIMEText(body)
        msg['Subject'] = f'[LaunchTracker] {subject}'
        msg['From']    = ALERT_FROM
        msg['To']      = ALERT_TO
        with smtplib.SMTP_SSL('smtp.gmail.com', 465, timeout=10) as s:
            s.login(ALERT_FROM, ALERT_PASS)
            s.sendmail(ALERT_FROM, [ALERT_TO], msg.as_string())
        _alert_state['last_sent'] = now
        print(f'[{_ts()}] Alert sent: {subject}')
    except Exception as e:
        print(f'[{_ts()}] Alert failed: {e}')


# ── Settings ──────────────────────────────────────────────────────────────────

_SCREEN_MODE_MAP = {
    'auto':      {'auto_dim': True,  'display_mode': 'auto'},
    'always_on': {'auto_dim': False, 'display_mode': 'bright'},
    'sleep':     {'auto_dim': True,  'display_mode': 'night'},
}

def _read_settings_file():
    """The saved settings: the main file, or if a power cut or the card left it empty or
    damaged, the backup copy (which then repairs the main file). None if neither reads."""
    for path in (SETTINGS_FILE, SETTINGS_BACKUP):
        try:
            with open(path) as f:
                s = json.load(f)
        except Exception:
            continue
        if not isinstance(s, dict):
            continue
        if path == SETTINGS_BACKUP:
            print(f'[{_ts()}] settings.json was missing, empty or damaged: using the backup copy')
            try:
                _write_atomic(SETTINGS_FILE, json.dumps(s))
            except Exception:
                pass
        return s
    return None

def _load_settings():
    try:
        s = _read_settings_file()
        if s is None:
            raise ValueError('no readable settings file')
        # Derive screen_mode from legacy fields if not present
        if 'screen_mode' not in s:
            dm = s.get('display_mode', 'auto')
            ad = s.get('auto_dim', True)
            if dm == 'night':   s['screen_mode'] = 'sleep'
            elif not ad:        s['screen_mode'] = 'always_on'
            else:               s['screen_mode'] = 'auto'
        return s
    except Exception:
        return {'brightness': 40, 'temp_unit': 'f', 'site': 'cape', 'time_format': 'local',
                'unit_id': '', 'auto_dim': True, 'display_mode': 'auto', 'screen_mode': 'auto'}

def _save_settings(data):
    """Both copies are written with temp file + rename: a power cut mid-save leaves the
    old settings or the new ones, never an empty or half-written file."""
    try:
        text = json.dumps(data)
        _write_atomic(SETTINGS_FILE, text)
        _write_atomic(SETTINGS_BACKUP, text)
        return True
    except Exception:
        return False

def _ts():
    return datetime.now().strftime('%H:%M:%S')


# ── Location ──────────────────────────────────────────────────────────────────

SITE_COORDS = {
    'cape':       (28.3922, -80.6077),
    'vandenberg': (34.6321, -120.6110),
    'all':        (28.3922, -80.6077),
}
_location_cache = None

def _get_location():
    # Use next launch's pad coordinates if available — weather should match the mission site
    launches = _data_cache.get('launches', [])
    if launches:
        try:
            lat = float(launches[0].get('pad_lat') or '')
            lon = float(launches[0].get('pad_lon') or '')
            if -90 <= lat <= 90 and -180 <= lon <= 180:
                return (lat, lon)
        except (ValueError, TypeError):
            pass
    # Fall back to static site setting
    global _location_cache
    if _location_cache:
        return _location_cache
    site   = _load_settings().get('site', 'cape')
    coords = SITE_COORDS.get(site, SITE_COORDS['cape'])
    _location_cache = coords
    print(f'[{_ts()}] Location: {site} → {coords[0]}, {coords[1]}')
    return coords


# ── Weather ───────────────────────────────────────────────────────────────────

_WIND_DIRS = ['N','NNE','NE','ENE','E','ESE','SE','SSE',
              'S','SSW','SW','WSW','W','WNW','NW','NNW']

_WMO_LABELS = {
    0:'Clear sky', 1:'Mainly clear', 2:'Partly cloudy', 3:'Overcast',
    45:'Foggy', 48:'Icy fog',
    51:'Light drizzle', 53:'Drizzle', 55:'Heavy drizzle',
    61:'Light rain', 63:'Rain', 65:'Heavy rain',
    80:'Light showers', 81:'Showers', 82:'Heavy showers',
    95:'Thunderstorm', 96:'Thunderstorm w/ hail', 99:'Thunderstorm w/ heavy hail',
}
_WMO_CONDITION = {
    0:'clear', 1:'clear', 2:'cloudy', 3:'cloudy',
    45:'fog', 48:'fog',
    51:'light_rain', 53:'light_rain', 55:'light_rain', 61:'light_rain',
    63:'rain', 65:'rain', 80:'rain', 81:'rain', 82:'rain',
    95:'thunderstorm', 96:'thunderstorm', 99:'thunderstorm',
}

try:
    VERSION = subprocess.check_output(
        ['git', '-C', BASE_DIR, 'rev-parse', '--short', 'HEAD'],
        text=True, stderr=subprocess.DEVNULL).strip()
except Exception:
    VERSION = 'v2.0.0'

try:
    BRANCH = subprocess.check_output(
        ['git', '-C', BASE_DIR, 'rev-parse', '--abbrev-ref', 'HEAD'],
        text=True, stderr=subprocess.DEVNULL).strip()
except Exception:
    BRANCH = 'unknown'

_weather_cache = {'data': None, 'fetched': 0}
WEATHER_TTL = 900  # 15 min

def _fetch_weather():
    """Current weather for THIS unit's site — not the launch pad.
    Uses the site setting (cape/vandenberg) so a Cape unit always shows Cape
    weather, regardless of where the next launch happens to be. Pad conditions
    belong in the liftoff forecast instead.
    Comes from MET Norway through the relay (one cached source for every unit,
    as MET's terms ask). Returns None on failure so the last good reading stays up."""
    site = _load_settings().get('site', 'cape')
    lat, lon = SITE_COORDS.get(site, SITE_COORDS['cape'])
    try:
        r = requests.get(f'{RELAY_URL}/api/weather/site', params={'lat': lat, 'lon': lon}, timeout=10)
        r.raise_for_status()
        result = r.json()
        if 'temp_f' not in result:
            raise ValueError(result.get('error', 'bad response'))
        print(f'[{_ts()}] Weather: {result["label"]}, {result["temp_f"]}°F, '
              f'{result["wind_speed"]} mph {result["wind_dir"]}, '
              f'{result["cloud_cover"]}% cloud')
        return result
    except Exception as e:
        print(f'[{_ts()}] Weather error: {e}')
        return None

_WEATHER_DEFAULT = {
    'condition': 'clear', 'label': 'Loading...', 'temp_f': 0, 'temp_c': 0,
    'humidity': 0, 'wind_speed': 0, 'wind_dir': '—', 'precip': 0, 'cloud_cover': 0,
}

LIFTOFF_WX_TTL = 1800  # 30 min

def _fetch_liftoff_weather():
    """Forecast for the T-0 hour of the next launch, at its pad (MET Norway via the relay)."""
    launches = _data_cache.get('launches', [])
    if not launches:
        return None
    t0 = launches[0].get('t0')
    if not t0:
        return None
    try:
        t0_dt = datetime.fromisoformat(t0.replace('Z', '+00:00'))
        diff_h = (t0_dt - datetime.now(timezone.utc)).total_seconds() / 3600
        if diff_h < 0 or diff_h > 168:  # only forecast up to 7 days out
            return None
    except Exception:
        return None
    lat, lon = _get_location()
    try:
        r = requests.get(f'{RELAY_URL}/api/weather/at',
                         params={'lat': lat, 'lon': lon, 't': t0_dt.strftime('%Y-%m-%dT%H:%M:%SZ')}, timeout=10)
        r.raise_for_status()
        result = r.json()
        if result:
            print(f'[{_ts()}] Liftoff wx @ {result["t0_hour"]}: {result["label"]}, '
                  f'{result["wind_speed"]}mph, {result["cloud_cover"]}% cloud')
        return result or None
    except Exception as e:
        print(f'[{_ts()}] Liftoff weather error: {e}')
        return None

def _get_weather():
    """Returns cached weather — never blocks on a live fetch. Background thread refreshes it."""
    return _weather_cache['data'] or _WEATHER_DEFAULT


# ── LL2 data normalisation ────────────────────────────────────────────────────

def _d(val):
    """Return val if it's a dict, else {}. Guards against API fields that are
    sometimes None, a string, or any other non-dict type."""
    return val if isinstance(val, dict) else {}

def _normalize_launch(r):
    """Convert a raw LL2 launch object into our flat standard format."""
    rocket      = _d(r.get('rocket'))
    config      = _d(rocket.get('configuration'))
    stages      = rocket.get('launcher_stage')
    stages      = stages if isinstance(stages, list) else []
    stage       = _d(stages[0]) if stages else {}
    launcher    = _d(stage.get('launcher'))
    landing     = _d(stage.get('landing'))
    landing_loc = _d(landing.get('location'))

    mission  = _d(r.get('mission'))
    orbit    = _d(mission.get('orbit'))
    m_type   = _d(mission.get('type'))

    pad      = _d(r.get('pad'))
    pad_loc  = _d(pad.get('location'))
    lsp      = _d(r.get('launch_service_provider'))

    programs  = r.get('program')
    programs  = programs if isinstance(programs, list) else []
    program   = programs[0].get('name', '') if programs and isinstance(programs[0], dict) else ''

    patches   = r.get('mission_patches')
    patches   = patches if isinstance(patches, list) else []
    patch_url = patches[0].get('image_url') if patches and isinstance(patches[0], dict) else None

    prev_flight          = stage.get('previous_flight')
    booster_prev_mission = _d(prev_flight).get('name') if prev_flight else None

    t0 = r.get('net') or r.get('window_start') or ''

    return {
        'id':                   str(r.get('id', '')),
        'name':                 r.get('name', 'Unknown Mission'),
        'vehicle':              config.get('name') or '',
        'provider':             lsp.get('name', ''),
        'pad':                  pad.get('name', ''),
        'location':             pad_loc.get('name', ''),
        'pad_lat':              pad.get('latitude', ''),
        'pad_lon':              pad.get('longitude', ''),
        'status':               (r.get('status') or {}).get('name', 'TBD'),
        't0':                   t0,
        'win_open':             r.get('window_start') or t0,
        'win_close':            r.get('window_end') or '',
        'probability':          r.get('probability'),
        'mission_type':         m_type.get('name', ''),
        'mission_desc':         mission.get('description', ''),
        'orbit_abbrev':         orbit.get('abbrev', ''),
        'orbit_name':           orbit.get('name', ''),
        'program':              program,
        'booster_serial':       launcher.get('serial_number') or None,
        'booster_flight':       stage.get('turn_around_flight_count') or None,
        'booster_last_flight':  stage.get('previous_flight_date') or None,
        'booster_prev_mission': booster_prev_mission,
        'recovery_vessel':      landing_loc.get('name') or None,
        'landing_type':         _d(landing.get('type')).get('abbrev') or None,
        'pad_launches':         pad.get('total_launch_count'),
        'last_updated':         r.get('last_updated', ''),
        'patch_url':            patch_url,
    }

_TBD_NAMES = {'unknown', 'tbd', 'to be determined', 'to be confirmed', 'n/a', ''}
_DONE_STATUSES = {'launch successful', 'launch failure', 'partial failure', 'launch in flight', 'in flight'}

def _is_valid(launch):
    """Return False if this launch should be skipped (TBD vehicle, no time, past t0, or already launched)."""
    vehicle = (launch.get('vehicle') or '').strip().lower()
    t0      = (launch.get('t0') or '').strip()
    status  = (launch.get('status') or '').strip().lower()
    if vehicle in _TBD_NAMES:
        return False
    if not t0:
        return False
    if any(s in status for s in _DONE_STATUSES):
        return False
    # Drop launches whose T-0 has passed by more than 10 minutes (API may not have updated status yet)
    try:
        t0_dt = datetime.fromisoformat(t0.replace('Z', '+00:00'))
        if t0_dt < datetime.now(timezone.utc) - timedelta(minutes=10):
            return False
    except Exception:
        pass
    return True


# ── Central data cache ────────────────────────────────────────────────────────

CACHE_FILE      = os.path.join(BASE_DIR, 'data_cache.json')
YEAR_CACHE_FILE = os.path.join(BASE_DIR, 'data_cache_year.json')  # year_launches only
T0_HIST_FILE    = os.path.join(os.path.expanduser('~'), '.rangetrack_t0_history.json')
T0_HIST_SEED    = os.path.join(BASE_DIR, 't0_history_seed.json')
_cache_lock   = threading.Lock()   # guards all _data_cache mutations
_weather_lock = threading.Lock()   # guards _weather_cache reads/writes

def _load_t0_history():
    hist = {}
    # Merge seed file first so Pis pick up known slips without having observed them
    try:
        with open(T0_HIST_SEED) as f:
            hist.update(json.load(f))
    except Exception:
        pass
    # Local history overwrites seed — local observations take precedence
    try:
        with open(T0_HIST_FILE) as f:
            hist.update(json.load(f))
    except Exception:
        pass
    return hist

def _save_t0_history(hist):
    try:
        _write_atomic(T0_HIST_FILE, json.dumps(hist))
    except Exception:
        pass

def _apply_t0_history(launches):
    """For each launch, record its first-seen T0. If T0 has slipped, attach original_t0."""
    hist = _load_t0_history()
    changed = False
    for l in launches:
        lid = str(l.get('id', ''))
        t0  = l.get('t0')
        if not lid or not t0:
            continue
        if lid not in hist:
            hist[lid] = t0
            changed = True
        else:
            orig = hist[lid]
            if orig != t0:
                l['original_t0'] = orig
    # Prune IDs older than 30 days to keep file small
    cutoff = (datetime.now(timezone.utc) - timedelta(days=30)).isoformat()
    hist = {k: v for k, v in hist.items() if v >= cutoff}
    if changed:
        _save_t0_history(hist)
    return launches

_data_cache = {
    'launches':         [],   # normalized + filtered upcoming launches
    'year_launches':    [],   # raw LL2 results (for leaderboard)
    'events':           [],   # raw LL2 events
    'liftoff_wx':       None, # hourly forecast for T-0 hour
    'liftoff_wx_at':    0,    # timestamp of last liftoff weather fetch
    'fetched_at':       0,    # timestamp of last upcoming-launch fetch
    'hourly_fetched':   0,    # timestamp of last year/events fetch
}

def _slim_year(launches):
    """Keep only what the year count and leaderboard read: time and provider name.
    Raw LL2 entries are ~10 KB each (~4.5 MB on disk, ~11 MB of server memory, and
    sent to the browser in every /api/data answer); slimmed they're ~0.2 MB."""
    out = []
    for l in launches or []:
        if not isinstance(l, dict):
            continue
        lsp = l.get('launch_service_provider')
        out.append({
            'id':           l.get('id'),
            'name':         l.get('name'),
            'net':          l.get('net'),
            'window_start': l.get('window_start'),
            'launch_service_provider': {'name': lsp.get('name') if isinstance(lsp, dict) else None},
        })
    return out

def _load_cache():
    """Load persisted cache from disk on startup so data is available immediately.
    year_launches has its own file; older installs kept it in CACHE_FILE, which is
    still read so an update doesn't lose it (the next save moves it)."""
    try:
        with open(CACHE_FILE) as f:
            saved = json.load(f)
        all_launches = saved.get('launches', [])
        valid = [l for l in all_launches if _is_valid(l)]
        _data_cache['launches']       = valid
        _data_cache['year_launches']  = _slim_year(saved.get('year_launches', []))
        _data_cache['events']         = saved.get('events', [])
        _data_cache['fetched_at']     = saved.get('fetched_at', 0)
        _data_cache['hourly_fetched'] = saved.get('hourly_fetched', 0)
        skipped = len(all_launches) - len(valid)
        age = int(time.time() - _data_cache['fetched_at'])
        print(f'[{_ts()}] Loaded cache from disk — {len(valid)} launches, {age}s old'
              + (f', {skipped} stale filtered' if skipped else ''))
    except FileNotFoundError:
        print(f'[{_ts()}] No cache file yet — will fetch fresh data')
    except Exception as e:
        print(f'[{_ts()}] Cache load error: {e}')
    try:
        with open(YEAR_CACHE_FILE) as f:
            text = f.read()
        loaded = json.loads(text)
        if isinstance(loaded, list):
            year = _slim_year(loaded)
            _data_cache['year_launches'] = year
            if json.dumps(year) == text:
                # Already on disk as-is: don't rewrite it until the content changes
                _saved_cache['year_obj']  = year
                _saved_cache['year_hash'] = hashlib.sha1(text.encode()).hexdigest()
    except FileNotFoundError:
        pass
    except Exception as e:
        print(f'[{_ts()}] Year cache load error: {e}')

# What _save_cache last wrote, so unchanged data isn't rewritten every refresh
_saved_cache = {'year_obj': None, 'year_hash': None, 'main_key': None, 'main_at': 0}
MAIN_CACHE_MAX_AGE = 1800   # rewrite the small file at least this often (keeps fetched_at close)

_write_lock = threading.Lock()   # one temp file per path: two threads mustn't share it

def _write_atomic(path, text):
    """Temp file + fsync + rename: a power cut leaves the old file or the new one, never half."""
    tmp = path + '.tmp'
    with _write_lock:
        with open(tmp, 'w') as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)

def _save_cache():
    """Persist the cache so reboots don't lose data. Runs after every refresh (every 5 min,
    every minute near a launch), so each file is rewritten only when its contents changed.
    Rewriting the old ~4.6 MB file every refresh cost the SD card ~1.4 GB of writes a day."""
    try:
        with _cache_lock:
            year = _data_cache['year_launches']
            main = {
                'launches':       _data_cache['launches'],
                'events':         _data_cache['events'],
                'fetched_at':     _data_cache['fetched_at'],
                'hourly_fetched': _data_cache['hourly_fetched'],
            }
        # The hourly fetch swaps in a new list; the same list object means nothing new.
        if year is not _saved_cache['year_obj']:
            text = json.dumps(year)
            h = hashlib.sha1(text.encode()).hexdigest()
            if h != _saved_cache['year_hash']:
                _write_atomic(YEAR_CACHE_FILE, text)
                _saved_cache['year_hash'] = h
            _saved_cache['year_obj'] = year
        key = json.dumps([main['launches'], main['events']], sort_keys=True)
        now = time.time()
        if key != _saved_cache['main_key'] or now - _saved_cache['main_at'] >= MAIN_CACHE_MAX_AGE:
            _write_atomic(CACHE_FILE, json.dumps(main))
            _saved_cache['main_key'] = key
            _saved_cache['main_at']  = now
    except Exception as e:
        print(f'[{_ts()}] Cache save error: {e}')

_load_cache()

def _fetch_upcoming():
    """Fetch upcoming launches — tries DO relay first, falls back to LL2 directly."""
    try:
        relay_url = f'{RELAY_URL}/api/launches'
        r = requests.get(relay_url, timeout=8)
        if r.status_code == 200:
            results = r.json()
            if isinstance(results, list) and len(results) > 0:
                launches = []
                skipped  = 0
                for item in results:
                    norm = _normalize_launch(item)
                    if not _is_valid(norm):
                        skipped += 1
                        continue
                    launches.append(norm)
                    if len(launches) >= 5:
                        break
                print(f'[{_ts()}] Relay: {len(launches)} launches (fallback=off)')
                return launches
    except Exception as e:
        print(f'[{_ts()}] Relay unavailable ({e}) — falling back to LL2')
    try:
        url = f'{LL2_BASE}/launches/upcoming/?limit=10&ordering=net&format=json&hide_recent_previous=true'
        r   = requests.get(url, timeout=LL2_TIMEOUT)
        if r.status_code == 429:
            print(f'[{_ts()}] LL2 rate limited — keeping cached launches')
            return None
        r.raise_for_status()
        payload = r.json()
        if not isinstance(payload, dict):
            msg = str(payload)[:200]
            print(f'[{_ts()}] LL2 unexpected response: {msg}')
            _send_alert('API format changed', f'LL2 returned unexpected type: {msg}')
            return None
        results  = payload.get('results', [])
        if not isinstance(results, list):
            msg = str(results)[:200]
            print(f'[{_ts()}] LL2 results not a list: {msg}')
            _send_alert('API format changed', f'LL2 "results" field is not a list: {msg}')
            return None
        launches = []
        skipped  = 0
        for item in results:
            norm = _normalize_launch(item)
            if not _is_valid(norm):
                skipped += 1
                print(f'[{_ts()}]   skip: {norm["name"]} '
                      f'(vehicle="{norm["vehicle"]}", t0="{norm["t0"]}")')
                continue
            launches.append(norm)
            if len(launches) >= 5:
                break
        print(f'[{_ts()}] Upcoming launches: {len(launches)} valid'
              + (f', {skipped} skipped (TBD)' if skipped else ''))
        for i, l in enumerate(launches):
            marker = '>>>' if i == 0 else '   '
            print(f'  {marker} [{i+1}] {l["name"]} | {l["vehicle"]} '
                  f'| {l["status"]} | T0: {l["t0"] or "TBD"}')
        return launches
    except Exception as e:
        print(f'[{_ts()}] Error fetching upcoming launches: {e}')
        return None

def _fetch_ll2(url, label):
    """Generic LL2 GET — returns results list or None on error/rate-limit."""
    try:
        r = requests.get(url, timeout=LL2_TIMEOUT)
        if r.status_code == 429:
            print(f'[{_ts()}] LL2 rate limited ({label})')
            return None
        r.raise_for_status()
        payload = r.json()
        results = payload.get('results', []) if isinstance(payload, dict) else []
        print(f'[{_ts()}] {label}: {len(results)}')
        return results
    except Exception as e:
        print(f'[{_ts()}] Error fetching {label}: {e}')
        return None

def _this_year(launches):
    """Only the launches dated this year (UTC). After New Year the saved list still
    holds last year's launches; they mustn't count as this year's, and the new year's
    shorter list must be able to replace them."""
    year = str(datetime.now(timezone.utc).year)
    return [l for l in launches if (l.get('window_start') or l.get('net') or '')[:4] == year]

def _fetch_year_launches():
    """Fetch year launches — relay first, LL2 direct fallback."""
    try:
        r = requests.get(f'{RELAY_URL}/api/launches/year', timeout=10)
        if r.status_code == 200:
            results = r.json()
            if isinstance(results, list) and results:
                print(f'[{_ts()}] Year launches (relay): {len(results)}')
                return results
    except Exception as e:
        print(f'[{_ts()}] Relay year launches unavailable ({e}) — falling back to LL2')
    # Direct LL2 fallback with pagination
    year_str = datetime.now().strftime('%Y-01-01')
    base = f'{LL2_BASE}/launches/?window_start__gte={year_str}&limit=100&ordering=window_start&format=json'
    all_results = []
    url = base
    pages = 0
    interrupted = False
    while url and pages < 5:
        try:
            r = requests.get(url, timeout=LL2_TIMEOUT)
            if r.status_code == 429:
                print(f'[{_ts()}] LL2 rate limited (year launches page {pages+1})')
                interrupted = True
                break
            r.raise_for_status()
            payload = r.json()
            all_results.extend(payload.get('results', []))
            url = payload.get('next')
            pages += 1
        except Exception as e:
            print(f'[{_ts()}] Error fetching year launches page {pages+1}: {e}')
            interrupted = True
            break
    print(f'[{_ts()}] year launches: {len(all_results)} across {pages} page(s)'
          + (' (interrupted)' if interrupted else ''))
    if not all_results:
        return None
    cached = _this_year(_data_cache.get('year_launches', []))
    if interrupted and len(all_results) < len(cached):
        print(f'[{_ts()}] Keeping cached year launches ({len(cached)}) over partial fetch ({len(all_results)})')
        return None
    return all_results

def _fetch_events():
    """Fetch events — relay first, LL2 direct fallback."""
    try:
        r = requests.get(f'{RELAY_URL}/api/events', timeout=8)
        if r.status_code == 200:
            results = r.json()
            if isinstance(results, list):
                print(f'[{_ts()}] Events (relay): {len(results)}')
                return results
    except Exception as e:
        print(f'[{_ts()}] Relay events unavailable ({e}) — falling back to LL2')
    return _fetch_ll2(f'{LL2_BASE}/events/upcoming/?limit=5&format=json', 'events')

_refresh_in_progress = False

def _refresh_all(force_hourly=False):
    """Refresh upcoming launches. Refresh year/events when stale or forced."""
    global _refresh_in_progress
    if _refresh_in_progress:
        print(f'[{_ts()}] Refresh already in progress — skipping')
        return
    _refresh_in_progress = True
    try:
        launches = _fetch_upcoming()
        if launches is not None:
            launches = _apply_t0_history(launches)
            with _cache_lock:
                _data_cache['launches']   = launches
                _data_cache['fetched_at'] = time.time()
            _alert_state['fail_count'] = 0  # reset on success
        else:
            _alert_state['fail_count'] = _alert_state.get('fail_count', 0) + 1
            if _alert_state['fail_count'] >= 3:
                _send_alert('API down', 'Both relay and LL2 failed 3 consecutive fetches. Pi is serving stale data.')

        now = time.time()
        if force_hourly or (now - _data_cache.get('hourly_fetched', 0) > 3600):
            time.sleep(5)
            year = _fetch_year_launches()
            if year is not None:
                cached_year = _this_year(_data_cache.get('year_launches', []))
                if len(year) < len(cached_year):
                    print(f'[{_ts()}] Keeping cached year launches ({len(cached_year)}) over fetch ({len(year)})')
                else:
                    with _cache_lock:
                        _data_cache['year_launches'] = _slim_year(year)
            time.sleep(5)
            events = _fetch_events()
            if events is not None:
                with _cache_lock:
                    _data_cache['events'] = events
            with _cache_lock:
                _data_cache['hourly_fetched'] = now

        # Liftoff weather — refresh every 30 min or when launch changes
        if now - _data_cache.get('liftoff_wx_at', 0) >= LIFTOFF_WX_TTL:
            liftoff_wx = _fetch_liftoff_weather()
            with _cache_lock:
                if liftoff_wx:
                    _data_cache['liftoff_wx'] = liftoff_wx
                _data_cache['liftoff_wx_at'] = now

        _save_cache()
    finally:
        _refresh_in_progress = False

def _background_thread():
    """Single background thread — refreshes all data and weather every 5 minutes.
    Switches to 60-second refresh when the next launch is within 10 minutes."""
    time.sleep(2)
    # Fetch weather first — it's fast so /api/data has real values during the slow LL2 fetch
    wx = _fetch_weather()
    if wx:
        with _weather_lock:
            _weather_cache['data']    = wx
            _weather_cache['fetched'] = time.time()
    _refresh_all(force_hourly=True)   # full fetch on startup (can take many seconds)
    while True:
        # Adaptive interval: 60s when next launch is within 10 min (before or after T-0)
        interval = 300
        launches = _data_cache.get('launches') or []
        if launches:
            try:
                t0_str = (launches[0].get('t0') or '').strip()
                if t0_str:
                    t0_dt = datetime.fromisoformat(t0_str.replace('Z', '+00:00'))
                    diff  = (t0_dt - datetime.now(timezone.utc)).total_seconds()
                    if -300 <= diff <= 600:   # 10 min before → 5 min after
                        interval = 60
            except Exception:
                pass
        time.sleep(interval)
        _refresh_all()
        # Refresh weather in background so /api/data never blocks on a network call
        now = time.time()
        if now - _weather_cache['fetched'] >= WEATHER_TTL:
            data = _fetch_weather()
            with _weather_lock:
                if data:
                    _weather_cache['data']    = data
                    _weather_cache['fetched'] = now
                else:   # keep the last reading; try again on the next pass
                    _weather_cache['fetched'] = now - WEATHER_TTL + 120

_UNIT_ID_FILE = '/home/pi/.rangetrack_unit_id'

def _get_unit_id():
    # Return cached ID if already resolved this session
    if hasattr(_get_unit_id, '_cached'):
        return _get_unit_id._cached
    # Try to load persisted ID first
    try:
        uid = open(_UNIT_ID_FILE).read().strip()
        if uid.startswith('LT-') and len(uid) > 4:
            _get_unit_id._cached = uid
            return uid
    except Exception:
        pass
    # Derive from MAC — retry up to 10 times in case net isn't up yet
    for _ in range(10):
        for iface in ['wlan0', 'eth0', 'wlan1', 'en0']:
            try:
                mac = open(f'/sys/class/net/{iface}/address').read().strip()
                if mac and mac != '00:00:00:00:00:00':
                    uid = 'LT-' + mac.replace(':', '')[-4:].upper()
                    try:
                        _write_atomic(_UNIT_ID_FILE, uid)
                    except Exception:
                        pass
                    _get_unit_id._cached = uid
                    return uid
            except Exception:
                continue
        import time as _t; _t.sleep(2)
    uid = 'LT-UNKN'
    _get_unit_id._cached = uid
    return uid

def _get_tailscale_ip():
    """Return Tailscale IPv4 address if Tailscale is running, else None."""
    try:
        r = subprocess.run(['tailscale', 'ip', '-4'],
                           capture_output=True, text=True, timeout=3)
        ip = r.stdout.strip()
        if r.returncode == 0 and ip:
            return ip
    except Exception:
        pass
    return None

def _get_cpu_temp():
    try:
        return round(int(open('/sys/class/thermal/thermal_zone0/temp').read().strip()) / 1000, 1)
    except Exception:
        return None

def _get_disk_pct():
    try:
        r = subprocess.run(['df', '/'], capture_output=True, text=True, timeout=3)
        return int(r.stdout.splitlines()[1].split()[4].replace('%', ''))
    except Exception:
        return None

def _get_mem_mb():
    try:
        lines = open('/proc/meminfo').readlines()
        mem = {l.split(':')[0]: int(l.split()[1]) for l in lines if ':' in l}
        free = (mem.get('MemAvailable') or mem.get('MemFree') or 0) // 1024
        total = (mem.get('MemTotal') or 0) // 1024
        return {'free': free, 'total': total}
    except Exception:
        return None

# ── Health details for the relay (Mission Control's Health tab) ──────────────
# Every reading is cheap (/proc and /sys) and optional: one that fails is left out,
# never breaks the ping. The OS-freeze check reads the package database, so it runs
# once an hour.

def _read(path):
    try:
        with open(path) as f:
            return f.read()
    except Exception:
        return ''

def _throttled():
    """The firmware's power/heat flags (bit 0 under-voltage now, 16 since boot...)."""
    raw = _read('/sys/devices/platform/soc/soc:firmware/get_throttled').strip()
    if not raw:
        try:
            raw = subprocess.run(['vcgencmd', 'get_throttled'], capture_output=True,
                                 text=True, timeout=3).stdout.strip().split('=')[-1]
        except Exception:
            return None
    try:
        return int(raw, 16)
    except ValueError:
        return None

def _os_freeze():
    """How many packages are held, whether the daily apt downloads are off and whether
    the SD card's journal is on 60 s (see install_os_settings.sh)."""
    status = _read('/var/lib/dpkg/status')
    return {
        'held':      status.count('Status: hold ok installed') if status else None,
        'apt_off':   os.path.realpath('/etc/systemd/system/apt-daily.timer') == '/dev/null',
        'sd_commit': any(l.split()[1:2] == ['/'] and 'commit=60' in l for l in _read('/proc/mounts').splitlines()),
    }

_os_info = {}
_freeze = {'at': 0, 'val': None}

# ── SD card early warning (Mission Control's SD card row) ───────────────────────
_CARD_MAKERS = {0x03: 'SanDisk', 0x1b: 'Samsung', 0x02: 'Kingston', 0x41: 'Kingston', 0x9f: 'Kingston',
                0x74: 'Transcend', 0x27: 'Phison', 0x28: 'Lexar', 0x76: 'PNY', 0x82: 'Sony'}
# Kernel lines that mean the card or the filesystem on it is failing. Not the normal
# start-up lines (e.g. "mmc0: host does not support reading read-only switch").
_CARD_ERR = re.compile(r'(mmc0|mmcblk0)\S*:? .*(error|timeout|timed out|CRC|stuck|reset|failed)'
                       r'|I/O error, dev mmcblk0|Buffer I/O error on dev mmcblk0'
                       r'|EXT4-fs (error|warning) \(device mmcblk0', re.I)
# Start-up disk check lines that are routine after a power cut, not repairs
_FSCK_ROUTINE = re.compile(r'^(Log of fsck|e2fsck |[A-Z][a-z]{2} [A-Z][a-z]{2} |-+$)|recovering journal'
                           r'|Setting free (inodes|blocks) count|: clean,|Clearing orphaned inode')
_card_boot = {}                          # read once per start-up
_card_kernel = {'at': 0, 'val': None}    # kernel log scan, every 10 min

def _card_health():
    """The SD card's condition: make, model and age; the filesystem's own error counter;
    card errors in the kernel log since start-up; whether this start-up followed a power
    cut and whether its disk check had to repair anything; and the total ever written."""
    dev, fs = '/sys/block/mmcblk0/device/', '/sys/fs/ext4/mmcblk0p2/'
    if not os.path.isdir(dev):
        return None                      # not booted from an SD card
    if not _card_boot:
        c = {'model': _read(dev + 'name').strip(), 'made': _read(dev + 'date').strip()}
        try:
            mid = int(_read(dev + 'manfid'), 16)
            c['maker'] = _CARD_MAKERS.get(mid, f'0x{mid:02x}')
        except ValueError:
            pass
        # the start-up disk check (fsck in the initramfs) logs to a root-only file
        log = subprocess.run(['sudo', '-n', 'cat', '/run/initramfs/fsck.log'],
                             capture_output=True, text=True, timeout=5).stdout
        if log:
            c['power_cut_start'] = 'recovering journal' in log
            c['disk_check_fixed'] = sum(1 for l in log.splitlines() if l.strip() and not _FSCK_ROUTINE.search(l))
        _card_boot.update({k: v for k, v in c.items() if v not in ('', None)})
    c = dict(_card_boot)
    for key, name in (('fs_errors', 'errors_count'), ('fs_warnings', 'warning_count')):
        v = _read(fs + name).strip()
        if v.isdigit():
            c[key] = int(v)
    v = _read(fs + 'lifetime_write_kbytes').strip()
    if v.isdigit():
        c['written_gb'] = round(int(v) / 1e6, 1)
    now = time.time()
    if now - _card_kernel['at'] > 600:
        _card_kernel['at'] = now
        out = subprocess.run(['journalctl', '-k', '-b', '-q', '--no-pager', '-o', 'cat'],
                             capture_output=True, text=True, timeout=20).stdout
        _card_kernel['val'] = sum(1 for l in out.splitlines() if _CARD_ERR.search(l))
    if _card_kernel['val'] is not None:
        c['io_errors'] = _card_kernel['val']
    return c
_browser_mem = {'at': 0, 'val': None}

def _health_details():
    h = {}
    def add(key, fn):
        try:
            v = fn()
            if v is not None:
                h[key] = v
        except Exception:
            pass
    now = time.time()
    meminfo = {l.split(':')[0]: int(l.split()[1]) for l in _read('/proc/meminfo').splitlines() if ':' in l}
    add('uptime_s',      lambda: int(float(_read('/proc/uptime').split()[0])))
    add('page_age',      lambda: int(now - _page_seen) if _page_seen else None)
    add('server_up_s',   lambda: int(now - _STARTED))
    add('throttled',     _throttled)
    add('swap_used_mb',  lambda: (meminfo['SwapTotal'] - meminfo['SwapFree']) // 1024)
    add('card_write_mb', lambda: int(_read('/sys/block/mmcblk0/stat').split()[6]) * 512 // 1000000)
    add('oom_kills',     lambda: next(int(l.split()[1]) for l in _read('/proc/vmstat').splitlines() if l.startswith('oom_kill ')))
    add('fs_ro',         lambda: any(l.split()[1:2] == ['/'] and 'ro' in l.split()[3].split(',') for l in _read('/proc/mounts').splitlines()))
    add('wifi_dbm',      lambda: next(int(float(l.split()[3])) for l in _read('/proc/net/wireless').splitlines() if l.strip().startswith('wlan0:')))
    def browser_mb():   # proportional share (Pss), so memory the processes share counts once
        kb = 0
        for pid in os.listdir('/proc'):
            if pid.isdigit() and _read(f'/proc/{pid}/comm').startswith(('chromium', 'WebKit')):
                kb += next((int(l.split()[1]) for l in _read(f'/proc/{pid}/smaps_rollup').splitlines() if l.startswith('Pss:')), 0)
        return kb // 1024
    if now - _browser_mem['at'] > 300:   # the slow reading (~150 ms on a Pi 3B+): every 5 min
        _browser_mem['at'] = now
        try:
            _browser_mem['val'] = browser_mb()
        except Exception:
            _browser_mem['val'] = None
    if _browser_mem['val'] is not None:
        h['browser_mb'] = _browser_mem['val']
    def update():
        u = json.loads(_read('/home/pi/.rangetrack_update_status') or 'null')
        return {k: str(u.get(k, ''))[:80] for k in ('time', 'result', 'version', 'detail')} if isinstance(u, dict) else None
    add('update', update)
    add('card', _card_health)
    if not _os_info:
        rel = dict(l.split('=', 1) for l in _read('/etc/os-release').splitlines() if '=' in l)
        _os_info.update(kernel=os.uname().release, arch=os.uname().machine,
                        os=rel.get('VERSION_CODENAME', '').strip('"'))
    h.update(_os_info)
    if now - _freeze['at'] > 3600:
        _freeze['at'] = now
        try:
            _freeze['val'] = _os_freeze()
        except Exception:
            _freeze['val'] = None
    if _freeze['val']:
        h['os_freeze'] = _freeze['val']
    return h

def _ping_relay():
    """Ping the DO relay every 60 seconds with health data."""
    _ts_ip = _get_tailscale_ip()
    _ping_count = 0
    while True:
        try:
            _ping_count += 1
            if _ts_ip is None or _ping_count % 10 == 0:
                _ts_ip = _get_tailscale_ip()
            settings = _load_settings()
            unit_id  = _get_unit_id()
            wx       = _weather_cache.get('data') or {}
            mem      = _get_mem_mb() or {}
            data_age = int(time.time() - _data_cache.get('fetched_at', 0))
            requests.post(f'{RELAY_URL}/api/unit/ping', json={
                'unit_id':      unit_id,
                'version':      VERSION,
                'branch':       BRANCH,
                'site':         settings.get('site', 'cape'),
                'condition':    wx.get('condition', ''),
                'temp_f':       wx.get('temp_f', 0),
                'tailscale_ip': _ts_ip,
                'cpu_temp':     _get_cpu_temp(),
                'disk_pct':     _get_disk_pct(),
                'mem_free_mb':  mem.get('free'),
                'mem_total_mb': mem.get('total'),
                'data_age':        data_age,
                'brightness':      settings.get('brightness', 40),
                'display_mode':    settings.get('display_mode', 'auto'),
                'current_launch':  (_data_cache.get('launches') or [{}])[0].get('name', ''),
                'current_t0':      (_data_cache.get('launches') or [{}])[0].get('t0', ''),
                'health':          _health_details(),
            }, timeout=5)
        except Exception:
            pass
        time.sleep(60)

def _poll_commands():
    """Poll DO relay for pending commands every 5 seconds."""
    while True:
        try:
            unit_id = _get_unit_id()
            r = requests.get(f'{RELAY_URL}/api/unit/commands/{unit_id}', timeout=5)
            for cmd in r.json():
                _execute_command(cmd.get('command', ''))
        except Exception:
            pass
        time.sleep(5)

def _execute_command(cmd):
    print(f'[{_ts()}] Remote command received: {cmd}')
    try:
        # Acknowledge to relay before executing (reboot won't be able to after)
        try:
            requests.post(f'{RELAY_URL}/api/unit/ack',
                          json={'unit_id': _get_unit_id(), 'command': cmd},
                          timeout=5)
        except Exception:
            pass
        # Queue on-screen notification for all pages (persisted to file to survive restart)
        if cmd == 'update':
            subprocess.Popen(['bash', '/home/pi/Desktop/LaunchTracker2D/launch-timer/Phase2/update.sh'])
        elif cmd == 'reboot':
            _notify_write('REBOOTING', 'System reboot in progress...')
            subprocess.Popen(['bash', '-c', 'sleep 2 && sudo /sbin/reboot'])
        elif cmd == 'refresh':
            _data_cache['fetched_at'] = 0
            threading.Thread(target=_refresh_all, daemon=True).start()
            print(f'[{_ts()}] Remote refresh triggered')
        elif cmd.startswith('set_brightness:'):
            try:
                val = max(20, min(100, int(cmd.split(':', 1)[1])))
                mapped = int(val * 2.55)
                bp = _backlight_path()
                if bp:
                    open(bp, 'w').write(str(mapped))
                s = _load_settings()
                s['brightness'] = val
                _save_settings(s)
                print(f'[{_ts()}] Brightness set to {val}% via relay')
            except Exception as e:
                print(f'[{_ts()}] set_brightness error: {e}')
        elif cmd.startswith('notify:'):
            parts = cmd.split(':', 1)[1].split('|', 1)
            title = parts[0] if parts else 'MISSION CONTROL'
            msg   = parts[1] if len(parts) > 1 else ''
            _notify_write(title, msg)
            print(f'[{_ts()}] Notification pushed via relay: {title}')
        elif cmd.startswith('set_mode:'):
            mode = cmd.split(':', 1)[1].strip()
            if mode in ('auto', 'always_on'):
                s = _load_settings()
                s['screen_mode'] = mode
                mapped = {'auto': {'auto_dim': True, 'display_mode': 'auto'},
                          'always_on': {'auto_dim': False, 'display_mode': 'bright'},
                          'sleep': {'auto_dim': True, 'display_mode': 'night'}}.get(mode, {})
                s.update(mapped)
                _save_settings(s)
                print(f'[{_ts()}] Display mode set to {mode} via relay')
        elif cmd.startswith('set_branch:'):
            # Assign this unit to an update channel/branch (e.g. beta for test units).
            # Applies on the next update. Lets us keep V4 on a branch only test units pull.
            branch = cmd.split(':', 1)[1].strip()
            if branch and all(c.isalnum() or c in '-_./' for c in branch):
                _write_atomic('/home/pi/.rangetrack_branch', branch + '\n')
                print(f'[{_ts()}] Update branch set to "{branch}" — applies on next update')
    except Exception as e:
        print(f'[{_ts()}] Command error: {e}')

threading.Thread(target=_background_thread, daemon=True).start()
threading.Thread(target=_ping_relay, daemon=True).start()
threading.Thread(target=_poll_commands, daemon=True).start()


# ── Auto brightness ───────────────────────────────────────────────────────────

def _backlight_path():
    """Return the first available backlight brightness path, or None."""
    import glob
    for p in glob.glob('/sys/class/backlight/*/brightness'):
        return p
    return None


def _auto_brightness():
    while True:
        try:
            settings = _load_settings()
            display_mode = settings.get('display_mode', 'auto')

            # screen_mode drives all brightness decisions
            SLEEP_MIN    = 51
            screen_mode  = settings.get('screen_mode', 'auto')
            display_mode = settings.get('display_mode', 'auto')
            manual_pct   = int(settings.get('brightness', 40))
            manual_raw   = int(manual_pct * 2.55)

            # None = "leave the backlight alone this cycle" (manual/always-on modes).
            # Must be initialized so the always_on / not-auto_dim branches below can
            # fall through to the `if brightness is not None` guard without throwing.
            brightness = None

            # Wake override — user tapped screen, hold manual brightness until sunrise
            if _wake_until and time.time() < _wake_until:
                brightness = manual_raw
            elif screen_mode == 'always_on' or display_mode == 'bright':
                # Manual control — don't touch the backlight at all
                pass
            elif display_mode == 'night':
                # Sleep: respect manual pref but floor at SLEEP_MIN, cap at 40%
                brightness = max(SLEEP_MIN, min(manual_raw, 102))
            elif not settings.get('auto_dim', True):
                pass
            else:
                # Day: use manual brightness preference. Night (10pm-7am): dim to minimum.
                NIGHT_MIN = 51
                hour = datetime.now().hour
                if hour >= 22 or hour < 7:
                    brightness = NIGHT_MIN
                else:
                    brightness = manual_raw  # respect user's set brightness during the day

            if brightness is not None:
                try:
                    bp = _backlight_path()
                    if bp:
                        cur = int(open(bp).read().strip())
                        if abs(cur - brightness) > 5:
                            open(bp, 'w').write(str(brightness))
                            # Log only on an actual change — not every 15s poll.
                            print(f'[{_ts()}] Auto brightness → {brightness} (mode={display_mode})')
                except Exception:
                    pass
        except Exception as e:
            print(f'[{_ts()}] Auto brightness error: {e}')
        time.sleep(15)

threading.Thread(target=_auto_brightness, daemon=True).start()


# ── Flask page routes ─────────────────────────────────────────────────────────

@app.route('/')
def index():
    if _read_settings_file() is None:
        # First start (or settings lost with no backup): show settings once. Save the defaults now, or BACK (which comes
        # here) redirects to settings again forever when no setting was changed.
        _save_settings(_load_settings())
        return redirect('/settings?setup=1')
    return send_from_directory(os.path.join(BASE_DIR, 'static'), 'index.html')

@app.route('/static/<path:path>')
def serve_static(path):
    return send_from_directory(os.path.join(BASE_DIR, 'static'), path)

@app.route('/mission')
def mission_page():
    return send_from_directory(os.path.join(BASE_DIR, 'static'), 'mission.html')

@app.route('/launches')
def launches_page():
    return send_from_directory(os.path.join(BASE_DIR, 'static'), 'launches.html')

@app.route('/settings')
def settings_page():
    return send_from_directory(os.path.join(BASE_DIR, 'static'), 'settings.html')

@app.route('/wifi')
def wifi_page():
    return send_from_directory(os.path.join(BASE_DIR, 'static'), 'wifi.html')

@app.route('/positioner')
def positioner_page():
    return send_from_directory(os.path.join(BASE_DIR, 'static'), 'asset-positioner.html')

@app.route('/api/assets')
def api_assets():
    assets_dir = os.path.join(BASE_DIR, 'static', 'assets')
    try:
        files = sorted([f for f in os.listdir(assets_dir) if f.lower().endswith('.png')])
    except Exception:
        files = []
    return jsonify(files)


# ── Primary data endpoint — all pages read from here ─────────────────────────

@app.route('/api/data')
def api_data():
    # Re-apply validity filter on cached data so status changes (e.g. "Launch in Flight")
    # are reflected immediately without waiting for the next LL2 fetch
    launches    = [l for l in _data_cache.get('launches', []) if _is_valid(l)]
    year_raw    = _this_year(_data_cache.get('year_launches', []))
    events      = _data_cache.get('events', [])
    weather     = _get_weather()
    settings    = _load_settings()
    fetched = _data_cache.get('fetched_at', 0); age_seconds = int(time.time() - fetched) if fetched > 0 else 0

    # Compute year stats from cached year_launches
    now_dt    = datetime.now(timezone.utc)
    past_year = []
    for l in year_raw:
        ws = l.get('window_start') or l.get('net') or ''
        try:
            if ws and datetime.fromisoformat(ws.replace('Z', '+00:00')) < now_dt:
                past_year.append(l)
        except Exception:
            pass
    orbital_year = len(past_year)

    # Pre-compute provider counts once instead of O(n*m) per launch
    provider_counts = {}
    for y in past_year:
        name = (y.get('launch_service_provider') or {}).get('name', '')
        if name:
            provider_counts[name] = provider_counts.get(name, 0) + 1

    enriched = []
    for launch in launches:
        l        = dict(launch)
        provider = l.get('provider', '')
        l['orbital_year'] = orbital_year
        l['agency_year']  = provider_counts.get(provider, 0)
        enriched.append(l)

    return jsonify({
        'launches':      enriched,
        'year_launches': year_raw,
        'events':        events,
        'weather':       weather,
        'liftoff_wx':    _data_cache.get('liftoff_wx'),
        'settings':      settings,
        'age_seconds':   age_seconds,
    })


# ── Dev/test helper ──────────────────────────────────────────────────────────

@app.route('/api/test-launch')
def api_test_launch():
    """Inject a fake Falcon 9 launch with T-0 = now + ?secs=N (default 60).
    Prepends to /api/data response so the app treats it as the next launch."""
    secs = int(request.args.get('secs', 60))
    t0_dt = datetime.now(timezone.utc) + timedelta(seconds=secs)
    t0_str = t0_dt.strftime('%Y-%m-%dT%H:%M:%SZ')
    fake = {
        'id': 'test-9999',
        'name': 'TEST MISSION | TEST SAT-1',
        'vehicle': 'Falcon 9',
        'provider': 'SpaceX',
        'pad': 'SLC-40, Cape Canaveral',
        'location': 'Cape Canaveral, FL, USA',
        'pad_lat': '28.5618571',
        'pad_lon': '-80.577366',
        'status': 'Go for Launch',
        't0': t0_str,
        'win_open': t0_str,
        'win_close': '',
        'probability': 90,
        'mission_type': 'Communications',
        'mission_desc': 'A simulated test launch for development purposes.',
        'orbit_abbrev': 'LEO',
        'orbit_name': 'Low Earth Orbit',
        'program': 'TEST PROGRAM',
        'booster_serial': 'B1078',
        'booster_flight': 12,
        'booster_last_flight': '2024-11-15T00:00:00Z',
        'booster_prev_mission': 'Starlink Group 9-1',
        'recovery_vessel': 'A Shortfall of Gravitas',
        'pad_launches': 142,
        'last_updated': t0_str,
        'patch_url': None,
        'orbital_year': 0,
        'agency_year': 0,
    }
    weather  = _get_weather()
    settings = _load_settings()
    return jsonify({
        'launches':      [fake],
        'year_launches': _this_year(_data_cache.get('year_launches', [])),
        'events':        _data_cache.get('events', []),
        'weather':       weather,
        'settings':      settings,
        'age_seconds':   0,
        '_test_mode':    True,
    })


# ── Backward-compat shims (app.js still calls these) ─────────────────────────

@app.route('/api/launches')
def api_launches():
    """Thin wrapper over _data_cache — same data as /api/data.launches."""
    launches    = _data_cache.get('launches', [])
    fetched = _data_cache.get('fetched_at', 0); age_seconds = int(time.time() - fetched) if fetched > 0 else 0
    return jsonify({'launches': launches, 'age_seconds': age_seconds})

@app.route('/api/weather')
def api_weather():
    return jsonify(_get_weather())

@app.route('/api/launches/year')
def api_launches_year():
    return jsonify(_this_year(_data_cache.get('year_launches', [])))

@app.route('/api/launches/invalidate', methods=['POST'])
def invalidate_launches():
    """Force an immediate re-fetch on the background thread schedule."""
    _data_cache['fetched_at'] = 0
    threading.Thread(target=_refresh_all, daemon=True).start()
    print(f'[{_ts()}] Launch cache invalidated — refreshing now')
    return jsonify({'ok': True})


# ── Settings ──────────────────────────────────────────────────────────────────

@app.route('/api/settings', methods=['GET', 'POST'])
def api_settings():
    if request.method == 'GET':
        return jsonify(_load_settings())
    changed  = request.get_json() or {}
    settings = _load_settings()
    settings.update(changed)
    # Translate screen_mode → auto_dim + display_mode
    if 'screen_mode' in changed:
        mapped = _SCREEN_MODE_MAP.get(changed['screen_mode'], {})
        settings.update(mapped)
    _save_settings(settings)
    # Only clear weather cache when site changes
    if 'site' in changed:
        global _location_cache
        _location_cache = None
        with _weather_lock:
            _weather_cache['data']    = None
            _weather_cache['fetched'] = 0
    # Only touch backlight if screen_mode or brightness was explicitly in this request
    if 'screen_mode' in changed or 'brightness' in changed:
        sm  = settings.get('screen_mode', 'auto')
        pct = int(settings.get('brightness', 40))
        manual_raw = int(pct * 2.55)
        bp = _backlight_path()
        if bp:
            try:
                if sm == 'sleep':
                    open(bp, 'w').write(str(max(51, min(manual_raw, 102))))
                else:  # auto or always_on — restore manual preference
                    open(bp, 'w').write(str(manual_raw))
            except Exception:
                pass
    return jsonify({'ok': True, 'settings': settings})

@app.route('/api/settings/brightness', methods=['POST'])
def set_brightness():
    val    = max(20, min(100, int((request.get_json() or {}).get('value', 40))))
    mapped = int(val * 2.55)
    try:
        bp = _backlight_path()
        if not bp:
            return jsonify({'ok': False, 'error': 'no backlight'})
        open(bp, 'w').write(str(mapped))
    except Exception as e:
        return jsonify({'ok': False, 'error': str(e)})
    return jsonify({'ok': True})


@app.route('/api/osk')
def api_osk():
    """Show or hide squeekboard on-screen keyboard via D-Bus (Pi 2 / Wayland)."""
    show = request.args.get('show', '1') == '1'
    value = 'true' if show else 'false'
    try:
        env = os.environ.copy()
        env.setdefault('DBUS_SESSION_BUS_ADDRESS', 'unix:path=/run/user/1000/bus')
        subprocess.run(
            ['dbus-send', '--session', '--dest=sm.puri.OSK0',
             '/sm/puri/OSK0', 'sm.puri.OSK0.SetVisible', f'boolean:{value}'],
            timeout=2, env=env, capture_output=True)
    except Exception as e:
        print(f'[{_ts()}] OSK toggle error: {e}')
    return jsonify({'ok': True, 'visible': show})


@app.route('/api/settings/timezone', methods=['POST'])
def set_timezone():
    tz = (request.get_json() or {}).get('timezone', '')
    if not tz:
        return jsonify({'ok': False, 'error': 'no timezone'})
    try:
        subprocess.run(['sudo', 'timedatectl', 'set-timezone', tz], check=True)
        return jsonify({'ok': True})
    except Exception as e:
        return jsonify({'ok': False, 'error': str(e)})


# ── Device info ───────────────────────────────────────────────────────────────

@app.route('/api/device')
def api_device():
    mac = '??:??:??:??:??:??'
    for iface in ['wlan0', 'eth0', 'end0', 'ens0']:
        try:
            m = open(f'/sys/class/net/{iface}/address').read().strip()
            if m and m != '00:00:00:00:00:00':
                mac = m
                break
        except Exception:
            continue
    auto_id = 'LT-' + mac.replace(':', '')[-4:].upper()
    unit_id = _load_settings().get('unit_id', '').strip() or auto_id
    try:
        temp_raw = int(open('/sys/class/thermal/thermal_zone0/temp').read().strip())
        temp = f'{temp_raw / 1000:.1f}°C'
    except Exception:
        temp = '—'
    def _rel(diff):
        if diff < 60:   return f'{diff}s ago'
        if diff < 3600: return f'{diff // 60}min ago'
        return f'{diff // 3600}h {(diff % 3600) // 60}min ago'
    try:
        import subprocess as _sp
        log = _sp.run(['git', '-C', os.path.dirname(os.path.abspath(__file__)), 'log', '-1', '--format=%at'], capture_output=True, text=True)
        from datetime import timezone
        diff = int(datetime.now(timezone.utc).timestamp()) - int(log.stdout.strip())
        last_deploy = _rel(diff)
    except Exception:
        last_deploy = '—'
    try:
        raw = open('/home/pi/.rangetrack_last_check').read().strip()
        from datetime import timezone
        ts = datetime.fromisoformat(raw.replace('Z', '+00:00'))
        diff = int((datetime.now(timezone.utc) - ts).total_seconds())
        last_check = _rel(diff)
    except Exception:
        last_check = '—'
    return jsonify({'mac': mac, 'unit_id': unit_id, 'version': VERSION, 'temp': temp,
                    'last_update': last_deploy, 'last_check': last_check})


@app.route('/api/log')
def api_log():
    """Return last N lines of server.log for Mission Control log viewer."""
    n = min(int(request.args.get('n', 80)), 200)
    try:
        lines = open('/home/pi/server.log').readlines()
        return jsonify({'lines': [l.rstrip() for l in lines[-n:]]})
    except Exception as e:
        return jsonify({'lines': [], 'error': str(e)})


# ── Wake override — tells auto_brightness to hold manual brightness after tap ──

@app.route('/api/wake', methods=['POST'])
def set_wake():
    global _wake_until
    _wake_until = float((request.get_json() or {}).get('until', 0))
    return jsonify({'ok': True})


# ── Pi notification (shown on all pages) ──────────────────────────────────────

_NOTIFY_FILE = '/tmp/rangetrack_notify.json'
_NOTIFY_TTL  = 16  # seconds — just over the 15s display time; survives page reloads but doesn't bleed into next update

def _notify_write(title, msg):
    """Write notification to file with expiry so it survives server restarts and page reloads."""
    import json as _json
    entry = {'title': title, 'msg': msg, 'expires': time.time() + _NOTIFY_TTL}
    try:
        with open(_NOTIFY_FILE, 'w') as f:
            _json.dump([entry], f)
    except Exception:
        pass

@app.route('/api/notify')
def get_notify():
    import json as _json
    now = time.time()
    try:
        with open(_NOTIFY_FILE) as f:
            file_msgs = _json.load(f)
        live = [m for m in file_msgs if m.get('expires', 0) > now]
        if live:
            return jsonify([{'title': m['title'], 'msg': m['msg']} for m in live])
        os.remove(_NOTIFY_FILE)
    except Exception:
        pass
    return jsonify([])

@app.route('/api/notify-push', methods=['POST'])
def notify_push():
    data = request.get_json() or {}
    if data.get('title'):
        _notify_write(data['title'], data.get('msg', ''))
    return jsonify({'ok': True})

@app.route('/api/version')
def get_version():
    return jsonify({'version': VERSION})

@app.route('/api/health')
def api_health():
    """Is this version running and is the screen alive? Read by update.sh after an update
    (it rolls back if not) and by the watchdog. page_age: seconds since the page last checked in."""
    fetched = _data_cache.get('fetched_at', 0)
    return jsonify({
        'version':  VERSION,
        'uptime':   int(time.time() - _STARTED),
        'page_age': int(time.time() - _page_seen) if _page_seen else None,
        'data_age': int(time.time() - fetched) if fetched else None,
    })

# ── Reboot ────────────────────────────────────────────────────────────────────

@app.route('/api/reboot', methods=['POST'])
def reboot():
    threading.Thread(
        target=lambda: (time.sleep(1), subprocess.Popen(['sudo', '/sbin/reboot'])),
        daemon=True).start()
    return jsonify({'ok': True})



# ── WiFi ──────────────────────────────────────────────────────────────────────

def _wlog(msg):
    """Detailed WiFi logger — lands in server.log with a [WIFI] tag so the log
    report shows exactly what happened, step by step, including the exact error."""
    print(f'[{_ts()}] [WIFI] {msg}', flush=True)


@app.route('/api/wifi/scan')
def wifi_scan():
    # nmcli with --rescan yes forces a fresh scan and returns ALL nearby networks.
    # (The old libnm request_scan path only returned the currently-connected AP.)
    try:
        result = subprocess.run(
            ['sudo', 'nmcli', '-t', '-f', 'SSID,FREQ,SECURITY', 'dev', 'wifi', 'list', '--rescan', 'yes'],
            capture_output=True, text=True, timeout=20)
        networks = []
        seen = set()
        for line in result.stdout.splitlines():
            if not line.strip():
                continue
            # -t output is SSID:FREQ:SECURITY. FREQ/SECURITY never contain ':', so
            # split those two off the right; whatever's left is the SSID.
            parts = line.rsplit(':', 2)
            if len(parts) != 3:
                continue
            ssid = parts[0].replace('\\:', ':').strip()
            if not ssid or ssid in seen:
                continue
            seen.add(ssid)
            freq_digits = ''.join(ch for ch in parts[1] if ch.isdigit())
            band = '5GHz' if int(freq_digits or 0) >= 5000 else '2.4GHz'
            sec_raw = parts[2].strip()
            if '802.1X' in sec_raw or 'EAP' in sec_raw:
                sec = 'Enterprise'
            elif sec_raw:
                sec = 'WPA2'
            else:
                sec = 'Open'
            networks.append({'ssid': ssid, 'band': band, 'security': sec})
        _wlog(f'scan: found {len(networks)} network(s): {", ".join(n["ssid"] for n in networks) or "(none)"}')
        return jsonify({'networks': networks})
    except Exception as e:
        _wlog(f'scan ERROR: {type(e).__name__}: {e}')
        return jsonify({'networks': [], 'error': str(e)})

@app.route('/api/wifi/current')
def wifi_current():
    try:
        import gi
        gi.require_version('NM', '1.0')
        from gi.repository import NM
        client = NM.Client.new(None)
        active = client.get_primary_connection()
        if active and active.get_connection_type() == '802-11-wireless':
            dev = active.get_devices()
            if dev:
                wifi_dev = dev[0]
                ap = wifi_dev.get_active_access_point()
                if ap and ap.get_ssid():
                    ssid = ap.get_ssid().get_data().decode('utf-8', errors='replace').strip()
                    return jsonify({'ssid': ssid})
        return jsonify({'ssid': ''})
    except Exception:
        # Fallback to nmcli
        try:
            result = subprocess.run(['nmcli', '-t', '-f', 'NAME,TYPE,STATE', 'con', 'show', '--active'],
                                    capture_output=True, text=True, timeout=5)
            for line in result.stdout.split('\n'):
                parts = line.split(':')
                if len(parts) >= 3 and '802-11-wireless' in parts[1] and 'activated' in parts[2]:
                    info = subprocess.run(['nmcli', '-t', '-f', '802-11-wireless.ssid', 'con', 'show', parts[0]],
                                          capture_output=True, text=True, timeout=5)
                    for s in info.stdout.split('\n'):
                        if '802-11-wireless.ssid:' in s:
                            return jsonify({'ssid': s.split(':', 1)[1].strip()})
        except Exception:
            pass
        return jsonify({'ssid': ''})

@app.route('/api/wifi/diag')
def wifi_diag():
    """WiFi diagnostics — regulatory country + active band. Confirms 5GHz works
    remotely (you can't associate on 5GHz unless the country code is set)."""
    import re
    out = {}
    try:
        r = subprocess.run(['iw', 'reg', 'get'], capture_output=True, text=True, timeout=5)
        m = re.search(r'country (\w+)', r.stdout)
        out['country'] = m.group(1) if m else 'UNSET'
    except Exception as e:
        out['country'] = f'err:{e}'
    try:
        r = subprocess.run(['nmcli', '-t', '-f', 'ACTIVE,SSID,FREQ,SIGNAL', 'dev', 'wifi'],
                           capture_output=True, text=True, timeout=8)
        for line in r.stdout.splitlines():
            p = line.split(':')
            if p and p[0] == 'yes':
                out['ssid'] = p[1] if len(p) > 1 else ''
                freq_str   = (p[2] if len(p) > 2 else '').strip()
                out['freq'] = freq_str
                digits = re.sub(r'\D', '', freq_str.split()[0]) if freq_str else '0'
                out['band'] = '5GHz' if int(digits or '0') >= 5000 else '2.4GHz'
                out['signal'] = p[3] if len(p) > 3 else ''
                break
    except Exception as e:
        out['active'] = f'err:{e}'
    try:
        devs = re.findall(r'Interface (\S+)', subprocess.run(
            ['iw', 'dev'], capture_output=True, text=True, timeout=5).stdout)
        if devs:
            ps = subprocess.run(['iw', 'dev', devs[0], 'get', 'power_save'],
                                capture_output=True, text=True, timeout=5).stdout
            out['power_save'] = 'on' if 'on' in ps.lower() else 'off'
    except Exception as e:
        out['power_save'] = f'err:{e}'
    return jsonify(out)

@app.route('/api/wifi/restart', methods=['POST'])
def wifi_restart():
    """Restart NetworkManager — clears stuck state without full reboot."""
    try:
        subprocess.run(['sudo', 'systemctl', 'restart', 'NetworkManager'],
                       timeout=15, check=True)
        print(f'[{_ts()}] NetworkManager restarted via WiFi page')
        return jsonify({'ok': True})
    except Exception as e:
        print(f'[{_ts()}] NetworkManager restart failed: {e}')
        return jsonify({'ok': False, 'error': str(e)})

# Telling a wrong password apart from a WiFi chip that simply failed to connect.
# NetworkManager reports both as "Secrets were required": after a timed-out attempt
# it asks for new secrets, and with no one to ask, fails exactly as for a bad key.
# And the Pi's WiFi driver (brcmfmac) reports EVERY failed connect as status 16
# "auth timeout", whatever the real cause. The log is what separates them: with a
# wrong key the Pi does associate, then wpa_supplicant's own 4-way handshake fails
# (it runs on the Pi here, not in the chip); when the chip is stuck it never
# associates at all. Seen on a field unit 2026-10-25: 11x ASSOC-REJECT
# status_code=16 with bssid 00:00:00:00:00:00, no handshake, and a reboot fixed it.
_WIFI_BAD_KEY_MARKERS = ('pre-shared key may be incorrect', '4-way handshake failed',
                         'reason=wrong_key', 'disconnected during association, asking for new key')
_WIFI_NO_CONNECT_MARKERS = ('association took too long', 'ctrl-event-assoc-reject',
                            'ctrl-event-auth-reject', 'status_code=', 'reason=conn_failed')

def _classify_wifi_failure(nmcli_text, log_text):
    """'wrong_password', 'no_connect' (never got as far as checking the key) or
    'other', for a failed connect attempt."""
    log = (log_text or '').lower()
    if any(m in log for m in _WIFI_BAD_KEY_MARKERS):
        return 'wrong_password'
    if any(m in log for m in _WIFI_NO_CONNECT_MARKERS):
        return 'no_connect'
    nm = (nmcli_text or '').lower()
    if any(k in nm for k in ('secret', 'psk', '(7)', 'pre-shared', 'invalid password')):
        return 'wrong_password'   # no log evidence either way: previous behaviour
    return 'other'

def _wifi_log_since(t0):
    """NetworkManager + wpa_supplicant journal since epoch t0 (best effort)."""
    try:
        return subprocess.run(
            ['journalctl', '-u', 'NetworkManager', '-u', 'wpa_supplicant',
             '--since', f'@{int(t0)}', '--no-pager', '--output=cat'],
            capture_output=True, text=True, timeout=5).stdout
    except Exception:
        return ''

def _screen_rate_for(ssid):
    """Before connecting: move the 7" screen's radio noise off the channel this
    network is on (display_rate.sh). At 60 Hz the screen blocks channels 1-4 (and
    10-11 some of the time), so a network there can't be joined until it runs at 55 Hz. Best effort:
    never holds up or fails a connect."""
    try:
        out = subprocess.run(['nmcli', '-t', '-f', 'SIGNAL,CHAN,SSID', 'dev', 'wifi', 'list', '--rescan', 'no'],
                             capture_output=True, text=True, timeout=10).stdout
        best = None
        for line in out.splitlines():
            sig, _, rest = line.partition(':')
            chan, _, name = rest.partition(':')
            name = name.replace('\\:', ':').replace('\\\\', '\\')
            # 2.4 GHz only: 5 GHz isn't affected by the screen, whatever the rate.
            if name == ssid and sig.isdigit() and chan.isdigit() and 1 <= int(chan) <= 14 \
                    and (best is None or int(sig) > best[0]):
                best = (int(sig), chan)
        if best is None:
            return
        r = subprocess.run(['bash', os.path.join(BASE_DIR, 'display_rate.sh'), '--channel', best[1]],
                           capture_output=True, text=True, timeout=15)
        if r.stdout.strip():
            _wlog(r.stdout.strip())
    except Exception as e:
        _wlog(f'screen rate check skipped: {e}')

@app.route('/api/wifi/connect', methods=['POST'])
def wifi_connect():
    data      = request.get_json() or {}
    ssid      = data.get('ssid', '')
    password  = data.get('password', '')
    is_open   = data.get('open', False)
    is_hidden = data.get('hidden', False)
    _wlog('──────── CONNECT REQUEST ────────')
    _wlog(f'ssid="{ssid}"  pw_len={len(password)}  open={is_open}  hidden={is_hidden}')

    if not ssid:
        _wlog('REJECTED: no SSID given')
        return jsonify({'ok': False, 'error': 'No network selected'})
    if not is_open and not password:
        _wlog('REJECTED: no password given')
        return jsonify({'ok': False, 'error': 'No password provided'})

    t_start = time.time()
    try:
        cur = subprocess.run(['nmcli', '-t', '-f', 'NAME,DEVICE,STATE', 'con', 'show', '--active'],
                             capture_output=True, text=True, timeout=5).stdout.strip().replace('\n', ' | ')
        _wlog(f'active connections before: {cur or "(none)"}')

        # Delete stale saved profile(s) for this SSID so a previous failed attempt's
        # cached wrong password can't poison this one — but NEVER the live connection.
        # Profiles are handled by UUID: names can contain ':' (escaped by nmcli -t).
        live_uuid = None   # live profile for this same SSID, reused below
        try:
            active = set(subprocess.run(
                ['nmcli', '-t', '-f', 'UUID', 'con', 'show', '--active'],
                capture_output=True, text=True, timeout=5).stdout.split())
            con_list = subprocess.run(
                ['sudo', 'nmcli', '-t', '-f', 'UUID,TYPE', 'con', 'show'],
                capture_output=True, text=True, timeout=5
            )
            def _prop(uuid, prop):
                out = subprocess.run(['sudo', 'nmcli', '-g', prop, 'con', 'show', 'uuid', uuid],
                                     capture_output=True, text=True, timeout=5).stdout.strip()
                return out.replace('\\:', ':').replace('\\\\', '\\')
            for line in con_list.stdout.splitlines():
                uuid, _, ctype = line.partition(':')
                if ctype != '802-11-wireless':
                    continue
                profile_name, profile_ssid = _prop(uuid, 'connection.id'), _prop(uuid, '802-11-wireless.ssid')
                if uuid in active:
                    if profile_ssid == ssid:
                        live_uuid = uuid
                    _wlog(f'keeping live profile "{profile_name}" (currently in use)')
                    continue
                if profile_ssid == ssid:
                    d = subprocess.run(['sudo', 'nmcli', 'con', 'delete', 'uuid', uuid],
                                       capture_output=True, text=True, timeout=5)
                    _wlog(f'deleted stale profile "{profile_name}" rc={d.returncode} {d.stderr.strip()}')
        except Exception as del_err:
            _wlog(f'profile cleanup error (non-fatal): {del_err}')

        if live_uuid:
            # This network is already saved and in use (connected, or NetworkManager is
            # still trying it). `nmcli dev wifi connect` would rewrite that profile, which
            # NetworkManager 1.52 refuses ("802-11-wireless-security.key-mgmt: property
            # is missing"), so it never even tried to connect (field unit 2026-11-03,
            # while its WiFi was down). Put the password on the saved profile and bring
            # it up instead; that also keeps the profile's other settings.
            _wlog(f'reusing the saved profile for "{ssid}"')
            if not is_open:
                m = subprocess.run(['sudo', 'nmcli', 'con', 'modify', 'uuid', live_uuid,
                                    '802-11-wireless-security.psk', password],
                                   capture_output=True, text=True, timeout=10)
                _wlog(f'password set on it: rc={m.returncode} {m.stderr.strip()}')
            cmd = ['sudo', 'nmcli', '--wait', '25', 'con', 'up', 'uuid', live_uuid]
        else:
            cmd = ['sudo', 'nmcli', 'dev', 'wifi', 'connect', ssid]
            if not is_open:
                cmd += ['password', password]
            if is_hidden:
                cmd += ['hidden', 'yes']
        safe_cmd = ' '.join('****' if (password and c == password) else c for c in cmd)

        def _attempt(n):
            _wlog(f'attempt {n}: {safe_cmd}')
            a0 = time.time()
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
            dt = round(time.time() - a0, 1)
            ok = res.returncode == 0 and 'successfully activated' in res.stdout
            _wlog(f'attempt {n} result: rc={res.returncode} took={dt}s ok={ok}')
            if res.stdout.strip(): _wlog(f'attempt {n} stdout: {res.stdout.strip()}')
            if res.stderr.strip(): _wlog(f'attempt {n} stderr: {res.stderr.strip()}')
            return res, ok

        _screen_rate_for(ssid)
        result, connected = _attempt(1)

        # Fail fast on a wrong password — retrying an auth failure just doubles the
        # wait. Retry once on anything else (a connect that never got as far as
        # checking the key, or a flaky association).
        if not connected:
            kind = _classify_wifi_failure(result.stderr + result.stdout, _wifi_log_since(t_start))
            if kind == 'wrong_password':
                _wlog('classified as WRONG PASSWORD (key rejected in the handshake) — failing fast (no retry)')
            else:
                _wlog(f'classified as {kind} (not a password problem) — retrying once')
                subprocess.run(['sudo', 'nmcli', 'dev', 'wifi', 'rescan'],
                               capture_output=True, timeout=10)
                time.sleep(2)
                result, connected = _attempt(2)

        if connected:
            _wlog(f'✅ CONNECTED to "{ssid}" in {round(time.time()-t_start,1)}s total')
            _data_cache['fetched_at'] = 0
            return jsonify({'ok': True})

        # Pull the exact reason from the NetworkManager journal and log all of it.
        err = result.stderr.strip() or result.stdout.strip()
        _wlog('── NetworkManager journal (last 15 lines) ──')
        try:
            journal = subprocess.run(
                ['journalctl', '-u', 'NetworkManager', '-n', '15', '--no-pager', '--output=cat'],
                capture_output=True, text=True, timeout=5)
            for line in journal.stdout.splitlines():
                if line.strip():
                    _wlog(f'  nm: {line.strip()}')
            for line in reversed(journal.stdout.splitlines()):
                l = line.lower()
                if 'dispatcher' in l:
                    continue   # a dispatcher script failing isn't why the connect failed
                if any(k in l for k in ['secret', 'password', 'psk', 'auth', 'wrong', 'failed', 'dhcp', 'timeout']):
                    err = line.strip()
                    break
        except Exception as je:
            _wlog(f'journal read error: {je}')

        kind = _classify_wifi_failure(result.stderr + result.stdout, _wifi_log_since(t_start))
        _wlog(f'❌ FAILED after {round(time.time()-t_start,1)}s ({kind}) — EXACT ERROR: {err[:200]}')
        if kind == 'wrong_password':
            return jsonify({'ok': False, 'kind': kind, 'error': 'Wrong password — the router rejected the key'})
        if kind == 'no_connect':
            return jsonify({'ok': False, 'kind': kind, 'error': "Couldn't connect — not a password problem"})
        return jsonify({'ok': False, 'kind': kind, 'error': err or 'Could not connect'})

    except subprocess.TimeoutExpired:
        _wlog(f'❌ TIMED OUT after {round(time.time()-t_start,1)}s (nmcli did not return within 30s)')
        return jsonify({'ok': False, 'error': 'Connection timed out — check password and signal'})
    except Exception as e:
        _wlog(f'❌ EXCEPTION: {type(e).__name__}: {e}')
        return jsonify({'ok': False, 'error': str(e)})


@app.route('/api/wifi/forget', methods=['POST'])
def wifi_forget():
    """Delete a saved network profile so it can be re-added fresh (test/retry)."""
    data = request.get_json() or {}
    ssid = data.get('ssid', '')
    if not ssid:
        return jsonify({'ok': False, 'error': 'No network specified'})
    try:
        result = subprocess.run(['sudo', 'nmcli', 'con', 'delete', ssid],
                                capture_output=True, text=True, timeout=10)
        ok = result.returncode == 0
        print(f'[{_ts()}] WiFi forget: ssid="{ssid}" ok={ok} {result.stderr.strip()[:80]}')
        return jsonify({'ok': ok, 'error': '' if ok else 'Network was not saved'})
    except Exception as e:
        print(f'[{_ts()}] WiFi forget error: {e}')
        return jsonify({'ok': False, 'error': str(e)})


# ── Entry point ───────────────────────────────────────────────────────────────

if __name__ == '__main__':
    print(f'[{_ts()}] ══════════════════════════════════════')
    print(f'[{_ts()}]  LaunchTracker2D — Phase 2')
    print(f'[{_ts()}]  http://localhost:5001')
    print(f'[{_ts()}] ══════════════════════════════════════')
    app.run(host='0.0.0.0', port=5001, debug=False, threaded=True)
