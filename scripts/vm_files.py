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


def positions(lines, seen):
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


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), 'duplicate JSON key')
    return obj


def validate(name, raw, seen_positions):
    text = raw.decode('utf-8')
    require(not text.rstrip('\r\n').endswith('\ufffd'), 'incomplete text')
    lines = re.split(r'\r\n?|\n', text)
    if not lines[-1]:
        lines.pop()
    require(lines, 'empty file')
    if name == 'positions.txt':
        return positions(lines, seen_positions)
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


def present(path):
    # exists() 可能把權限錯誤當成缺檔。備份內的 junction 也不能當成本角色資料。
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    require(not stat.S_ISLNK(info.st_mode) and
            not getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT, 'unexpected storage link')
    return True


def inspect(cache, world, output=None, merge_positions=False):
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
            notices = root / 'notices'
            if present(notices):
                for path in notices.iterdir():
                    if path.name.lower().endswith('.txt'):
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
            parsed = [validate(path.name, raw, seen_positions) if raw is not None else None for raw in data]
            if old and new and old != new:
                require(merge_positions and name == 'positions.txt', 'conflict; keep both copies')
                candidates[name] = merge(*parsed)
            elif old or new:
                candidates[name] = new or old
        except (ValueError, OSError) as exc:
            errors.append(f'{name}: {exc}')
    require(not errors, '\n'.join(errors))
    require(candidates, 'no source files for this role/world')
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
    args = parser.parse_args()
    if args.merge_positions and not (args.out and args.world):
        parser.error('--merge-positions requires --out and --world')
    try:
        inspect(args.cachedir, args.world, args.out, args.merge_positions)
    except (OSError, ValueError) as error:
        sys.exit(f'STOP: {error}')
