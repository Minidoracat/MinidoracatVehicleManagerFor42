from contextlib import redirect_stdout
import io
import json
import tempfile
import unittest
from pathlib import Path

import vm_files as vm


class Migration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cache = Path(tmp.name) / 'cache'
        self.output = Path(tmp.name) / 'out'
        self.old, self.new = [self.cache / base / vm.MOD / 'srv' for base in ('Lua', vm.PRIVATE)]
        for d in (self.old, self.new):
            d.mkdir(parents=True)
        self.journal = b'ledger\tL\na\t1\t2\t0\t10\nb\t2\t3\t0\t20\n'
        (self.old / 'positions.txt').write_bytes(self.journal)

    def test_no_live_changes(self):
        notice = 'read\t10\t2\r\n1\t10\tIGUI_MVM_Test\t\tA\ufffd\t\t\t0\t0\t1\tA\u2028B\u0085C\u2029D\t\r\n'.encode()
        (self.new / 'notices').mkdir()
        (self.new / 'notices/0061.txt').write_bytes(notice)
        (self.new / 'notices/0061.txt.pending.txt').write_bytes(b'snapshot\t-1\n' + notice + b'!complete\n!\n')
        vm.inspect(self.cache, 'srv', self.output)
        self.assertEqual((self.output / 'positions.txt').read_bytes(), self.journal)
        self.assertEqual((self.output / 'notices/0061.txt').read_bytes(), notice)
        self.assertFalse((self.new / 'positions.txt').exists())
        with self.assertRaises(FileExistsError):
            vm.inspect(self.cache, 'srv', self.output)

    def test_merge_requires_consent_and_unambiguous_rows(self):
        path = self.new / 'positions.txt'
        for bad in (b'', b'ledger\tX\n', b'ledger\tL\na\t0\t0\t0\t10\n', b'ledger\tL\ncorrupt',
                    b'ledger\tL\nb\t5\t0\t0\t30\nb\t7\t0\t0\t30\n',
                    b'ledger\tL\nb\t5\t0\t0\t30\nb\t7\t0\t0\t20\n'):
            path.write_bytes(bad)
            with self.assertRaises(ValueError):
                vm.inspect(self.cache, 'srv', self.output, True)
            self.assertFalse(self.output.exists())
        other = b'ledger\tL\na\t3\t4\t0\t30\n'
        path.write_bytes(other)
        with self.assertRaises(ValueError):
            vm.inspect(self.cache, 'srv', self.output)
        vm.inspect(self.cache, 'srv', self.output, True)
        self.assertEqual((self.output / 'positions.txt').read_bytes(), other + b'b\t2\t3\t0\t20\n')
        self.assertEqual(path.read_bytes(), other)
        self.assertEqual((self.old / 'positions.txt').read_bytes(), self.journal)

    def test_reject_pending_and_broken_plans(self):
        for name, bad in [('positions.txt.pending.txt', b'unfinished'), ('paid-slots.json', b'{}'),
                          ('guard-slots.json', b'{"rent":null,"rent":{}}')]:
            path = self.old / name
            path.write_bytes(bad)
            with self.assertRaises(ValueError):
                vm.inspect(self.cache, 'srv', self.output, True)
            self.assertFalse(self.output.exists())
            path.unlink()

    def test_notice_timestamp_must_use_ascii_digits(self):
        (self.old / 'notices').mkdir()
        (self.old / 'notices/0061.txt').write_bytes('read\t10\t2\n1\t１０\tIGUI_MVM_Test\t\t\t\t\t0\t0\t1\n'.encode())
        with self.assertRaises(ValueError):
            vm.inspect(self.cache, 'srv', self.output)
        self.assertFalse(self.output.exists())
    def test_unreadable_source_cannot_be_treated_as_missing(self):
        (self.new / 'positions.txt').mkdir()
        with self.assertRaises(ValueError):
            vm.inspect(self.cache, 'srv', self.output)
        self.assertFalse(self.output.exists())

    def test_world_must_be_directory(self):
        self.new.rmdir()
        self.new.write_bytes(b'occupied')
        with self.assertRaises(ValueError):
            vm.inspect(self.cache, 'srv', self.output)
        self.assertFalse(self.output.exists())

    def test_world_directory_uses_kahlua_letters_but_no_path_separators(self):
        self.old.rename(self.old.with_name('Café'))
        (self.old.parent / 'Caf_').mkdir()
        (self.old.parent / 'Caf_' / 'positions.txt').write_bytes(b'ledger\tother\n')
        vm.inspect(self.cache, 'Café', self.output)
        self.assertEqual((self.output / 'positions.txt').read_bytes(), self.journal)
        for reserved in ('con', 'AUX', 'LpT9'):
            with self.assertRaisesRegex(ValueError, 'reserved world name'):
                vm.inspect(self.cache, reserved)
        for unsafe in ('../Café', 'a/b', 'c:foo', r'a\b'):
            with self.assertRaises(ValueError):
                vm.inspect(self.cache, unsafe)

    def test_client_not_world(self):
        old = self.old.parent / 'appearance.txt'
        old.write_bytes(b'old\t20\t30\t40\tnotAnIcon\n')
        with self.assertRaises(ValueError):
            vm.inspect(self.cache, None, self.output)
        self.assertFalse(self.output.exists())
        old.write_bytes(b'old\t20\t30\t40\tcarVan\n')
        vm.inspect(self.cache, None, self.output)
        self.assertEqual((self.output / old.name).read_bytes(), old.read_bytes())
        (self.new.parent / old.name).write_bytes(b'@miniLabels\t1\n')
        with self.assertRaises(ValueError):
            vm.inspect(self.cache, None)


def notice(header, *rows):
    return ('\n'.join([header, *rows]) + '\n').encode()


def row(i, t, oid, live='1', c='1'):
    return '\t'.join([str(i), str(t), 'IGUI_MVM_Test', oid, 'who', '', '', '0', live, c, '', ''])


def plan(price):
    group = dict(enabled=True, price=price, currency='Base_Money', limit=2)
    return json.dumps(dict(buy=group, rent=dict(group, days=7, graceHours=72, reminderHours=48, autoRenew=True))).encode()


class Continued(unittest.TestCase):
    """舊版 MOD 已在 42.23 跑過：新根是舊 MOD 接著寫的（fixture 照 b92ecec 的寫法手寫，不在測試裡跑 git）。"""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.cache = self.tmp / 'cache'
        self.old, self.new = [self.cache / base / vm.MOD / 'srv' for base in ('Lua', vm.PRIVATE)]
        for d in (self.old, self.new):
            d.mkdir(parents=True)
        # 舊根：42.22 最後一場（c 之後被釋出，只留在舊根）；新根：舊 MOD 在 42.23 回放、壓縮後再追加
        self.old_pos = b'ledger\tL\na\t1\t2\t0\t10\nb\t2\t3\t0\t20\nc\t9\t9\t0\t15\n'
        (self.old / 'positions.txt').write_bytes(self.old_pos)
        self.new_pos = b'ledger\tL\na\t1\t2\t0\t10\nb\t2\t3\t0\t20\na\t4\t4\t0\t30\n'
        (self.new / 'positions.txt').write_bytes(self.new_pos)
        self.n = 0

    def out(self):
        self.n += 1
        return self.tmp / f'out{self.n}'

    def snapshot(self):
        return {p: p.read_bytes() for p in self.cache.rglob('*') if p.is_file()}

    def test_new_root_continues_old_one(self):
        before = self.snapshot()
        with self.assertRaisesRegex(ValueError, 'conflict'):
            vm.inspect(self.cache, 'srv', self.out())
        out = self.out()
        vm.inspect(self.cache, 'srv', out, continued=True)
        self.assertEqual((out / 'positions.txt').read_bytes(), self.new_pos)
        self.assertEqual(self.snapshot(), before)

    def test_old_root_newer_needs_explicit_merge(self):
        (self.new / 'positions.txt').write_bytes(b'ledger\tL\na\t1\t2\t0\t10\nb\t2\t3\t0\t18\n')
        with self.assertRaisesRegex(ValueError, r'newer for b;.*--merge-positions'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        out = self.out()
        vm.inspect(self.cache, 'srv', out, True, continued=True)
        # 只換回兩根都有、舊根較新的 b；舊根獨有的 c 不帶回來
        self.assertEqual((out / 'positions.txt').read_bytes(), b'ledger\tL\na\t1\t2\t0\t10\nb\t2\t3\t0\t20\n')

    def test_ledger_must_match_header_and_export(self):
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "L", "vehicles": []}')
        vm.inspect(self.cache, 'srv', self.out(), continued=True)
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "M", "vehicles": []}')
        with self.assertRaisesRegex(ValueError, 'vehicles.json'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        # 新根只有匯出、位置只在舊根：照樣要同帳本
        (self.new / 'positions.txt').unlink()
        with self.assertRaisesRegex(ValueError, 'vehicles.json'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        (self.new / 'vehicles.json').unlink()
        (self.new / 'positions.txt').write_bytes(b'ledger\tM\na\t4\t4\t0\t30\n')
        with self.assertRaisesRegex(ValueError, 'different ledgers'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)

    def test_broken_new_root_always_stops(self):
        for bad in (b'', b'\n', b'ledger\tL\na\t4\t4', b'a\t4\t4', b'a\t4\t4\t0\t30\nledger\tL\n', b'ledger\t\na\t4\t4\t0\t30\n',
                    b'\xef\xbb\xbfa\t4\t4\t0\t30\n', b'\xef\xbb\xbfledger\tL\na\t4\t4\t0\t30\n', b'ledger\tL\na\t4\t4\t0\t3'):
            (self.new / 'positions.txt').write_bytes(bad)
            for merge in (False, True):
                out = self.out()
                with self.assertRaises(ValueError):
                    vm.inspect(self.cache, 'srv', out, merge, continued=True)
                self.assertFalse(out.exists())

    def test_headerless_new_root_rebuilt_from_old_header(self):
        # 舊版在 42.23 探到舊根有檔就不寫表頭，直接把列追加到新根（9950 cross-b 實測）
        pos = self.new / 'positions.txt'
        pos.write_bytes(b'a\t4\t4\t0\t30\n')
        before = self.snapshot()
        out = self.out()
        vm.inspect(self.cache, 'srv', out, continued=True)
        # 舊根才有的 c 照留：新根沒被回放壓縮過，不代表已釋出
        self.assertEqual((out / 'positions.txt').read_bytes(), b'ledger\tL\na\t4\t4\t0\t30\nb\t2\t3\t0\t20\nc\t9\t9\t0\t15\n')
        self.assertEqual(self.snapshot(), before)
        for merge in (False, True):
            with self.assertRaisesRegex(ValueError, 'invalid ledger header'):
                vm.inspect(self.cache, 'srv', self.out(), merge)
        pos.write_bytes(b'a\t9\t9\t0\t10\n')
        with self.assertRaisesRegex(ValueError, 'same time'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        pos.write_bytes(b'b\t7\t7\t0\t18\nd\t1\t1\t0\t31\n')
        with self.assertRaisesRegex(ValueError, 'newer for b'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        out = self.out()
        vm.inspect(self.cache, 'srv', out, True, continued=True)
        self.assertEqual((out / 'positions.txt').read_bytes(),
                         b'ledger\tL\na\t1\t2\t0\t10\nb\t2\t3\t0\t20\nc\t9\t9\t0\t15\nd\t1\t1\t0\t31\n')
        # 最後一列寫到一半（40 只寫了 4）：舊根沒有比較新也要停下，--merge-positions 不能略過
        for cut in (b'a\t4\t4\t0\t30\na\t8\t8\t0\t4', b'e\t8\t8\t0\t4'):
            pos.write_bytes(cut)
            for merge in (False, True):
                out = self.out()
                with self.assertRaisesRegex(ValueError, 'unfinished write'):
                    vm.inspect(self.cache, 'srv', out, merge, continued=True)
                self.assertFalse(out.exists())
        (self.old / 'positions.txt').write_bytes(b'ledger\tL\r\na\t1\t2\t0\t10\r\n')
        pos.write_bytes(b'a\t4\t4\t0\t30\r\nd\t1\t1\t0\t31\r\n')
        out = self.out()
        vm.inspect(self.cache, 'srv', out, continued=True)
        self.assertEqual((out / 'positions.txt').read_bytes(), b'ledger\tL\na\t4\t4\t0\t30\nd\t1\t1\t0\t31\n')
        pos.write_bytes(b'a\t4\t4\t0\t30\n')
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "M", "vehicles": []}')
        with self.assertRaisesRegex(ValueError, 'vehicles.json'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "L", "vehicles": []}')
        (self.old / 'vehicles.json').write_bytes(b'{"ledg')  # 舊根匯出殘缺不擋：不拿它當證據
        vm.inspect(self.cache, 'srv', self.out(), continued=True)
        (self.old / 'positions.txt').write_bytes(b'a\t1\t2\t0\t10\n')
        with self.assertRaisesRegex(ValueError, 'invalid ledger header'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        (self.old / 'positions.txt').unlink()
        with self.assertRaisesRegex(ValueError, 'invalid ledger header'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)

    def test_notice_variants(self):
        (self.old / 'notices').mkdir()
        (self.new / 'notices').mkdir()
        old = notice('read\t10\t3', row(1, 10, 'o1'), row(2, 20, 'o2'))
        (self.old / 'notices/0061.txt').write_bytes(old)
        variants = {
            'appended': (notice('read\t10\t4', row(1, 10, 'o1'), row(2, 20, 'o2'), row(3, 30, 'o3')), True),
            'merged into last': (notice('read\t10\t3', row(1, 10, 'o1'), row(2, 25, 'o2', live='0', c='2')), True),
            'reset after read failure': (notice('read\t0\t2', row(1, 30, 'o3')), False),
            'reset then four more': (notice('read\t10\t5', row(1, 30, 'o3'), row(2, 31, 'o3'), row(3, 32, 'o3'), row(4, 33, 'o3')),
                                     False),
            'old rows pruned': (notice('read\t10\t4', row(3, 30, 'o3')), True),
            'header only, read moved on': (notice('read\t30\t3'), True),
            'header only, write cut short': (notice('read\t10\t3'), False),
            'merged row changed key fields': (notice('read\t10\t3', row(1, 10, 'o1'), row(2, 25, 'o9', c='2')), False),
            'last row changed without merge count': (notice('read\t10\t3', row(1, 10, 'o1'), row(2, 25, 'o2', live='0')), False),
            'merge turned live back on': (notice('read\t10\t3', row(1, 10, 'o1'), row(2, 25, 'o2', c='2')), False),
        }
        # 舊根早期的 10 欄列：MOD 讀進來後寫成 12 欄仍算原樣
        variants['10-column old rows rewritten as 12'] = (notice('read\t10\t4', row(1, 10, 'o1'), row(2, 20, 'o2'), row(3, 30, 'o3')), True)
        olds = {'10-column old rows rewritten as 12': notice('read\t10\t3', row(1, 10, 'o1'), row(2, 20, 'o2').removesuffix('\t\t')),
                'merge turned live back on': notice('read\t10\t3', row(1, 10, 'o1'), row(2, 20, 'o2', live='0'))}
        for name, (new, ok) in variants.items():
            with self.subTest(name):
                (self.old / 'notices/0061.txt').write_bytes(olds.get(name, old))
                (self.new / 'notices/0061.txt').write_bytes(new)
                out = self.out()
                if ok:
                    vm.inspect(self.cache, 'srv', out, continued=True)
                    self.assertEqual((out / 'notices/0061.txt').read_bytes(), new)
                else:
                    with self.assertRaisesRegex(ValueError, 'notices'):
                        vm.inspect(self.cache, 'srv', out, True, continued=True)
                    self.assertFalse(out.exists())
                self.assertEqual((self.old / 'notices/0061.txt').read_bytes(), olds.get(name, old))

    def test_plan_needs_applied_status(self):
        status = self.new / 'paid-slots.status.json'
        # 兩根不同、只有新根、兩根相同：採用新根的方案都要有 ok 狀態
        for old in (plan(100), None, plan(125)):
            with self.subTest(old=old):
                path = self.old / 'paid-slots.json'
                path.unlink(missing_ok=True)
                if old:
                    path.write_bytes(old)
                (self.new / 'paid-slots.json').write_bytes(plan(125))
                status.unlink(missing_ok=True)
                for text in (None, b'{', b'{"state": "error", "error": "write_failed"}'):
                    if text is not None:
                        status.write_bytes(text)
                    with self.assertRaisesRegex(ValueError, 'cannot confirm'):
                        vm.inspect(self.cache, 'srv', self.out(), continued=True)
                status.write_bytes(b'{"state": "ok", "revision": 3}')
                out = self.out()
                vm.inspect(self.cache, 'srv', out, continued=True)
                self.assertEqual((out / 'paid-slots.json').read_bytes(), plan(125))
        # 只有舊根有方案：新根還沒狀態檔照常搬；新根記著寫回失敗就停（Economy 用的是磁碟上沒有的方案）
        (self.new / 'paid-slots.json').unlink()
        status.unlink()
        out = self.out()
        vm.inspect(self.cache, 'srv', out, continued=True)
        self.assertEqual((out / 'paid-slots.json').read_bytes(), plan(125))
        status.write_bytes(b'{"state": "error", "error": "write_failed", "source": "admin"}')
        with self.assertRaisesRegex(ValueError, 'cannot confirm'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)

    def test_leftovers_listed_not_blocking(self):
        (self.old / 'notices').mkdir()
        for name in ('recovery.evidence.txt', 'positions.txt.restore.txt', 'vehicles.json', 'notices/0061.txt.restore.txt'):
            (self.old / name).write_bytes(b'x\n')
        out = self.out()
        with redirect_stdout(io.StringIO()) as printed:
            vm.inspect(self.cache, 'srv', out, continued=True)
        self.assertIn('notices/0061.txt.restore.txt', printed.getvalue())
        self.assertEqual(sorted(p.name for p in out.rglob('*')), ['positions.txt'])

    def test_per_world_journals(self):
        # 新版每個世界一份 positions-<帳本 id>.txt：原樣帶走，共用的 positions.txt 規則不變
        own = self.new / 'positions-L.txt'
        world2 = self.new / 'positions-M.txt'
        own.write_bytes(b'ledger\tL\na\t5\t5\t0\t40\n')
        world2.write_bytes(b'ledger\tM\nz\t5\t5\t0\t40\n')
        (self.new / 'positions-L.txt.restore.txt').write_bytes(b'x\n')
        before = self.snapshot()
        out = self.out()
        vm.inspect(self.cache, 'srv', out, continued=True)
        self.assertEqual({p.name: p.read_bytes() for p in out.iterdir()},
                         {'positions.txt': self.new_pos, own.name: own.read_bytes(), world2.name: world2.read_bytes()})
        self.assertEqual(self.snapshot(), before)
        # 現在的世界是 M：共用檔屬於 L 不擋；M 還沒有自己的檔就照舊停下
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "M", "vehicles": []}')
        vm.inspect(self.cache, 'srv', self.out(), continued=True)
        # 新根共用檔沒有表頭：借來的表頭不能證明那些列屬於 L
        shared = (self.new / 'positions.txt').read_bytes()
        (self.new / 'positions.txt').write_bytes(b'b\t4\t4\t0\t30\n')
        for merge in (False, True):
            with self.assertRaisesRegex(ValueError, 'vehicles.json'):
                vm.inspect(self.cache, 'srv', self.out(), merge, continued=True)
        (self.new / 'positions.txt').write_bytes(shared)
        # 只認核對過的位置檔：ledgerId 指到別處的檔不算
        (self.new.parent / 'positions-x.txt').write_bytes(b'x')
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "/../../positions-x", "vehicles": []}')
        with self.assertRaisesRegex(ValueError, 'vehicles.json'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        (self.new / 'vehicles.json').write_bytes(b'{"ledgerId": "M", "vehicles": []}')
        world2.unlink()
        with self.assertRaisesRegex(ValueError, 'vehicles.json'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)
        for bad, why in ((b'ledger\tM\na\t5\t5\t0\t40\n', 'file name'), (b'ledger\tL\na\t5\t5\t0\t4', 'unfinished write'),
                         (b'', 'empty file'), (b'a\t5\t5\t0\t40\n', 'file name')):
            own.write_bytes(bad)
            with self.assertRaisesRegex(ValueError, r'positions-L\.txt: .*' + why):
                vm.inspect(self.cache, 'srv', self.out(), True, continued=True)
        own.write_bytes(b'ledger\tL\na\t5\t5\t0\t40\n')
        (self.old / own.name).write_bytes(b'ledger\tL\na\t6\t6\t0\t50\n')
        with self.assertRaisesRegex(ValueError, r'positions-L\.txt: conflict'):
            vm.inspect(self.cache, 'srv', self.out(), True, continued=True)
        (self.old / own.name).unlink()
        own.unlink()
        (self.new / 'positions-L.txt.pending.txt').write_bytes(b'snapshot\t-1\nledger\tL\n!complete\n')
        with self.assertRaisesRegex(ValueError, r'positions-L\.txt: unfinished write'):
            vm.inspect(self.cache, 'srv', self.out(), continued=True)


if __name__ == '__main__':
    unittest.main()
