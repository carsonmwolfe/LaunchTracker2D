"""Outage log and router watch for monitor.sh (the field logger).

    python3 monitor_lib.py outages <state.json> <outages.log> <outage_now.txt> <watchdog.log> <boot_id>
        reads this run's NetworkManager/wpa_supplicant journal lines (short-iso-precise)
        on stdin; writes one plain line per WiFi outage when it ends, and the outage
        in progress (if any) to outage_now.txt
    python3 monitor_lib.py routers <state.json> <routers.log> <ssid>...
        reads what wpa_supplicant knows about nearby access points (D-Bus, via busctl)
        and logs each saved network's router the first time it's seen and whenever
        its channel or security settings change

Why: on 2026-10-29 a field unit's router restarted and the Pi couldn't rejoin it
for a week. What the router changed when it came back (channel, security) and how
each attempt failed weren't recorded anywhere that survived. Both are now.
"""
import json
import os
import re
import subprocess
import sys
from datetime import datetime

# ── Outages ───────────────────────────────────────────────────────────────────

# 802.11 reason codes a router sends when it drops a client (the common ones)
REASONS = {
    0: 'no reason given', 1: 'unspecified', 2: 'previous authentication no longer valid',
    3: 'router leaving or restarting its WiFi', 4: 'inactivity', 5: 'router has too many clients',
    6: 'not authenticated', 7: 'not associated', 8: 'leaving', 9: 'not authenticated',
    15: 'key handshake timed out', 16: 'group key update timed out', 23: '802.1X failure',
    34: 'too many lost frames',
}
FAST_REFUSAL_MS = 150   # refused this quickly: the Pi's own chip (busy scanning), not the router
CONNECT_GRACE = 60      # the watchdog logs its reconnect once NetworkManager is done (after DHCP)

_TS = re.compile(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?[+-]\d\d:?\d\d)\s')
_WD = re.compile(r'^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] (.*)')
# NetworkManager was asked to change the connection (the WiFi screen, the watchdog or a command)
_REQ = re.compile(r'audit: op="(connection-activate|connection-deactivate|device-disconnect|radio-control|networking-control)"')
REQUESTED = 'reconnect requested on the Pi (WiFi screen or a command)'


def _ts(s):
    return datetime.fromisoformat(s)


def _short(t):
    return t.strftime('%Y-%m-%d %H:%M:%S')


def _dur(sec):
    sec = int(round(sec))
    if sec < 0:                       # the clock was set in between (no clock battery)
        return '?'
    if sec < 120:
        return f'{sec}s'
    if sec < 3600:
        return f'{sec // 60}m{sec % 60:02d}s'
    return f'{sec // 3600}h{(sec % 3600) // 60:02d}m'


def _band(freq):
    try:
        f = int(freq)
    except (TypeError, ValueError):
        return ''
    if 2400 <= f < 2500:
        return f'2.4GHz ch{(f - 2407) // 5 if f != 2484 else 14}'
    if 5000 <= f < 5900:
        return f'5GHz ch{(f - 5000) // 5}'
    return f'{f}MHz'


def _cause(reason, local):
    if local:
        if reason in (0, 4, 34):
            return "lost the router's signal"
        return 'the Pi disconnected (WiFi screen, watchdog or a WiFi reset)'
    text = REASONS.get(reason, 'reason not listed')
    return f'the router disconnected the Pi (reason {reason}: {text})'


def _new_outage(start, cause, bssid='', ssid='', freq=''):
    return {'start': start, 'cause': cause, 'bssid': bssid, 'ssid': ssid, 'freq': freq,
            'tries': 0, 'refused': 0, 'ref_min': None, 'ref_max': None, 'wrong_key': 0,
            'watchdog': {}}


def _summary(o, end=None, how=''):
    t0 = _ts(o['start'])
    if end:
        when = f"{_short(t0)} → {_ts(end).strftime('%H:%M:%S') if _ts(end).date() == t0.date() else _short(_ts(end))} ({_dur((_ts(end) - t0).total_seconds())})"
    else:
        when = f'since {_short(t0)}'
    net = ' '.join(x for x in (o.get('ssid') or '', _band(o.get('freq'))) if x)
    parts = [when, net or 'network unknown', o['cause']]
    if o['tries']:
        p = f"{o['tries']} tries"
        if o['refused']:
            lo, hi = o['ref_min'] / 1000, o['ref_max'] / 1000
            speed = 'fast' if o['ref_max'] < FAST_REFUSAL_MS else 'slow'
            span = f'{lo:.2f}s' if lo == hi else f'{lo:.2f}–{hi:.2f}s'
            p += f", {o['refused']} refused ({speed}, {span})"
        if o['wrong_key']:
            p += f", password rejected {o['wrong_key']}x"
        parts.append(p)
    acts = [f'{a} x{n}' if n > 1 else a for a, n in o['watchdog'].items() if not a.startswith('connected')]
    if acts:
        parts.append('watchdog: ' + '; '.join(acts))
    if how:
        parts.append(how)
    return ' | '.join(parts)


def _watchdog_action(msg):
    """Short form of a watchdog log line worth listing, or None."""
    if msg.startswith('offline: connecting'):
        if ' with PMF off' in msg:
            return 'tried PMF off'
        if ' with a different MAC address' in msg:
            return 'tried a different MAC'
        return 'reconnect'
    m = re.match(r'connected to ".*"( with (.*?))?( \(kept.*)?$', msg)
    if m:
        return f'connected with {m.group(2)}' if m.group(2) else 'connected'
    if msg.startswith('switching WiFi off'):
        return 'WiFi off/on'
    if msg.startswith('resetting the WiFi chip'):
        return 'chip reset'
    m = re.search(r'switching the WiFi firmware to (\w+)', msg)
    if m:
        return f'switched to the {m.group(1)} firmware'
    m = re.search(r'not trying for (\d+) min', msg)
    if m:
        return f'{m.group(1)}-min break'
    return None


def track_outages(state, journal_lines, watchdog_lines, boot_id=None, now=None):
    """Update state with this run's journal lines and the watchdog log.
    Returns (finished outage lines, open outage or None)."""
    done = []
    o = state.get('open')
    pending = state.get('pending')
    wd = _watchdog_new(watchdog_lines, state)
    # A restart ends the outage in progress (the journal from before it is gone),
    # and the new boot starts disconnected. Times before and after a restart can
    # come from different clocks (no clock battery), so each side uses its own.
    if boot_id and state.get('boot_id') != boot_id:
        if 'boot_id' in state:                      # not the first run after install
            if o:
                done.append(_summary(o, state.get('seen') or o['start'], 'still offline when the Pi restarted'))
            first = next((m.group(1) for m in map(_TS.match, journal_lines) if m), None)
            o = _new_outage(first or now, 'after a restart')
            state['connected'] = False
            pending = None
        state['boot_id'] = boot_id
    for line in journal_lines:
        m = _TS.match(line)
        if not m:
            continue
        ts = m.group(1)
        if 'Trying to associate with' in line:
            mm = re.search(r'with ([0-9a-f:]{17}) \(SSID=\'(.*)\' freq=(\d+) MHz\)', line)
            pending = ts
            if o is not None:
                o['tries'] += 1
                if mm:
                    o['bssid'], o['ssid'], o['freq'] = mm.group(1), mm.group(2), mm.group(3)
            elif mm:
                state['last'] = {'bssid': mm.group(1), 'ssid': mm.group(2), 'freq': mm.group(3)}
        elif 'CTRL-EVENT-ASSOC-REJECT' in line:
            if o is not None and pending:
                ms = int((_ts(ts) - _ts(pending)).total_seconds() * 1000)
                o['refused'] += 1
                o['ref_min'] = ms if o['ref_min'] is None else min(o['ref_min'], ms)
                o['ref_max'] = ms if o['ref_max'] is None else max(o['ref_max'], ms)
            pending = None
        elif 'reason=WRONG_KEY' in line:
            if o is not None:
                o['wrong_key'] += 1
        elif 'CTRL-EVENT-DISCONNECTED' in line:
            if o is None:
                mm = re.search(r'bssid=([0-9a-f:]{17}) reason=(\d+)', line)
                reason = int(mm.group(2)) if mm else 0
                local = 'locally_generated=1' in line
                req = state.get('req')
                if local and req and 0 <= (_ts(ts) - _ts(req)).total_seconds() <= 5:
                    cause = REQUESTED
                else:
                    cause = _cause(reason, local)
                last = state.get('last') or {}
                o = _new_outage(ts, cause, last.get('bssid', ''), last.get('ssid', ''), last.get('freq', ''))
            state['connected'] = False
        elif 'CTRL-EVENT-CONNECTED' in line:
            if o is not None:
                _take(o, wd, ts)
                conn = [a for a in o['watchdog'] if a.startswith('connected')]
                if conn:
                    how = 'back: the watchdog reconnected it' + conn[-1][len('connected'):]
                elif o['watchdog']:
                    how = 'back after the watchdog stepped in'
                else:
                    how = 'back by itself'
                done.append(_summary(o, ts, how))
                state['last'] = {'bssid': o['bssid'], 'ssid': o['ssid'], 'freq': o['freq']}
                o = None
            state['connected'] = True
        elif _REQ.search(line):
            state['req'] = ts
    if o is not None:
        _take(o, wd, None)
    state['open'] = o
    state['pending'] = pending
    if now:
        state['seen'] = now
    return done, o


def _watchdog_new(lines, state):
    """[(time, action)] from the watchdog log lines written since the last run. Found
    by the last line read rather than by time, because the clock can jump back."""
    # A power cut can leave a run of zero bytes at the end of the log, with the
    # next line written straight after them
    lines = [l for l in (x.replace('\x00', '') for x in lines) if l.strip()]
    start = 0
    last = state.get('wd_last')
    if last:
        for i in range(len(lines) - 1, -1, -1):
            if lines[i] == last:
                start = i + 1
                break
    out = []
    for line in lines[start:]:
        m = _WD.match(line)
        a = m and _watchdog_action(m.group(2))
        if a:
            out.append((datetime.strptime(m.group(1), '%Y-%m-%d %H:%M:%S'), a))
    if lines:
        state['wd_last'] = lines[-1]
    return out


def _take(o, wd, end):
    """Move the watchdog actions logged during outage o (up to end) from wd into o's counts."""
    t0 = _ts(o['start']).replace(tzinfo=None, microsecond=0)
    t1 = _ts(end).replace(tzinfo=None) if end else None
    rest = []
    for t, a in wd:
        grace = CONNECT_GRACE if a.startswith('connected') else 0
        if t >= t0 and (t1 is None or (t - t1).total_seconds() <= grace):
            o['watchdog'][a] = o['watchdog'].get(a, 0) + 1
        else:
            rest.append((t, a))
    wd[:] = rest


# ── Router watch ──────────────────────────────────────────────────────────────

AKMS = {1: '802.1X', 2: 'PSK', 3: 'FT-802.1X', 4: 'FT-PSK', 5: '802.1X-SHA256', 6: 'PSK-SHA256',
        8: 'SAE', 9: 'FT-SAE', 18: 'OWE', 24: 'SAE-EXT', 25: 'FT-SAE-EXT'}


def parse_ies(ies):
    """What a router advertises, from its raw information elements (list of ints)."""
    info = {'akms': [], 'pmf': 'off', 'ft': False, 'wpa3_h2e': False, 'gen': 'WiFi 4 or older',
            'width': 20, 'country': '', 'wpa1': False, 'wps': False}
    b, i, gen = bytes(ies), 0, 0
    while i + 2 <= len(b):
        eid, ln = b[i], b[i + 1]
        d = b[i + 2:i + 2 + ln]
        i += 2 + ln
        if len(d) < ln:
            break
        if eid == 48 and ln >= 2:                       # RSN
            p = 2 + 4                                   # version, group cipher
            if p + 2 <= ln:
                n = int.from_bytes(d[p:p + 2], 'little'); p += 2 + 4 * n
            if p + 2 <= ln:
                n = int.from_bytes(d[p:p + 2], 'little'); p += 2
                for k in range(n):
                    s = d[p + 4 * k:p + 4 * k + 4]
                    if len(s) == 4 and s[:3] == b'\x00\x0f\xac':
                        info['akms'].append(AKMS.get(s[3], f'AKM{s[3]}'))
                p += 4 * n
            if p + 2 <= ln:
                caps = int.from_bytes(d[p:p + 2], 'little')
                info['pmf'] = 'required' if caps & 0x40 else ('capable' if caps & 0x80 else 'off')
        elif eid == 54:                                  # Mobility Domain: 802.11r
            info['ft'] = True
        elif eid == 244 and ln >= 1:                     # RSNXE
            info['wpa3_h2e'] = bool(d[0] & 0x20)
        elif eid == 7 and ln >= 2:
            info['country'] = d[:2].decode('ascii', 'replace')
        elif eid == 61 and ln >= 2:                      # HT operation
            gen = max(gen, 4)
            if d[1] & 0x03 in (1, 3):
                info['width'] = max(info['width'], 40)
        elif eid == 191:                                 # VHT capabilities
            gen = max(gen, 5)
        elif eid == 192 and ln >= 1 and d[0] >= 1:       # VHT operation: 80+ MHz
            info['width'] = max(info['width'], 80)
        elif eid == 255 and ln >= 1:
            if d[0] == 35:
                gen = max(gen, 6)                        # HE
            elif d[0] == 108:
                gen = max(gen, 7)                        # EHT
        elif eid == 221 and ln >= 4:
            if d[:4] == b'\x00\x50\xf2\x01':
                info['wpa1'] = True
            elif d[:4] == b'\x00\x50\xf2\x04':
                info['wps'] = True
    info['ft'] = info['ft'] or any(a.startswith('FT-') for a in info['akms'])
    info['gen'] = {4: 'WiFi 4', 5: 'WiFi 5', 6: 'WiFi 6', 7: 'WiFi 7'}.get(gen, 'WiFi 4 or older')
    return info


def describe(info):
    a = info['akms']
    if any(x.startswith('SAE') or x.startswith('FT-SAE') for x in a) and any('PSK' in x for x in a):
        sec = 'WPA2/WPA3'
    elif any(x.startswith('SAE') for x in a):
        sec = 'WPA3'
    elif a:
        sec = 'WPA2'
    else:
        sec = 'open or WEP'
    if info['wpa1']:
        sec = 'WPA1+' + sec
    keys = '+'.join(a) if a else '-'
    return (f"{sec} ({keys}) | PMF {info['pmf']} | fast roaming {'yes' if info['ft'] else 'no'} | "
            f"{info['gen']}, {info['width']}MHz" + (f" | {info['country']}" if info['country'] else ''))


def _busctl(*args):
    out = subprocess.run(['busctl', '--json=short', *args], capture_output=True, text=True, timeout=5)
    return json.loads(out.stdout)['data'] if out.returncode == 0 and out.stdout else None


def read_bsses():
    """[{bssid, ssid, freq, signal, ies}] for the access points wpa_supplicant knows."""
    svc = 'fi.w1.wpa_supplicant1'
    iface = _busctl('call', svc, '/fi/w1/wpa_supplicant1', svc, 'GetInterface', 's', 'wlan0')
    if not iface:
        return []
    paths = _busctl('get-property', svc, iface[0], svc + '.Interface', 'BSSs') or []
    out = []
    for p in paths:
        props = _busctl('call', svc, p, 'org.freedesktop.DBus.Properties', 'GetAll', 's', svc + '.BSS')
        if not props:
            continue
        pr = props[0]
        val = lambda k, d=None: pr.get(k, {}).get('data', d)
        out.append({'bssid': ':'.join(f'{x:02x}' for x in val('BSSID', [])),
                    'ssid': bytes(val('SSID', [])).decode('utf-8', 'replace'),
                    'freq': val('Frequency', 0), 'signal': val('Signal', 0), 'ies': val('IEs', [])})
    return out


def watch_routers(state, bsses, saved_ssids, now):
    """Log lines for saved networks' routers seen for the first time or changed."""
    lines = []
    for b in bsses:
        if b['ssid'] not in saved_ssids:
            continue
        desc = describe(parse_ies(b['ies']))
        fp = f"{_band(b['freq'])} | {desc}"
        prev = state.get(b['bssid'])
        if prev is None:
            lines.append(f"{now} first seen  {b['ssid']} {b['bssid']} {fp} | signal {b['signal']}dBm")
        elif prev != fp:
            keys = ['band', 'security', 'pmf', 'roaming', 'generation', 'country']
            old = dict(zip(keys, prev.split(' | ')))
            new = dict(zip(keys, fp.split(' | ')))
            what = [f'{old.get(k)} → {new.get(k)}' for k in new if old.get(k) != new.get(k)]
            lines.append(f"{now} CHANGED     {b['ssid']} {b['bssid']} {' ; '.join(what)} | now: {fp}")
        state[b['bssid']] = fp
    return lines


# ── CLI ───────────────────────────────────────────────────────────────────────

OUTAGES_HEADER = ('# WiFi outages, one line each: start → end (length) | network | what caused it | '
                  'tries to rejoin (refused fast = turned down by the Pi\'s own WiFi chip; slow = waited '
                  'for the router and gave up) | what the watchdog did | how it came back')
ROUTERS_HEADER = '# Routers of the saved networks: first sighting, then any change to channel or security settings'


def _append(path, lines, header):
    if not lines:
        return
    try:
        new = os.path.getsize(path) == 0
    except OSError:
        new = True
    with open(path, 'a') as f:
        f.write(''.join(l + '\n' for l in ([header] if new else []) + lines))


def _load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def _save(path, data):
    with open(path + '.tmp', 'w') as f:
        json.dump(data, f)
    os.replace(path + '.tmp', path)


def main(argv):
    if argv[1] == 'outages':
        state_p, log_p, now_p, wd_p, boot_id = argv[2:7]
        state = _load(state_p)
        try:
            with open(wd_p, errors='replace') as f:   # the watchdog keeps it under 2000 lines
                wd = f.read().splitlines()
        except OSError:
            wd = []
        done, o = track_outages(state, sys.stdin.read().splitlines(), wd, boot_id,
                                datetime.now().astimezone().isoformat(timespec='seconds'))
        _append(log_p, done, OUTAGES_HEADER)
        with open(now_p, 'w') as f:
            f.write(_summary(o) + '\n' if o else '')
        _save(state_p, state)
    elif argv[1] == 'routers':
        state_p, log_p, ssids = argv[2], argv[3], set(argv[4:])
        state = _load(state_p)
        lines = watch_routers(state, read_bsses(), ssids, datetime.now().strftime('%Y-%m-%d %H:%M:%S'))
        _append(log_p, lines, ROUTERS_HEADER)
        _save(state_p, state)


if __name__ == '__main__':
    main(sys.argv)
