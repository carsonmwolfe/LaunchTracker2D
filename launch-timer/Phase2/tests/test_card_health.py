"""Tests for the SD card early warning in the health report (server.py _card_health).
    python3 tests/test_card_health.py

server.py isn't imported (it starts the app); the function and its patterns are
lifted out with ast and run against a fake /sys, a fake start-up disk-check log and
a fake kernel log.
"""
import ast
import os
import pathlib
import re
import types
import unittest

PHASE2 = pathlib.Path(__file__).resolve().parent.parent
_tree = ast.parse((PHASE2 / 'server.py').read_text())
_names = {'_CARD_MAKERS', '_CARD_ERR', '_FSCK_ROUTINE'}
_nodes = [n for n in _tree.body
          if (isinstance(n, ast.FunctionDef) and n.name == '_card_health')
          or (isinstance(n, ast.Assign) and any(getattr(t, 'id', '') in _names for t in n.targets))]
_code = compile(ast.Module(body=_nodes, type_ignores=[]), 'server.py', 'exec')

DEV, FS = '/sys/block/mmcblk0/device/', '/sys/fs/ext4/mmcblk0p2/'
CLEAN_FSCK = """Log of fsck -C -y -T -t ext4 /dev/mmcblk0p2
Thu Jan  1 00:00:04 1970

e2fsck 1.47.2 (1-Jan-2025)
rootfs: clean, 140079/1886976 files, 1646893/7658624 blocks

Thu Jan  1 00:00:04 1970
----------------
"""
CUT_FSCK = CLEAN_FSCK.replace('rootfs: clean', 'rootfs: recovering journal\nSetting free inodes count to 1 (was 2)\n'
                              'Clearing orphaned inode 388439 (uid=1000, gid=1000, mode=0100775, size=7760)\nrootfs: clean')
FIXED_FSCK = CUT_FSCK.replace('rootfs: clean', 'Inode 5123 has illegal block(s).  Clear? yes\n\nrootfs: ***** FILE SYSTEM WAS MODIFIED *****\nrootfs: clean')
NORMAL_KERNEL = """mmc0: host does not support reading read-only switch, assuming write-enable
mmc0: new high speed SDXC card at address aaaa
mmcblk0: mmc0:aaaa SD32G 29.7 GiB
 mmcblk0: p1 p2
mmc1: new high speed SDIO card at address 0001
EXT4-fs (mmcblk0p2): mounted filesystem with ordered data mode. Quota mode: none.
brcmfmac: brcmf_sdio_readframes: RXHEADER FAILED: -84
"""
BAD_KERNEL = NORMAL_KERNEL + """mmc0: Timeout waiting for hardware interrupt.
blk_update_request: I/O error, dev mmcblk0, sector 123 op 0x1:(WRITE)
EXT4-fs error (device mmcblk0p2): ext4_find_entry:1455: inode #2: comm ls: reading directory lblock 0
"""


def world(files=None, fsck=CLEAN_FSCK, kernel=NORMAL_KERNEL, sd=True):
    files = {DEV + 'name': 'SD32G\n', DEV + 'date': '10/2026\n', DEV + 'manfid': '0x000003\n',
             FS + 'errors_count': '0\n', FS + 'warning_count': '0\n', FS + 'lifetime_write_kbytes': '17314853\n',
             **(files or {})}
    calls = []

    def run(cmd, **kw):
        calls.append(cmd)
        out = fsck if 'fsck.log' in ' '.join(cmd) else kernel if cmd[0] == 'journalctl' else ''
        return types.SimpleNamespace(stdout=out, returncode=0)

    clock = [1000.0]
    g = {'re': re, 'os': types.SimpleNamespace(path=types.SimpleNamespace(isdir=lambda p: sd)),
         'subprocess': types.SimpleNamespace(run=run),
         'time': types.SimpleNamespace(time=lambda: clock[0]),
         '_read': lambda p: files.get(p, ''),
         '_card_boot': {}, '_card_kernel': {'at': 0, 'val': None}}
    exec(_code, g)
    g['calls'], g['clock'], g['files'] = calls, clock, files
    return g


class CardHealth(unittest.TestCase):
    def test_healthy_card(self):
        c = world()['_card_health']()
        self.assertEqual(c, {'model': 'SD32G', 'made': '10/2026', 'maker': 'SanDisk', 'power_cut_start': False,
                             'disk_check_fixed': 0, 'fs_errors': 0, 'fs_warnings': 0, 'written_gb': 17.3, 'io_errors': 0})

    def test_power_cut_start_with_only_routine_fixes_is_not_a_repair(self):
        c = world(fsck=CUT_FSCK)['_card_health']()
        self.assertTrue(c['power_cut_start'])
        self.assertEqual(c['disk_check_fixed'], 0)

    def test_real_repairs_are_counted(self):
        c = world(fsck=FIXED_FSCK)['_card_health']()
        self.assertTrue(c['power_cut_start'])
        self.assertEqual(c['disk_check_fixed'], 2)

    def test_kernel_card_errors_counted_but_not_normal_lines(self):
        self.assertEqual(world(kernel=BAD_KERNEL)['_card_health']()['io_errors'], 3)
        self.assertEqual(world(kernel=NORMAL_KERNEL)['_card_health']()['io_errors'], 0)

    def test_filesystem_error_counter(self):
        self.assertEqual(world({FS + 'errors_count': '4\n'})['_card_health']()['fs_errors'], 4)

    def test_unknown_maker_shown_as_its_id(self):
        self.assertEqual(world({DEV + 'manfid': '0x0000ad\n'})['_card_health']()['maker'], '0xad')

    def test_not_booted_from_sd(self):
        self.assertIsNone(world(sd=False)['_card_health']())

    def test_no_disk_check_log(self):
        c = world(fsck='')['_card_health']()
        self.assertNotIn('power_cut_start', c)
        self.assertNotIn('disk_check_fixed', c)

    def test_disk_check_log_read_once_per_start_up(self):
        g = world()
        for _ in range(5):
            g['_card_health']()
        self.assertEqual(sum('fsck.log' in ' '.join(c) for c in g['calls']), 1)

    def test_kernel_log_scanned_at_most_every_10_min(self):
        g = world()
        g['_card_health'](); g['clock'][0] += 300; g['_card_health']()
        self.assertEqual(sum(c[0] == 'journalctl' for c in g['calls']), 1)
        g['clock'][0] += 301; g['_card_health']()
        self.assertEqual(sum(c[0] == 'journalctl' for c in g['calls']), 2)

    def test_counters_read_fresh_every_time(self):
        g = world()
        self.assertEqual(g['_card_health']()['fs_errors'], 0)
        g['files'][FS + 'errors_count'] = '1\n'
        self.assertEqual(g['_card_health']()['fs_errors'], 1)

    def test_missing_files_leave_fields_out(self):
        g = world({FS + 'errors_count': '', FS + 'lifetime_write_kbytes': '', DEV + 'name': ''})
        c = g['_card_health']()
        self.assertNotIn('fs_errors', c); self.assertNotIn('written_gb', c); self.assertNotIn('model', c)


if __name__ == '__main__':
    unittest.main(verbosity=1)
