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


if __name__ == '__main__':
    unittest.main()
