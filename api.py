import json, os, requests, time, threading
from flask import Flask, jsonify, request

app = Flask(__name__)

_cache = {}
_cache_lock = threading.Lock()
CACHE_TTL = 300  # 5 minutes

# ── T0 slip history — tracks first-seen T0 per launch ID ─────────────────────
# Stored in memory; survives as long as the process runs on DO.
# All Pis share this so DELAYED badges are universal.
_t0_history = {}
_T0_HIST_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 't0_history_relay.json')

def _load_t0_history():
    global _t0_history
    try:
        with open(_T0_HIST_FILE) as f:
            _t0_history = json.load(f)
        print(f"T0 history loaded: {len(_t0_history)} entries")
    except Exception:
        _t0_history = {}

def _save_t0_history():
    try:
        with open(_T0_HIST_FILE, 'w') as f:
            json.dump(_t0_history, f)
    except Exception as e:
        print(f"T0 history save error: {e}")

def _apply_t0_history(launches):
    """Record first-seen T0 for each launch; attach original_t0 if T0 has slipped."""
    changed = False
    cutoff = time.time() - 30 * 86400  # prune entries older than 30 days
    for l in launches:
        lid = str(l.get('id', ''))
        net = (l.get('net') or '').strip()
        if not lid or not net:
            continue
        if lid not in _t0_history:
            _t0_history[lid] = {'t0': net, 'seen': time.time()}
            changed = True
        else:
            orig = _t0_history[lid]['t0']
            if orig != net:
                l['original_t0'] = orig
    # Prune old entries
    stale = [k for k, v in _t0_history.items() if v.get('seen', 0) < cutoff]
    if stale:
        for k in stale:
            del _t0_history[k]
        changed = True
    if changed:
        _save_t0_history()
    return launches

_load_t0_history()

LL2_BASE = "https://ll.thespacedevs.com/2.3.0"
WEATHER_BASE = "https://api.open-meteo.com/v1"

DEFAULT_LAT, DEFAULT_LON = 28.5623, -80.5774  # KSC fallback

_WIND_DIRS = ['N','NNE','NE','ENE','E','ESE','SE','SSE','S','SSW','SW','WSW','W','WNW','NW','NNW']
_WMO_LABELS = {
    0:'Clear sky',1:'Mainly clear',2:'Partly cloudy',3:'Overcast',
    45:'Foggy',48:'Icy fog',51:'Light drizzle',53:'Drizzle',55:'Heavy drizzle',
    61:'Light rain',63:'Rain',65:'Heavy rain',80:'Light showers',81:'Showers',82:'Heavy showers',
    95:'Thunderstorm',96:'Thunderstorm w/ hail',99:'Thunderstorm w/ heavy hail',
}
_WMO_CONDITION = {
    0:'clear',1:'clear',2:'cloudy',3:'cloudy',45:'fog',48:'fog',
    51:'light_rain',53:'light_rain',55:'light_rain',61:'light_rain',
    63:'rain',65:'rain',80:'rain',81:'rain',82:'rain',
    95:'thunderstorm',96:'thunderstorm',99:'thunderstorm',
}

def _fetch_launches():
    try:
        r = requests.get(f"{LL2_BASE}/launches/upcoming/",
            params={'limit': 10, 'format': 'json'},
            timeout=15)
        r.raise_for_status()
        return r.json().get('results', [])
    except Exception as e:
        print(f"Launch fetch error: {e}")
        return None

_YEAR_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'year_launches_relay.json')

def _when(l):
    return l.get('window_start') or l.get('net') or ''

def _load_year():
    """This year's launches as saved by the last run, so a restart starts full."""
    try:
        with open(_YEAR_FILE) as f:
            data = json.load(f)
        if isinstance(data, list):
            _cache['year_launches'] = data
            print(f"Year launches loaded: {len(data)}")
    except Exception:
        pass

def _save_year(launches):
    try:
        tmp = _YEAR_FILE + '.tmp'
        with open(tmp, 'w') as f:
            json.dump(launches, f)
        os.replace(tmp, _YEAR_FILE)
    except Exception as e:
        print(f"Year launches save error: {e}")

_CACHE_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'relay_cache.json')
_CACHE_KEYS = ('launches', 'events', 'weather')

def _load_cache():
    """Launches, events and weather as of the last refresh, so a restart doesn't
    serve empty lists until LL2 next lets a request through."""
    try:
        with open(_CACHE_FILE) as f:
            data = json.load(f)
        for k in _CACHE_KEYS:
            if data.get(k):
                _cache[k] = data[k]
        print(f"Cache loaded: {', '.join(f'{k} {len(_cache.get(k) or [])}' for k in _CACHE_KEYS)}")
    except Exception:
        pass

def _save_cache():
    try:
        tmp = _CACHE_FILE + '.tmp'
        with open(tmp, 'w') as f:
            json.dump({k: _cache.get(k) for k in _CACHE_KEYS}, f)
        os.replace(tmp, _CACHE_FILE)
    except Exception as e:
        print(f"Cache save error: {e}")

def _fetch_year_launches(held):
    """This year's launches: the ones already held, updated from LL2.

    LL2 allows ~15 requests an hour and the year takes 3-4 pages of 100, so a full
    re-download was refused after the first page and the leaderboard stuck at 100.
    Instead fetch from a week before the newest launch already held (so recent
    results and slipped dates still update), merge by id, and never drop what's
    held because a page was refused. From empty this fills one page an hour."""
    from datetime import datetime, timedelta, timezone
    now = datetime.now(timezone.utc)
    year_start = f'{now.year}-01-01'
    held = [l for l in held if _when(l) >= year_start]
    past = [_when(l) for l in held if _when(l) <= now.strftime('%Y-%m-%dT%H:%M:%SZ')]
    start = year_start
    if past:
        start = max(year_start, (datetime.strptime(max(past)[:10], '%Y-%m-%d') - timedelta(days=7)).strftime('%Y-%m-%d'))
    url = f"{LL2_BASE}/launches/?window_start__gte={start}&limit=100&ordering=window_start&format=json"
    fetched, pages = [], 0
    while url and pages < 1:          # one page per run: see the request budget at YEAR_RETRY
        try:
            r = requests.get(url, timeout=15)
            if r.status_code == 429:
                print(f"Year launches rate limited (page {pages+1})")
                break
            r.raise_for_status()
            payload = r.json()
            fetched.extend(payload.get('results', []))
            url = payload.get('next')
            pages += 1
            if url:
                time.sleep(2)
        except Exception as e:
            print(f"Year launches error (page {pages+1}): {e}")
            break
    if not fetched:
        return None
    by_id = {l.get('id'): l for l in held}
    for l in fetched:
        by_id[l.get('id')] = l
    merged = sorted((l for l in by_id.values() if _when(l) >= year_start), key=_when)
    print(f"Year launches: {len(merged)} held ({len(fetched)} fetched from {start}, {pages} page(s))")
    return merged

def _fetch_events():
    try:
        r = requests.get(f"{LL2_BASE}/events/upcoming/",
            params={'limit': 5, 'format': 'json'}, timeout=15)
        r.raise_for_status()
        results = r.json().get('results', [])
        print(f"Events: {len(results)}")
        return results
    except Exception as e:
        print(f"Events fetch error: {e}")
        return None

def _get_pad_coords():
    """Return (lat, lon) of next upcoming launch pad, falling back to KSC."""
    for launch in (_cache.get('launches') or []):
        try:
            lat = float((launch.get('pad') or {}).get('latitude') or
                        launch.get('pad_lat') or '')
            lon = float((launch.get('pad') or {}).get('longitude') or
                        launch.get('pad_lon') or '')
            if -90 <= lat <= 90 and -180 <= lon <= 180:
                return lat, lon
        except (ValueError, TypeError):
            pass
    return DEFAULT_LAT, DEFAULT_LON

def _fetch_weather():
    """Fetch weather for the next launch pad and return normalized dict."""
    lat, lon = _get_pad_coords()
    try:
        r = requests.get(f"{WEATHER_BASE}/forecast", params={
            'latitude': lat, 'longitude': lon,
            'current': 'temperature_2m,relative_humidity_2m,precipitation,'
                       'weather_code,cloud_cover,wind_speed_10m,wind_direction_10m',
            'daily': 'sunrise,sunset',
            'temperature_unit': 'fahrenheit',
            'wind_speed_unit': 'mph',
            'timezone': 'auto',
            'forecast_days': 1,
        }, timeout=10)
        r.raise_for_status()
        data  = r.json()
        c     = data['current']
        daily = data.get('daily', {})
        wmo   = c.get('weather_code', 0)
        temp_f = round(c['temperature_2m'], 1)
        wind_deg = c.get('wind_direction_10m', 0)
        result = {
            'temp_f':      temp_f,
            'temp_c':      round((temp_f - 32) * 5 / 9, 1),
            'condition':   _WMO_CONDITION.get(wmo, 'clear'),
            'label':       _WMO_LABELS.get(wmo, f'Code {wmo}'),
            'weather_code': wmo,
            'humidity':    c.get('relative_humidity_2m', 0),
            'wind_speed':  round(c.get('wind_speed_10m', 0), 1),
            'wind_dir':    _WIND_DIRS[int((wind_deg + 11.25) / 22.5) % 16],
            'precip':      c.get('precipitation', 0),
            'cloud_cover': c.get('cloud_cover', 0),
            'sunrise':     (daily.get('sunrise') or [None])[0],
            'sunset':      (daily.get('sunset')  or [None])[0],
            'pad_lat':     lat, 'pad_lon': lon,
        }
        print(f"Weather: {result['label']}, {temp_f}°F @ {lat:.3f},{lon:.3f}")
        return result
    except Exception as e:
        print(f"Weather fetch error: {e}")
        return None

WEATHER_TTL = 900   # 15 min
YEAR_TTL    = 3600  # 1 hour
# LL2 allows 15 requests an hour. Launches every 5 min take 12, so events get one
# an hour and the year list one page an hour (or 30 min after a refusal): 14.
EVENTS_TTL  = 3600  # 1 hour
YEAR_RETRY  = 1800  # after a refused year fetch, try again in 30 min, not every refresh

# Every request calls _refresh(). Without this lock, once the cache went stale each
# of the 4 threads ran its own full refresh at the same moment, multiplying the LL2
# calls and earning 429s for all of them.
_refresh_lock = threading.Lock()

def _refresh():
    if time.time() - _cache.get('_fetched_at', 0) < CACHE_TTL:
        return
    # Another thread is refreshing: serve what's cached, unless there's nothing yet
    # (just after a start), then wait for that refresh instead of serving [].
    got = _refresh_lock.acquire(timeout=45) if not _cache.get('launches') else _refresh_lock.acquire(blocking=False)
    if not got:
        return
    try:
        if time.time() - _cache.get('_fetched_at', 0) >= CACHE_TTL:   # it may have just finished
            _do_refresh()
    finally:
        _refresh_lock.release()

def _do_refresh():
    now = time.time()
    launches = _fetch_launches()

    wx = None
    if now - _cache.get('_wx_fetched_at', 0) >= WEATHER_TTL:
        wx = _fetch_weather()

    year = None
    need_year = now - _cache.get('_year_fetched_at', 0) >= YEAR_TTL
    if need_year:
        year = _fetch_year_launches(_cache.get('year_launches', []))

    events = None
    need_events = now - _cache.get('_events_fetched_at', 0) >= EVENTS_TTL
    if need_events:
        time.sleep(3)
        events = _fetch_events()

    with _cache_lock:
        now = time.time()
        if launches:
            launches = _apply_t0_history(launches)
            _cache['launches'] = launches
        if wx:
            _cache['weather'] = wx
            _cache['_wx_fetched_at'] = now
        if year:
            _cache['year_launches'] = year
            _cache['_year_fetched_at'] = now
        elif need_year:
            _cache['_year_fetched_at'] = now - YEAR_TTL + YEAR_RETRY
        if need_events and events is not None:
            _cache['events'] = events
            _cache['_events_fetched_at'] = now
        _cache['_fetched_at'] = now
    if year:
        _save_year(year)
    _save_cache()
    print(f"Cache refreshed at {time.strftime('%H:%M:%S')}")

def _bg_refresh():
    time.sleep(10)  # startup delay — let gunicorn finish booting before hitting LL2
    while True:
        try:
            _refresh()
        except Exception as e:
            print(f"BG refresh error: {e}")
        time.sleep(60)

@app.route('/api/launches')
def launches():
    _refresh()
    return jsonify(_cache.get('launches', []))

@app.route('/api/weather')
def weather():
    _refresh()
    return jsonify(_cache.get('weather') or {})

@app.route('/api/launches/year')
def year_launches():
    _refresh()
    return jsonify(_cache.get('year_launches', []))

@app.route('/api/events')
def events_route():
    _refresh()
    return jsonify(_cache.get('events', []))

@app.route('/api/health')
def health():
    return jsonify({'ok': True, 'cached_at': _cache.get('_fetched_at', 0)})

# ── Mission Control dashboard ─────────────────────────────────────────────────

@app.route('/mission-control')
def mission_control():
    from flask import send_from_directory, Response
    mc_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'mission-control.html')
    try:
        with open(mc_path) as f:
            html = f.read()
        resp = Response(html, mimetype='text/html')
        resp.headers['Cache-Control'] = 'no-cache, no-store, must-revalidate'
        return resp
    except Exception:
        return 'Mission Control not found — run deploy.', 404

# ── Unit tracking — file-backed so state survives restarts ───────────────────

_STATE_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'relay_state.json')
_state_lock = threading.Lock()
UNIT_TTL    = 3600   # drop units not seen in 1h
CMD_TTL     = 300    # discard undelivered commands older than 5 min

def _load_state():
    try:
        with open(_STATE_FILE) as f:
            return json.load(f)
    except Exception:
        return {'units': {}, 'commands': {}, 'acks': {}, 'nicknames': {}}

def _save_state(state):
    try:
        with open(_STATE_FILE, 'w') as f:
            json.dump(state, f)
    except Exception as e:
        print(f"State save error: {e}")

@app.route('/api/unit/ping', methods=['POST'])
def unit_ping():
    data    = request.get_json() or {}
    unit_id = data.get('unit_id', 'unknown')
    now     = time.time()
    with _state_lock:
        s = _load_state()
        # Expire stale units
        s['units'] = {k: v for k, v in s['units'].items() if now - v.get('last_seen', 0) < UNIT_TTL}
        s['units'][unit_id] = {**data, 'last_seen': now}
        _save_state(s)
    return jsonify({'ok': True})

@app.route('/api/units')
def units():
    now = time.time()
    with _state_lock:
        s = _load_state()
    active = {k: v for k, v in s['units'].items() if now - v.get('last_seen', 0) < UNIT_TTL}
    return jsonify(active)

@app.route('/api/unit/<unit_id>', methods=['DELETE'])
def delete_unit(unit_id):
    with _state_lock:
        s = _load_state()
        s['units'].pop(unit_id, None)
        _save_state(s)
    return jsonify({'ok': True})

# ── Nicknames — relay-stored so they persist across browsers/devices ─────────

@app.route('/api/nicknames')
def get_nicknames():
    with _state_lock:
        s = _load_state()
    return jsonify(s.get('nicknames', {}))

@app.route('/api/nickname', methods=['POST'])
def set_nickname():
    data    = request.get_json() or {}
    unit_id = data.get('unit_id', '').strip()
    nick    = data.get('nickname', '').strip()
    if not unit_id:
        return jsonify({'ok': False, 'error': 'unit_id required'}), 400
    with _state_lock:
        s = _load_state()
        s.setdefault('nicknames', {})
        if nick:
            s['nicknames'][unit_id] = nick
        else:
            s['nicknames'].pop(unit_id, None)
        _save_state(s)
    return jsonify({'ok': True})

# ── Command queue — persisted so restarts don't drop pending commands ─────────

@app.route('/api/unit/command', methods=['POST'])
def send_command():
    data    = request.get_json() or {}
    unit_id = data.get('unit_id')
    cmd     = data.get('command')
    if not unit_id or not cmd:
        return jsonify({'ok': False, 'error': 'unit_id and command required'}), 400
    now = time.time()
    with _state_lock:
        s = _load_state()
        s['commands'].setdefault(unit_id, [])
        # Drop expired commands then append new one
        s['commands'][unit_id] = [c for c in s['commands'][unit_id] if now - c.get('queued_at', 0) < CMD_TTL]
        s['commands'][unit_id].append({'command': cmd, 'queued_at': now})
        _save_state(s)
    print(f"Command '{cmd}' queued for {unit_id}")
    return jsonify({'ok': True})

@app.route('/api/unit/commands/<unit_id>')
def get_commands(unit_id):
    now = time.time()
    with _state_lock:
        s    = _load_state()
        cmds = [c for c in s['commands'].pop(unit_id, []) if now - c.get('queued_at', 0) < CMD_TTL]
        _save_state(s)
    return jsonify(cmds)

@app.route('/api/unit/ack', methods=['POST'])
def unit_ack():
    data    = request.get_json() or {}
    unit_id = data.get('unit_id')
    cmd     = data.get('command')
    if unit_id and cmd:
        with _state_lock:
            s = _load_state()
            s['acks'].setdefault(unit_id, []).append({'command': cmd, 'ts': time.time()})
            _save_state(s)
    return jsonify({'ok': True})

@app.route('/api/unit/acks/<unit_id>')
def get_acks(unit_id):
    with _state_lock:
        s    = _load_state()
        acks = s['acks'].pop(unit_id, [])
        _save_state(s)
    return jsonify(acks)

@app.after_request
def add_cors(r):
    r.headers['Access-Control-Allow-Origin'] = '*'
    r.headers['Access-Control-Allow-Headers'] = 'Content-Type'
    r.headers['Access-Control-Allow-Methods'] = 'GET, POST, OPTIONS'
    return r

_load_year()
_load_cache()
threading.Thread(target=_bg_refresh, daemon=True).start()

if __name__ == '__main__':
    app.run(host='0.0.0.0', port=5000)
