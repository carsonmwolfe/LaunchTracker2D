"""Tests for monitor_lib.py (outage log and router watch).
    python3 tests/test_monitor_lib.py
"""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
import monitor_lib as ml  # noqa: E402

H = 'host wpa_supplicant[728]: wlan0: '
AP = '02:00:00:00:00:44'


def j(ts, msg):
    return f'2026-11-14T{ts}-05:00 {H}{msg}'


def tries(ts_try, ts_rej):
    return [j(ts_try, f"Trying to associate with {AP} (SSID='HomeNet' freq=2437 MHz)"),
            j(ts_rej, 'CTRL-EVENT-ASSOC-REJECT bssid=00:00:00:00:00:00 status_code=16')]


def connected(ts):
    return [j(ts, f"Trying to associate with {AP} (SSID='HomeNet' freq=2437 MHz)"),
            j(ts, f'Associated with {AP}'),
            j(ts, f'CTRL-EVENT-CONNECTED - Connection to {AP} completed [id=0 id_str=]')]


class Outages(unittest.TestCase):
    def test_router_kick_back_by_itself(self):
        # Replay of a real overnight event (names and addresses changed)
        lines = [j('03:53:46.012431', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=1')]
        lines += tries('03:53:46.179083', '03:53:46.243603')
        lines += tries('03:53:46.815374', '03:53:46.884100')
        lines += tries('03:53:47.987579', '03:53:48.045955')
        lines += tries('03:54:00.998322', '03:54:01.084374')
        lines += connected('03:54:04.875000')
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        done, o = ml.track_outages(state, lines, [])
        self.assertIsNone(o)
        self.assertEqual(done, ['2026-11-14 03:53:46 → 03:54:04 (19s) | HomeNet 2.4GHz ch6 | '
                                'the router disconnected the Pi (reason 1: unspecified) | '
                                '5 tries, 4 refused (fast, 0.06–0.09s) | back by itself'])

    def test_long_outage_watchdog_and_different_mac(self):
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        lines = [j('21:41:37.000000', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=0 locally_generated=1')]
        lines += tries('21:47:00.000000', '21:47:00.350000')
        lines += tries('22:05:00.000000', '22:05:00.400000')
        lines += connected('22:20:00.000000')
        wd = ['[2026-11-14 21:49:00] offline: connecting "HomeNet" (priority 0)\n',
              '[2026-11-14 21:51:00] offline: connecting "HomeNet" (priority 0)\n',
              '[2026-11-14 22:01:00] offline: connecting "HomeNet" with PMF off\n',
              '[2026-11-14 22:02:00] offline: connecting "HomeNet" with a different MAC address\n',
              '[2026-11-14 22:03:00] still offline after 21 min: not trying for 15 min (earlier outages like this cleared after a break)\n',
              # logged once NetworkManager is done, a few seconds after wpa_supplicant's CONNECTED
              '[2026-11-14 22:20:03] connected to "HomeNet" with a different MAC address (kept until NetworkManager restarts)\n',
              '[2026-11-14 23:00:00] offline: connecting "HomeNet" (priority 0)\n']   # after: not counted
        done, o = ml.track_outages(state, lines, wd)
        self.assertEqual(len(done), 1, done)
        line = done[0]
        self.assertIn('21:41:37 → 22:20:00 (38m23s)', line)
        self.assertIn("lost the router's signal", line)
        self.assertIn('3 tries, 2 refused (slow, 0.35–0.40s)', line)
        self.assertIn('watchdog: reconnect x2; tried PMF off; tried a different MAC; 15-min break | ', line)
        self.assertTrue(line.endswith('back: the watchdog reconnected it with a different MAC address'), line)

    def test_outage_spanning_runs_shows_progress_then_closes(self):
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        run1 = [j('10:00:00.000000', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=4')] + \
            tries('10:00:05.000000', '10:00:05.300000')
        done, o = ml.track_outages(state, run1, [])
        self.assertEqual(done, [])
        self.assertTrue(ml._summary(o).startswith('since 2026-11-14 10:00:00 | HomeNet 2.4GHz ch6 | '
                                                  'the router disconnected the Pi (reason 4: inactivity) | '
                                                  '1 tries, 1 refused'), ml._summary(o))
        done, o = ml.track_outages(state, connected('10:07:00.000000'), [])
        self.assertIsNone(o)
        self.assertIn('10:00:00 → 10:07:00 (7m00s)', done[0])
        self.assertIn('2 tries, 1 refused (slow, 0.30s)', done[0])

    def test_restart_during_outage(self):
        state = {'boot_id': 'aaa', 'connected': False, 'seen': '2026-11-14T08:58:00-05:00',
                 'open': ml._new_outage('2026-11-14T08:00:00-05:00', 'lost the router\'s signal', AP, 'HomeNet', '2437')}
        lines = [j('09:00:12.000000', '').replace(H, 'host NetworkManager[600]: <info>  NetworkManager is starting')]
        lines += connected('09:00:40.000000')
        done, o = ml.track_outages(state, lines, [], 'bbb', '2026-11-14T09:02:00-05:00')
        self.assertIsNone(o)
        self.assertEqual(len(done), 2)
        self.assertIn('08:00:00 → 08:58:00 (58m00s)', done[0])    # until the last check before the restart
        self.assertTrue(done[0].endswith('still offline when the Pi restarted'), done[0])
        self.assertIn('09:00:12 → 09:00:40 (28s)', done[1])       # from NetworkManager starting
        self.assertIn('after a restart', done[1])
        self.assertEqual((state['boot_id'], state['seen']), ('bbb', '2026-11-14T09:02:00-05:00'))

    def test_first_run_after_install_is_not_a_restart(self):
        state = {}
        done, o = ml.track_outages(state, connected('09:00:40.000000'), [], 'aaa', '2026-11-14T09:02:00-05:00')
        self.assertEqual((done, o, state['boot_id']), ([], None, 'aaa'))

    def test_watchdog_lines_counted_once_across_runs(self):
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        wd = ['[2026-11-14 10:03:00] offline: connecting "HomeNet" (priority 0)',
              '[2026-11-14 10:05:00] offline: connecting "HomeNet" (priority 0)']
        ml.track_outages(state, [j('10:00:00.000000', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=4')], wd)
        wd += ['[2026-11-14 10:09:00] offline: connecting "HomeNet" (priority 0)',
               '[2026-11-14 10:09:04] connected to "HomeNet"']
        done, o = ml.track_outages(state, connected('10:09:02.000000'), wd)
        self.assertIn('watchdog: reconnect x3 | back: the watchdog reconnected it', done[0])

    def test_watchdog_line_after_power_cut_damage_is_read(self):
        # Real case: the log ended in zero bytes after a power cut; the next line was
        # written straight after them, and the log had been read before it was
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        wd = ['[2026-11-05 06:14:05]   failed: Timeout expired', '\x00' * 40]
        ml.track_outages(state, [j('16:59:59.923699', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=3 locally_generated=1')], wd)
        wd[-1] += '[2026-11-14 17:06:30] offline: connecting "HomeNet" (priority 0)'
        wd.append('[2026-11-14 17:06:35] connected to "HomeNet"')
        done, _ = ml.track_outages(state, connected('17:06:34.129772'), wd)
        self.assertIn('| watchdog: reconnect | back: the watchdog reconnected it', done[0])

    def test_firmware_switch_is_listed(self):
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        lines = [j('10:00:00.000000', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=0 locally_generated=1')]
        lines += connected('11:12:00.000000')
        wd = ['[2026-11-14 11:10:00] still offline after 70 min: switching the WiFi firmware to minimal (was standard)',
              '[2026-11-14 11:10:01] resetting the WiFi chip (to load the minimal firmware)',
              '[2026-11-14 11:11:00] offline: connecting "HomeNet" (priority 0)',
              '[2026-11-14 11:12:03] connected to "HomeNet"',
              '[2026-11-14 11:12:03]   connected on the minimal firmware: keeping it']
        done, _ = ml.track_outages(state, lines, wd)
        self.assertIn('| watchdog: switched to the minimal firmware; chip reset; reconnect | back: the watchdog reconnected it', done[0])

    def test_clock_set_backwards_shows_no_negative_duration(self):
        self.assertEqual(ml._dur(-5), '?')

    def test_pi_side_disconnect_and_wrong_password(self):
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        lines = [j('12:00:00.000000', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=3 locally_generated=1'),
                 j('12:00:05.000000', 'CTRL-EVENT-SSID-TEMP-DISABLED id=0 ssid="HomeNet" auth_failures=1 duration=10 reason=WRONG_KEY')]
        lines += connected('12:01:00.000000')
        done, _ = ml.track_outages(state, lines, [])
        self.assertIn('the Pi disconnected (WiFi screen, watchdog or a WiFi reset)', done[0])
        self.assertIn('password rejected 1x', done[0])

    def test_reconnect_requested_on_the_pi(self):
        # Real sequence (names changed): the WiFi screen re-saved the password and reconnected
        state = {'connected': True, 'last': {'bssid': AP, 'ssid': 'HomeNet', 'freq': '2437'}}
        nm = 'host NetworkManager[600]: <info>  [1794661645.1267] '
        lines = [j('08:07:24.303951', '').replace(H, nm + 'audit: op="connection-update" uuid="u" name="HomeNet" pid=1 uid=0 result="success"'),
                 j('08:07:25.126862', '').replace(H, nm + 'audit: op="connection-activate" uuid="u" name="HomeNet" pid=1 uid=0 result="success"'),
                 j('08:07:25.499281', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=3 locally_generated=1')]
        lines += connected('08:07:35.000000')
        done, _ = ml.track_outages(state, lines, [])
        self.assertIn('| reconnect requested on the Pi (WiFi screen or a command) |', done[0])

    def test_old_request_is_not_the_cause(self):
        state = {'connected': True, 'req': '2026-11-14T08:00:00.000000-05:00'}
        lines = [j('08:07:25.499281', f'CTRL-EVENT-DISCONNECTED bssid={AP} reason=3 locally_generated=1')]
        lines += connected('08:07:35.000000')
        done, _ = ml.track_outages(state, lines, [])
        self.assertIn('the Pi disconnected (WiFi screen, watchdog or a WiFi reset)', done[0])

    def test_lines_without_timestamps_are_ignored(self):
        state = {'connected': True}
        done, o = ml.track_outages(state, ['-- No entries --', 'garbage'], [])
        self.assertEqual((done, o), ([], None))


def ie(eid, payload):
    return [eid, len(payload)] + list(payload)


def rsn(akm_types, caps=0):
    body = [1, 0] + [0x00, 0x0f, 0xac, 4] + [1, 0] + [0x00, 0x0f, 0xac, 4]
    body += [len(akm_types), 0]
    for t in akm_types:
        body += [0x00, 0x0f, 0xac, t]
    body += [caps & 0xff, caps >> 8]
    return ie(48, body)


SSID_IE = ie(0, b'HomeNet')


class Routers(unittest.TestCase):
    def test_plain_wpa2(self):
        d = ml.describe(ml.parse_ies(SSID_IE + rsn([2])))
        self.assertEqual(d, 'WPA2 (PSK) | PMF off | fast roaming no | WiFi 4 or older, 20MHz')

    def test_wpa2_wpa3_transition_pmf_capable(self):
        d = ml.describe(ml.parse_ies(SSID_IE + rsn([2, 8], caps=0x80)))
        self.assertTrue(d.startswith('WPA2/WPA3 (PSK+SAE) | PMF capable'), d)

    def test_pmf_required_and_fast_roaming(self):
        info = ml.parse_ies(SSID_IE + rsn([2, 4, 6], caps=0xc0) + ie(54, [0x12, 0x34, 0x01]))
        self.assertEqual(info['pmf'], 'required')
        self.assertTrue(info['ft'])
        self.assertIn('fast roaming yes', ml.describe(info))

    def test_wifi6_width_country(self):
        ies = SSID_IE + rsn([2]) + ie(7, b'US\x04') + ie(61, [6, 0x05, 0, 0, 0, 0]) + ie(255, [35, 0, 0])
        self.assertTrue(ml.describe(ml.parse_ies(ies)).endswith('WiFi 6, 40MHz | US'))

    def test_truncated_ies_dont_crash(self):
        ml.describe(ml.parse_ies([48, 20, 1, 0, 0]))
        ml.describe(ml.parse_ies([]))

    def test_first_seen_then_quiet_then_changes(self):
        state = {}
        b = {'bssid': AP, 'ssid': 'HomeNet', 'freq': 2462, 'signal': -57, 'ies': SSID_IE + rsn([2])}
        other = {'bssid': '02:00:00:00:00:99', 'ssid': 'Neighbor', 'freq': 2437, 'signal': -80, 'ies': []}
        first = ml.watch_routers(state, [b, other], {'HomeNet'}, 'T1')
        self.assertEqual(len(first), 1)
        self.assertIn('first seen  HomeNet 02:00:00:00:00:44 2.4GHz ch11 | WPA2 (PSK)', first[0])
        b['signal'] = -61                                      # signal alone isn't a change
        self.assertEqual(ml.watch_routers(state, [b], {'HomeNet'}, 'T2'), [])
        b['freq'] = 2417                                       # the router moved channel...
        b['ies'] = SSID_IE + rsn([2, 4]) + ie(54, [1, 2, 0])   # ...and turned on fast roaming
        changed = ml.watch_routers(state, [b], {'HomeNet'}, 'T3')
        self.assertEqual(len(changed), 1)
        self.assertIn('CHANGED     HomeNet', changed[0])
        self.assertIn('2.4GHz ch11 → 2.4GHz ch2', changed[0])
        self.assertIn('fast roaming no → fast roaming yes', changed[0])


if __name__ == '__main__':
    unittest.main(verbosity=2)
