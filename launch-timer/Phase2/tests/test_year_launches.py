"""Tests for the launch leaderboard's year list (server.py).
    python3 tests/test_year_launches.py

The list is saved across restarts and only replaced by a longer one (so a partial
fetch can't shrink it). After New Year that would keep last year's ~300 launches
on screen as "this year" until the new year overtook it; only this year's
launches may count or block a replacement.

server.py isn't imported (it starts the app); the functions are lifted out with ast
and run against fakes, with the clock set to a chosen date.
"""
import ast
import pathlib
import threading
import types
import unittest
from datetime import datetime as _datetime, timezone, timedelta

HERE = pathlib.Path(__file__).resolve().parent
PHASE2 = HERE.parent

_src = (PHASE2 / 'server.py').read_text()
_want = {'_this_year', '_slim_year', '_fetch_year_launches', '_refresh_all', 'api_data', 'api_launches_year'}
_nodes = []
for n in ast.parse(_src).body:
    if isinstance(n, ast.FunctionDef) and n.name in _want:
        n.decorator_list = []   # drop @app.route
        _nodes.append(n)
_code = compile(ast.Module(body=_nodes, type_ignores=[]), 'server.py', 'exec')


def clock(iso):
    """A datetime class whose now() is the given UTC time."""
    fixed = _datetime.fromisoformat(iso.replace('Z', '+00:00'))

    class FakeDatetime(_datetime):
        @classmethod
        def now(cls, tz=None):
            return fixed if tz else fixed.replace(tzinfo=None)
    return FakeDatetime


def launches(year, n, provider='SpaceX', start_day=1, field='window_start'):
    base = _datetime(year, 1, 1, tzinfo=timezone.utc) + timedelta(days=start_day - 1)
    return [{'id': f'{year}-{provider}-{i}',
             field: (base + timedelta(hours=6 * i)).strftime('%Y-%m-%dT%H:%M:%SZ'),
             'launch_service_provider': {'name': provider}} for i in range(n)]


class FakeRequests:
    """Relay and LL2 for the year list fetch."""

    def __init__(self, relay=None, pages=()):
        self.relay = relay            # list, or None = relay down
        self.pages = list(pages)      # LL2 pages: list of results, or 429

    def get(self, url, timeout=None):
        if '/api/launches/year' in url:
            if self.relay is None:
                raise ConnectionError('relay down')
            return self._resp(200, self.relay)
        page = self.pages.pop(0) if self.pages else 429
        if page == 429:
            return self._resp(429, {})
        nxt = 'https://ll2/next' if self.pages else None
        return self._resp(200, {'results': page, 'next': nxt})

    @staticmethod
    def _resp(code, body):
        def raise_for_status():
            if code >= 400:
                raise RuntimeError(code)
        return types.SimpleNamespace(status_code=code, json=lambda: body,
                                     raise_for_status=raise_for_status)


def server(now, cache_year=(), relay=None, pages=()):
    """The lifted functions, with the clock at `now` and the saved year list."""
    ns = {
        'datetime': clock(now), 'timezone': timezone, 'timedelta': timedelta,
        'time': types.SimpleNamespace(time=lambda: 1_000_000.0, sleep=lambda s: None),
        'requests': FakeRequests(relay, pages),
        'RELAY_URL': 'https://relay', 'LL2_BASE': 'https://ll2', 'LL2_TIMEOUT': 5,
        'LIFTOFF_WX_TTL': 1800,
        '_data_cache': {'launches': [], 'year_launches': list(cache_year), 'events': []},
        '_cache_lock': threading.Lock(), '_alert_state': {},
        '_refresh_in_progress': False,
        '_fetch_upcoming': lambda: [], '_apply_t0_history': lambda l: l,
        '_fetch_events': lambda: [], '_fetch_liftoff_weather': lambda: None,
        '_send_alert': lambda *a: None, '_save_cache': lambda: None, '_ts': lambda: '',
        '_is_valid': lambda l: True, '_get_weather': lambda: {}, '_load_settings': lambda: {},
        'jsonify': lambda x: x,
        'print': lambda *a, **k: None,
    }
    exec(_code, ns)
    return ns


class ThisYear(unittest.TestCase):
    def test_keeps_only_this_years_launches(self):
        ns = server('2027-01-02T12:00:00Z')
        got = ns['_this_year'](launches(2026, 3) + launches(2027, 2) + launches(2028, 1))
        self.assertEqual([l['id'][:4] for l in got], ['2027', '2027'])

    def test_uses_net_when_there_is_no_window_start(self):
        ns = server('2026-11-16T06:00:00Z')
        got = ns['_this_year'](launches(2026, 2, field='net') + [{'id': 'undated'}])
        self.assertEqual(len(got), 2)

    def test_year_is_utc(self):
        # 7 pm on Dec 31 in New York is already Jan 1 in UTC, as LL2's dates are.
        ns = server('2027-01-01T00:30:00Z')
        self.assertEqual(len(ns['_this_year'](launches(2027, 1))), 1)
        self.assertEqual(len(ns['_this_year'](launches(2026, 1, start_day=365))), 0)


class Refresh(unittest.TestCase):
    def test_new_year_list_replaces_last_years_longer_list(self):
        ns = server('2027-01-02T12:00:00Z', cache_year=launches(2026, 300),
                    relay=launches(2027, 3) + launches(2027, 2, 'CASC', start_day=5))
        ns['_refresh_all'](force_hourly=True)
        self.assertEqual(len(ns['_data_cache']['year_launches']), 5)

    def test_midyear_a_shorter_list_still_doesnt_replace_a_longer_one(self):
        ns = server('2026-11-16T06:00:00Z', cache_year=launches(2026, 273), relay=launches(2026, 100))
        ns['_refresh_all'](force_hourly=True)
        self.assertEqual(len(ns['_data_cache']['year_launches']), 273)

    def test_midyear_a_longer_list_replaces(self):
        ns = server('2026-11-16T06:00:00Z', cache_year=launches(2026, 100), relay=launches(2026, 283))
        ns['_refresh_all'](force_hourly=True)
        self.assertEqual(len(ns['_data_cache']['year_launches']), 283)

    def test_ll2_fallback_partial_new_year_list_replaces_last_year(self):
        # Relay down, LL2 gives one page then refuses: still better than last year's list.
        ns = server('2027-01-20T12:00:00Z', cache_year=launches(2026, 300),
                    relay=None, pages=[launches(2027, 40), 429])
        got = ns['_fetch_year_launches']()
        self.assertIsNotNone(got)
        self.assertEqual(len(got), 40)

    def test_ll2_fallback_partial_list_midyear_is_still_refused(self):
        ns = server('2026-11-16T06:00:00Z', cache_year=launches(2026, 273),
                    relay=None, pages=[launches(2026, 100), 429])
        self.assertIsNone(ns['_fetch_year_launches']())


class Serve(unittest.TestCase):
    def test_count_and_list_are_this_year_only(self):
        # Saved list still from last year plus the first launches of the new one.
        saved = launches(2026, 300) + launches(2027, 2) + launches(2027, 1, 'CASC', start_day=20)
        ns = server('2027-01-02T12:00:00Z', cache_year=saved)
        ns['_data_cache']['launches'] = [{'provider': 'SpaceX'}]
        out = ns['api_data']()
        self.assertEqual(out['launches'][0]['orbital_year'], 2)   # the Jan 20 one hasn't flown yet
        self.assertEqual(out['launches'][0]['agency_year'], 2)
        self.assertEqual(len(out['year_launches']), 3)            # the screen's leaderboard list
        self.assertEqual(len(ns['api_launches_year']()), 3)

    def test_midyear_nothing_changes(self):
        ns = server('2026-11-16T06:00:00Z', cache_year=launches(2026, 283))
        ns['_data_cache']['launches'] = [{'provider': 'SpaceX'}]
        out = ns['api_data']()
        self.assertEqual(len(out['year_launches']), 283)
        self.assertEqual(out['launches'][0]['orbital_year'], 283)


if __name__ == '__main__':
    unittest.main(verbosity=2)
