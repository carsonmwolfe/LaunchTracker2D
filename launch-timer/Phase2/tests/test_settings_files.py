"""Tests for saving settings so a power cut can't lose them (server.py).
    python3 tests/test_settings_files.py

A power cut in the middle of a save used to be able to leave settings.json empty or
half-written; the app then quietly fell back to the defaults (Cape site, default
brightness and time zone). Now both copies are written with temp file + rename, and
a damaged main file is read from (and repaired by) the backup copy.

server.py isn't imported (it starts the app); the functions are lifted out with ast.
"""
import ast
import json
import os
import pathlib
import tempfile
import threading
import unittest

HERE = pathlib.Path(__file__).resolve().parent
PHASE2 = HERE.parent
_src = (PHASE2 / 'server.py').read_text()
_want = {'_read_settings_file', '_load_settings', '_save_settings', '_write_atomic',
         '_save_t0_history', 'index'}
_nodes = []
for n in ast.parse(_src).body:
    if isinstance(n, ast.FunctionDef) and n.name in _want:
        n.decorator_list = []
        _nodes.append(n)
_code = compile(ast.Module(body=_nodes, type_ignores=[]), 'server.py', 'exec')


def world(d):
    g = {'json': json, 'os': os, 'threading': threading, '_write_lock': threading.Lock(),
         'SETTINGS_FILE': os.path.join(d, 'settings.json'),
         'SETTINGS_BACKUP': os.path.join(d, 'settings.json.bak'),
         'T0_HIST_FILE': os.path.join(d, 't0.json'),
         'BASE_DIR': d, 'logs': [],
         'redirect': lambda url: ('redirect', url),
         'send_from_directory': lambda *a: ('page',)}
    g['_ts'] = lambda: 'ts'
    g['print'] = lambda *a, **k: g['logs'].append(' '.join(map(str, a)))
    exec(_code, g)
    return g


MINE = {'site': 'vandenberg', 'brightness': 70, 'time_format': 'arizona', 'screen_mode': 'auto'}


class SettingsFiles(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name
        self.g = world(self.d)
        self.main = self.g['SETTINGS_FILE']
        self.bak = self.g['SETTINGS_BACKUP']

    def tearDown(self):
        self.tmp.cleanup()

    def read(self, p):
        with open(p) as f:
            return json.load(f)

    def test_save_writes_both_copies(self):
        self.assertTrue(self.g['_save_settings'](MINE))
        self.assertEqual(self.read(self.main), MINE)
        self.assertEqual(self.read(self.bak), MINE)
        self.assertEqual([f for f in os.listdir(self.d) if f.endswith('.tmp')], [])

    def test_empty_main_file_uses_backup_and_repairs_it(self):
        self.g['_save_settings'](MINE)
        open(self.main, 'w').close()           # what a cut mid-save could leave
        s = self.g['_load_settings']()
        self.assertEqual(s['site'], 'vandenberg')
        self.assertEqual(s['time_format'], 'arizona')
        self.assertEqual(self.read(self.main), MINE, 'main file repaired from the backup')
        self.assertTrue(any('backup copy' in l for l in self.g['logs']))

    def test_half_written_main_file_uses_backup(self):
        self.g['_save_settings'](MINE)
        with open(self.main, 'w') as f:
            f.write(json.dumps(MINE)[:20])
        self.assertEqual(self.g['_load_settings']()['brightness'], 70)

    def test_zero_bytes_garbage_main_file_uses_backup(self):
        self.g['_save_settings'](MINE)
        with open(self.main, 'wb') as f:
            f.write(b'\x00' * 64)              # blocks allocated but never written
        self.assertEqual(self.g['_load_settings']()['site'], 'vandenberg')

    def test_missing_main_file_uses_backup(self):
        self.g['_save_settings'](MINE)
        os.remove(self.main)
        self.assertEqual(self.g['_load_settings']()['site'], 'vandenberg')
        self.assertTrue(os.path.exists(self.main))

    def test_good_main_file_is_preferred_over_backup(self):
        self.g['_save_settings'](MINE)
        with open(self.main, 'w') as f:
            json.dump(dict(MINE, brightness=55), f)
        self.assertEqual(self.g['_load_settings']()['brightness'], 55)
        self.assertEqual(self.g['logs'], [])

    def test_both_bad_gives_defaults(self):
        open(self.main, 'w').close()
        open(self.bak, 'w').close()
        s = self.g['_load_settings']()
        self.assertEqual(s['site'], 'cape')
        self.assertEqual(s['screen_mode'], 'auto')

    def test_not_a_dict_counts_as_damaged(self):
        self.g['_save_settings'](MINE)
        with open(self.main, 'w') as f:
            f.write('[1, 2]')
        self.assertEqual(self.g['_load_settings']()['site'], 'vandenberg')

    def test_legacy_fields_still_mapped_from_backup(self):
        with open(self.bak, 'w') as f:
            json.dump({'site': 'cape', 'display_mode': 'night'}, f)
        self.assertEqual(self.g['_load_settings']()['screen_mode'], 'sleep')

    def test_failed_write_keeps_old_file(self):
        self.g['_save_settings'](MINE)
        bad = {'site': object()}               # json.dumps fails before anything is written
        self.assertFalse(self.g['_save_settings'](bad))
        self.assertEqual(self.read(self.main), MINE)
        self.assertEqual(self.read(self.bak), MINE)

    def test_index_first_start_goes_to_setup(self):
        self.assertEqual(self.g['index'](), ('redirect', '/settings?setup=1'))
        self.assertEqual(self.g['index'](), ('page',), 'defaults were saved, so not again')

    def test_index_with_damaged_main_and_good_backup_shows_the_page(self):
        self.g['_save_settings'](MINE)
        open(self.main, 'w').close()
        self.assertEqual(self.g['index'](), ('page',))

    def test_t0_history_written_whole(self):
        self.g['_save_t0_history']({'a': 1})
        self.assertEqual(self.read(self.g['T0_HIST_FILE']), {'a': 1})

    def test_parallel_saves_never_leave_a_broken_file(self):
        errors = []
        def saver(i):
            for k in range(30):
                if not self.g['_save_settings'](dict(MINE, brightness=i * 100 + k)):
                    errors.append(i)
        ts = [threading.Thread(target=saver, args=(i,)) for i in range(4)]
        [t.start() for t in ts]; [t.join() for t in ts]
        self.assertEqual(errors, [])
        self.assertIn('site', self.read(self.main))
        self.assertIn('site', self.read(self.bak))


if __name__ == '__main__':
    unittest.main(verbosity=1)
