"""Tests for the relay's year-launch cache and refresh lock (api.py).
    python3 test_api.py

api.py is imported with its background refresh thread kept from starting, and
requests.get / time.sleep replaced by a fake LL2 that serves pages of launches
and can refuse (429).
"""
import json
import os
import tempfile
import threading
import time
import types
import unittest
from datetime import datetime, timedelta, timezone

_RealThread = threading.Thread
class _NoStart(_RealThread):
    def start(self):
        pass
threading.Thread = _NoStart
import api                                       # noqa: E402
threading.Thread = _RealThread

NOW = datetime.now(timezone.utc)
REAL_SLEEP = time.sleep          # the tests swap api.time.sleep (the same module) for a no-op
YEAR = NOW.year


def launch(i, days_into_year, status='Success'):
    when = datetime(YEAR, 1, 1, 12, tzinfo=timezone.utc) + timedelta(days=days_into_year)
    return {'id': f'L{i}', 'window_start': when.strftime('%Y-%m-%dT%H:%M:%SZ'), 'status': {'abbrev': status}}


class FakeLL2:
    """LL2's /launches/ list: window_start__gte filter, pages of 100, optional 429s."""
    def __init__(self, launches):
        self.launches = sorted(launches, key=lambda l: l['window_start'])
        self.urls = []
        self.refuse_from = None          # refuse this request number (1-based) and later
        self.delay = 0

    def get(self, url, timeout=None, params=None):
        self.urls.append(url)
        time.sleep(self.delay)
        n = len(self.urls)
        if self.refuse_from and n >= self.refuse_from:
            return types.SimpleNamespace(status_code=429, raise_for_status=lambda: None, json=lambda: {})
        q = dict(p.split('=', 1) for p in url.split('?', 1)[1].split('&'))
        gte, offset = q['window_start__gte'], int(q.get('offset', 0))
        rows = [l for l in self.launches if l['window_start'] >= gte]
        page = rows[offset:offset + 100]
        nxt = None
        if offset + 100 < len(rows):
            nxt = url.split('&offset=')[0] + f'&offset={offset + 100}'
        payload = {'count': len(rows), 'next': nxt, 'results': [dict(l) for l in page]}
        return types.SimpleNamespace(status_code=200, raise_for_status=lambda: None, json=lambda: payload)


class YearLaunches(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        api._YEAR_FILE = os.path.join(self.tmp, 'year.json')
        api._CACHE_FILE = os.path.join(self.tmp, 'cache.json')
        api._cache.clear()
        self._get, self._sleep = api.requests.get, api.time.sleep
        api.time.sleep = lambda s: None
        # 330 launches spread over the year so far; the newest is 3 days ago.
        span = (NOW - datetime(YEAR, 1, 1, tzinfo=timezone.utc)).days - 3
        self.ll2 = FakeLL2([launch(i, i * span // 329) for i in range(330)])
        api.requests.get = self.ll2.get

    def tearDown(self):
        api.requests.get, api.time.sleep = self._get, self._sleep

    def test_refused_second_page_still_keeps_the_first(self):
        self.ll2.refuse_from = 2
        got = api._fetch_year_launches([])
        self.assertEqual(len(got), 100)
        self.assertIn(f'window_start__gte={YEAR}-01-01', self.ll2.urls[0])

    def test_fills_up_hour_by_hour_and_never_shrinks(self):
        held, sizes = [], []
        for hour in range(6):
            self.ll2.urls.clear(); self.ll2.refuse_from = 2      # one page an hour gets through
            got = api._fetch_year_launches(held)
            if got:
                held = got
            sizes.append(len(held))
        self.assertEqual(sizes, sorted(sizes))                     # never shrinks
        self.assertEqual(len(held), 330)                           # the whole year in the end
        self.assertEqual(len({l['id'] for l in held}), 330)        # no duplicates

    def test_later_fetches_start_a_week_before_the_newest_held(self):
        held = api._fetch_year_launches([])
        newest = max(l['window_start'] for l in held)
        self.ll2.urls.clear()
        api._fetch_year_launches(held)
        start = (datetime.strptime(newest[:10], '%Y-%m-%d') - timedelta(days=7)).strftime('%Y-%m-%d')
        self.assertIn(f'window_start__gte={start}', self.ll2.urls[0])

    def test_updated_launch_replaces_the_held_copy(self):
        held = api._fetch_year_launches([])
        last = held[-1]['id']
        for l in self.ll2.launches:
            if l['id'] == last:
                l['status'] = {'abbrev': 'Failure'}
        got = api._fetch_year_launches(held)
        self.assertEqual([l['status']['abbrev'] for l in got if l['id'] == last], ['Failure'])

    def test_everything_refused_returns_none(self):
        self.ll2.refuse_from = 1
        self.assertIsNone(api._fetch_year_launches([launch(1, 5)]))

    def test_last_years_launches_are_dropped(self):
        old = {'id': 'OLD', 'window_start': f'{YEAR - 1}-12-30T10:00:00Z'}
        got = api._fetch_year_launches([old])
        self.assertNotIn('OLD', {l['id'] for l in got})
        self.assertIn(f'window_start__gte={YEAR}-01-01', self.ll2.urls[0])

    def test_start_is_never_before_new_year(self):
        api._fetch_year_launches([launch(1, 2)])                   # newest held: Jan 3
        self.assertIn(f'window_start__gte={YEAR}-01-01', self.ll2.urls[0])

    def test_one_request_per_run(self):
        # LL2 allows 15 an hour and launches take 12 of them (see YEAR_RETRY).
        api._fetch_year_launches([])
        self.assertEqual(len(self.ll2.urls), 1)
        self.assertEqual(api.EVENTS_TTL, 3600)

    def test_saved_and_loaded_across_a_restart(self):
        held = api._fetch_year_launches([])
        api._save_year(held)
        api._cache.clear()
        api._load_year()
        self.assertEqual(len(api._cache['year_launches']), len(held))
        self.assertFalse(os.path.exists(api._YEAR_FILE + '.tmp'))


class Refresh(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        api._YEAR_FILE = os.path.join(self.tmp, 'year.json')
        api._T0_HIST_FILE = os.path.join(self.tmp, 't0.json')
        api._CACHE_FILE = os.path.join(self.tmp, 'cache.json')
        api._cache.clear()
        self.saved = {k: getattr(api, k) for k in ('_fetch_launches', '_fetch_weather', '_fetch_events', '_fetch_year_launches')}
        self.calls = []
        self.year_result = [launch(1, 3)]
        def slow_launches():
            self.calls.append('launches'); REAL_SLEEP(0.3); return [{'id': 'U1', 'net': '2099-01-01T00:00:00Z'}]
        api._fetch_launches = slow_launches
        api._fetch_weather = lambda: None
        api._fetch_events = lambda: []
        api._fetch_year_launches = lambda held: (self.calls.append('year'), self.year_result)[1]
        self._sleep = api.time.sleep
        api.time.sleep = lambda s: None

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(api, k, v)
        api.time.sleep = self._sleep

    def test_concurrent_requests_refresh_once(self):
        api._cache['_fetched_at'] = 1                              # stale, but something cached
        ts = [_RealThread(target=api._refresh) for _ in range(4)]
        for t in ts: t.start()
        for t in ts: t.join()
        self.assertEqual(self.calls.count('launches'), 1)

    def test_first_ever_request_waits_for_data(self):
        out = []
        ts = [_RealThread(target=lambda: (api._refresh(), out.append(len(api._cache.get('launches', []))))) for _ in range(3)]
        for t in ts: t.start()
        for t in ts: t.join()
        self.assertEqual(out, [1, 1, 1])                           # nobody got an empty list
        self.assertEqual(self.calls.count('launches'), 1)

    def test_year_saved_after_a_good_fetch(self):
        api._refresh()
        with open(api._YEAR_FILE) as f:
            self.assertEqual(len(json.load(f)), 1)

    def test_launches_events_weather_survive_a_restart(self):
        api._fetch_events = lambda: [{'id': 'E1'}]
        api._fetch_weather = lambda: {'temp_f': 70}
        api._refresh()
        api._cache.clear()
        api._load_cache()
        self.assertEqual([l['id'] for l in api._cache['launches']], ['U1'])
        self.assertEqual(api._cache['events'], [{'id': 'E1'}])
        self.assertEqual(api._cache['weather'], {'temp_f': 70})
        self.assertFalse(os.path.exists(api._CACHE_FILE + '.tmp'))

    def test_restart_with_saved_launches_serves_them_without_waiting(self):
        api._cache['launches'] = [{'id': 'old'}]                  # loaded from disk, never refreshed
        api._fetch_launches = lambda: (REAL_SLEEP(0.5), [{'id': 'new', 'net': '2099-01-01T00:00:00Z'}])[1]
        busy = _RealThread(target=api._refresh); busy.start(); REAL_SLEEP(0.1)
        t0 = time.time(); api._refresh(); waited = time.time() - t0
        busy.join()
        self.assertLess(waited, 0.3)                               # didn't wait for the other refresh

    def test_refused_year_fetch_keeps_the_list_and_retries_in_30_min(self):
        api._cache['year_launches'] = [launch(i, i) for i in range(150)]
        self.year_result = None
        before = time.time()
        api._refresh()
        self.assertEqual(len(api._cache['year_launches']), 150)
        due_in = api._cache['_year_fetched_at'] + api.YEAR_TTL - before
        self.assertAlmostEqual(due_in, api.YEAR_RETRY, delta=5)
        self.assertFalse(os.path.exists(api._YEAR_FILE))


if __name__ == '__main__':
    unittest.main(verbosity=2)
