"""停機備份核對；只讀兩個根。可把可移轉的檔案另存到全新的候選目錄，不安裝。"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import stat
import sys


MOD = 'MinidoracatVehicleManager'
PRIVATE = 'mod_storage/minidoracatvehiclemanagerfor42'
ICONS = {'', 'carSedan', 'carHatchback', 'carSports', 'carSuv', 'carPickup', 'carVan', 'carStepVan', 'carTruck',
         'carAmbulance', 'carPolice', 'carFiretruck', 'carTrailer', 'markerStar', 'markerHeart', 'markerFlag', 'markerCrown'}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positions(lines, seen, header=None):
    # 舊版在 42.23 找到舊根的檔就不寫表頭、直接追加到新根：接續模式借舊根表頭讀這些列
    if header and not lines[0].startswith('ledger\t'):
        lines = [header, *lines]
    require(re.fullmatch(r'ledger\t[A-Za-z0-9-]+', lines[0]), 'invalid ledger header')
    rows = {}
    for line in lines[1:]:
        require(re.fullmatch(r'[A-Za-z0-9-]+(?:\t-?\d+(?:\.\d+)?){3}\t[0-9]+', line, re.ASCII), 'invalid position')
        oid, x, y, z, t = line.split('\t')
        require(all(math.isfinite(float(v)) for v in (x, y, z)), 'invalid coordinate')
        timestamp = int(t)
        require(seen.setdefault((oid, timestamp), line) == line, 'same time, different positions')
        if oid not in rows or timestamp > rows[oid][0]:
            rows[oid] = (timestamp, line)
    return lines[0], rows


def merge(old, new):
    header, rows = old
    require(header == new[0], 'different ledgers')
    for oid, (t, line) in new[1].items():
        if oid not in rows or t > rows[oid][0]:
            rows[oid] = (t, line)
    return ('\n'.join([header, *(row for _, row in rows.values())]) + '\n').encode()


def newer_old(old, new):
    """舊根比新根新的 oid（兩根都有的車）；舊根獨有的車是新根壓縮時淘汰的（例：已釋出），不算。"""
    return sorted(oid for oid, (t, _) in old[1].items() if oid in new[1] and t > new[1][oid][0])


def continue_positions(old, new):
    """接續模式的合併：以新根的車為準，只把兩根都有、舊根較新的列換成舊根的；舊根獨有的車不帶回來。"""
    rows = dict(new[1])
    for oid in newer_old(old, new):
        rows[oid] = old[1][oid]
    return ('\n'.join([new[0], *(row for _, row in rows.values())]) + '\n').encode()


def notice_rows(raw):
    lines = re.split(r'\r\n?|\n', raw.decode('utf-8'))
    if not lines[-1]:
        lines.pop()
    # 早期的 10 欄列被 MOD 讀進來後一律寫成 12 欄（車名、車型空白），先補齊再比
    return [int(x) for x in lines[0].split('\t')[1:]], [(line.split('\t') + ['', ''])[:12] for line in lines[1:]]


def notices_continue(old, new):
    """新根是舊 MOD 在 42.23 讀舊根後接著寫的：表頭不倒退；新根最早一則以後的舊列都原樣在新根。
    只有舊根最後一列可被併入（要有 oid；t 不減、c 遞增、live 只會由 1 變 0）。淘汰只砍前段、兩版都不重編 id。"""
    (old_read, old_next), old_rows = notice_rows(old)
    (new_read, new_next), new_rows = notice_rows(new)
    if new_read < old_read or new_next < old_next:
        return False
    if not new_rows:
        # 舊版只在新增、合併（都會留下這則）或標已讀（read 前進）時存檔：只剩表頭又沒前進的是寫到一半
        return not old_rows or new_read > old_read
    first = int(new_rows[0][0])
    by_id = {row[0]: row for row in new_rows}
    for i, row in enumerate(old_rows):
        if int(row[0]) < first:
            continue
        got = by_id.get(row[0])
        if got == row:
            continue
        if got is None or i != len(old_rows) - 1 or not row[3]:
            return False
        same = all(got[k] == row[k] for k in range(12) if k not in (1, 8, 9))
        if not (same and int(got[1]) >= int(row[1]) and int(got[9]) > int(row[9]) and got[8] <= row[8]):
            return False
    return True


def plan_applied(root, name, need_status):
    """新根同名 .status.json 讀得到且 state 是 ok（寫回失敗時方案檔可能不等於生效方案）。
    採用舊根方案時新根可以還沒有狀態檔，但有就要是 ok：寫回失敗的狀態代表 Economy 已用了磁碟上沒有的方案。"""
    status = root / (name.removesuffix('.json') + '.status.json')
    if not present(status):
        return not need_status
    try:
        doc = json.loads(status.read_bytes().decode('utf-8').removeprefix('\ufeff'))
    except (ValueError, OSError):
        return False
    return type(doc) is dict and doc.get('state') == 'ok'


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), 'duplicate JSON key')
    return obj


def journal_ledger(name):
    """每個世界一份 positions-<帳本 id>.txt；回檔名裡的帳本 id，共用的 positions.txt 回 None。"""
    match = re.fullmatch(r'positions-([A-Za-z0-9-]+)\.txt', name)
    return match and match[1]


def validate(name, raw, seen_positions, header=None):
    text = raw.decode('utf-8')
    require(not text.rstrip('\r\n').endswith('\ufffd'), 'incomplete text')
    lines = re.split(r'\r\n?|\n', text)
    if not lines[-1]:
        lines.pop()
    require(lines, 'empty file')
    ledger = journal_ledger(name)
    if ledger or name == 'positions.txt':
        # 兩版每列都以換行結尾：沒結尾的是寫到一半（時間戳可能被截），不能當完整列
        require(text.endswith('\n'), 'unfinished write')
        require(not ledger or lines[0] == 'ledger\t' + ledger, 'ledger differs from the file name')
        return positions(lines, seen_positions, header)
    if name.endswith('.json'):
        cfg = json.loads(text.removeprefix('\ufeff'), object_pairs_hook=unique)
        require(type(cfg) is dict and set(cfg) <= {'buy', 'rent', 'reason'} and
                (cfg.get('reason') is None or isinstance(cfg['reason'], str)), 'invalid plan')
        keys = dict(enabled=bool, price=int, currency=str, limit=int)
        for group in ('buy', 'rent'):
            if group == 'rent':
                keys.update(days=int, graceHours=int, reminderHours=int, autoRenew=bool)
            values = cfg.get(group)
            require(type(values) is dict and values.keys() == keys.keys() and
                    all(type(values[k]) is kind for k, kind in keys.items()) and
                    re.fullmatch(r'[A-Za-z0-9_]{1,16}', values['currency']), 'invalid plan fields')
    elif name == 'appearance.txt':
        seen = set()
        for line in lines:
            key = line.split('\t')[0]
            require(key not in seen and re.fullmatch(r'@miniLabels\t[01]|[A-Za-z0-9-]+(?:\t\d+){3}\t\w*(?:\t\d+)?', line, re.ASCII),
                    'invalid appearance')
            if key != '@miniLabels':
                fields = line.split('\t')
                require(all(int(c) <= 255 for c in fields[1:4]), 'invalid color')
                require(fields[4] in ICONS, 'invalid icon')
            seen.add(key)
    else:
        require(re.fullmatch(r'read\t[0-9]+\t[1-9][0-9]*', lines[0]), 'invalid notice header')
        prev, limit = 0, int(lines[0].split('\t')[2])
        for line in lines[1:]:
            row = line.split('\t')
            require(len(row) in (10, 12) and all(re.fullmatch('[0-9]+', row[i]) for i in (0, 1, 9))
                    and prev < int(row[0]) < limit and int(row[9]) > 0
                    and re.fullmatch('IGUI_MVM_[A-Za-z0-9_]+', row[2]) and all(re.fullmatch('[0-9]*', x) for x in row[5:7])
                    and all(x in ('0', '1') for x in row[7:9]), 'invalid notice')
            prev = int(row[0])


def exported_ledger(root):
    """新根 vehicles.json 記的帳本 id（沒有這個檔就不比）。"""
    path = root / 'vehicles.json'
    if not present(path):
        return None
    doc = json.loads(path.read_bytes().decode('utf-8').removeprefix('\ufeff'))
    require(type(doc) is dict and isinstance(doc.get('ledgerId'), str), 'vehicles.json has no ledgerId')
    return doc['ledgerId']


def present(path):
    # exists() 可能把權限錯誤當成缺檔。備份內的 junction 也不能當成本角色資料。
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    require(not stat.S_ISLNK(info.st_mode) and
            not getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT, 'unexpected storage link')
    return True


def inspect(cache, world, output=None, merge_positions=False, continued=False):
    require(present(cache) and cache.is_dir(), 'missing cachedir')
    roots = [cache / base / MOD for base in ('Lua', PRIVATE)]
    if world:
        require(all(c in '_-' or ord(c) <= 65535 and (c.islower() or c.isupper() or c.isdecimal())
                    for c in world), 'use the exact world directory name')
        require(not re.fullmatch(r'CON|PRN|AUX|NUL|(?:COM|LPT)[1-9]', world.upper()), 'reserved world name')
        roots = [root / world for root in roots]
    for root in roots:
        directory = cache
        for part in root.relative_to(cache).parts:
            directory /= part
            if not present(directory):
                break
            require(directory.is_dir(), 'not a storage directory')
    if output:
        require(not output.resolve().is_relative_to(cache.resolve()), 'output must be outside cachedir')
    names = {'appearance.txt'} if not world else {'positions.txt', 'paid-slots.json', 'guard-slots.json'}
    if world:
        for root in roots:
            if present(root):
                names.update(filter(journal_ledger, (path.name.removesuffix('.pending.txt') for path in root.iterdir())))
            notices = root / 'notices'
            if present(notices):
                for path in notices.iterdir():
                    # .restore.txt 是中斷復原時保留的整份舊檔，不是通知主檔（接續模式列在舊根剩餘檔）
                    if path.name.lower().endswith('.txt') and not path.name.lower().endswith('.restore.txt'):
                        name = path.name.removesuffix('.pending.txt')
                        require(re.fullmatch(r'(?:[a-f0-9]{4})+\.txt', name), 'unknown notice filename')
                        names.add('notices/' + name)
    candidates, errors = {}, []
    for name in sorted(names):
        try:
            data = []
            for root in roots:
                path = root / name
                pending = path.with_name(path.name + '.pending.txt')
                if present(pending):
                    require(pending.is_file(), 'invalid pending file')
                    marker = pending.read_bytes().rstrip(b'\r\n')
                    require(marker in (b'done', b'!') or marker.endswith((b'\n!complete\n!', b'\n!complete!')),
                            'unfinished write; recover on an isolated copy first')
                if present(path):
                    require(path.is_file(), 'not a regular file')
                    data.append(path.read_bytes())
                else:
                    data.append(None)
            old, new = data
            print(name, *(f'{len(b)}:{hashlib.sha256(b).hexdigest()}' if b is not None else '-' for b in data))
            seen_positions = {}
            parsed = []
            for raw in data:
                header = parsed[0][0] if continued and name == 'positions.txt' and parsed and parsed[0] else None
                parsed.append(validate(path.name, raw, seen_positions, header) if raw is not None else None)
            headless = bool(continued and name == 'positions.txt' and old and new and not new.startswith(b'ledger\t'))
            if old and new and old != new:
                # 帶帳本 id 的位置檔只有新版寫、只寫新根：兩根都有又不同一定要人看過
                require(continued and not journal_ledger(name) or merge_positions and name == 'positions.txt',
                        'conflict; keep both copies')
                candidates[name] = new
                if name == 'positions.txt' and not continued:
                    candidates[name] = merge(*parsed)
                elif name == 'positions.txt':
                    require(parsed[0][0] == parsed[1][0], 'different ledgers')
                    newer = newer_old(*parsed)
                    require(not newer or merge_positions,
                            'old root is newer for ' + ', '.join(newer) + '; rerun with --merge-positions')
                    if headless:
                        # 新根沒被舊版回放壓縮過：舊根才有的車不代表已釋出，照留
                        candidates[name] = merge(*parsed)
                        print('  new root has no header; rebuilt as old root + new rows')
                    elif newer:
                        candidates[name] = continue_positions(*parsed)
                    only = not headless and len(parsed[0][1].keys() - parsed[1][1].keys())
                    if only:
                        print(f'  {only} vehicle(s) only in the old root (released or pruned); not carried over')
                elif name.startswith('notices/'):
                    require(notices_continue(old, new), 'new notices do not continue the old ones')
                elif name == 'appearance.txt':
                    only = len({l.split('\t')[0] for l in re.split(r'\r\n?|\n', old.decode()) if l}
                               - {l.split('\t')[0] for l in re.split(r'\r\n?|\n', new.decode()) if l})
                    if only:
                        print(f'  {only} appearance row(s) only in the old root; not carried over')
            elif old or new:
                candidates[name] = new or old
            if continued and name == 'positions.txt' and name in candidates:
                ledger = exported_ledger(roots[1])
                header = re.split(rb'\r\n?|\n', candidates[name], maxsplit=1)[0].decode()
                # 現在的世界已有自己的位置檔（檔名排在前面、已核對過）：共用的這份可以是別的世界的，MOD 會略過它。
                # 表頭是借來的不算：那些列說不出屬於哪個世界
                require(ledger is None or header == 'ledger\t' + ledger
                        or not headless and f'positions-{ledger}.txt' in candidates,
                        'positions.txt ledger differs from vehicles.json')
            if continued and name.endswith('.json') and name in candidates:
                require(plan_applied(roots[1], name, candidates[name] is new),
                        'cannot confirm the applied plan (status missing or not ok)')
        except (ValueError, OSError) as exc:
            errors.append(f'{name}: {exc}')
    require(not errors, '\n'.join(errors))
    require(candidates, 'no source files for this role/world')
    if continued and world and present(roots[0]):
        handled = {n for name in candidates for n in (name, name + '.pending.txt')}
        rest = sorted(str(p.relative_to(roots[0])).replace('\\', '/') for p in roots[0].rglob('*')
                      if p.is_file() and str(p.relative_to(roots[0])).replace('\\', '/') not in handled)
        if rest:
            print('Old root files the tool does not carry over (move them out with the whole folder):', *rest, sep='\n  ')
    if output:
        output.mkdir()
        for name, raw in candidates.items():
            target = output / name
            target.parent.mkdir(exist_ok=True)
            with target.open('xb') as f:
                f.write(raw)
            require(target.read_bytes() == raw, 'candidate verification failed')
        print('Verified candidates:', len(candidates))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cachedir', type=Path)
    role = parser.add_mutually_exclusive_group(required=True)
    role.add_argument('--world', help='伺服器或單人實際資料夾名稱')
    role.add_argument('--client', action='store_true', help='客戶端外觀')
    parser.add_argument('--out', type=Path, help='另存到 cachedir 外不存在的目錄')
    parser.add_argument('--merge-positions', action='store_true', help='已確認同一世界：合併同帳本位置到候選目錄')
    parser.add_argument('--continued', action='store_true',
                        help='舊版 MOD 已在 42.23 跑過：同名不同時，新根確實接續舊根才採用新根')
    args = parser.parse_args()
    if args.merge_positions and not (args.out and args.world):
        parser.error('--merge-positions requires --out and --world')
    try:
        inspect(args.cachedir, args.world, args.out, args.merge_positions, args.continued)
    except (OSError, ValueError) as error:
        sys.exit(f'STOP: {error}')
