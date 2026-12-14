"""車籍帳本主機復原工具（停服後由服主或獲授權的主機帳號執行；不需遊戲客戶端）。

流程：check（停服檢查→完整封存→兩份獨立副本 inspect→開案件、報告與申請範本）
      → apply（讀 recovery.request.json 或命令列→核權核檔→簽發 5 分鐘一次性碼，只印在終端）
      → confirm（核碼→先寫稽核「已使用」→建獨立候選→寫入 action→兩次重開驗讀）。
工具只讀來源世界、不切換；切換是另行授權的停服操作。專服啟動與 Lua 寫入在 vm_engine.run。
工作區 <cachedir>/vm-recovery/<server>/：config、audit.jsonl（雜湊鏈、只追加）、archives/、cases/、candidates/、work/。
結束碼：0 成功或前進，1 內部錯誤，2 申請或權限被拒，3 未停服或路徑不安全，4 引擎或候選驗讀失敗。
"""
from __future__ import annotations

import argparse
import ctypes
import datetime
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAIN = "gos_MinidoracatVehicleManagerOwnership"
GMD = "global_mod_data.bin"
SHARD_MAX = 60
LEDGER_RE = re.compile(rf"^{MAIN}(?:_(\d+))?\.bin$")
LUA_ROOTS = ("Lua", "mod_storage/minidoracatvehiclemanagerfor42")
TABLES = ("recordsByOid", "ownerActivity", "knownUsers", "quotaOverrides", "pendingRebindByLegacyKey",
          "migratedLegacyIds", "identityBindings", "guardOverrides", "rvStays", "meta", "sentinel")
ACTIONS = ("restore", "verify", "accept_loss", "orphan_release")
ACCEPTABLE_FLAGS = {"", "LEDGER_RECORDS_MISSING", "LEDGER_SHARD_MISSING"}
CODE_TTL = 300
CODE_TRIES = 3
CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
OK, FAIL, DENIED, UNSAFE, ENGINE = 0, 1, 2, 3, 4


class Stop(Exception):
    def __init__(self, code, cause, msg=""):
        super().__init__(f"{cause}: {msg}" if msg else cause)
        self.code, self.cause, self.msg = code, cause, msg


# ------------------------------------------------------------------ 基本工具 ---
def now():
    return time.time()


def iso(t=None):
    return datetime.datetime.fromtimestamp(now() if t is None else t, datetime.UTC).isoformat(timespec="seconds")


def canon(obj):
    return json.dumps(obj, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def sha_text(s):
    return hashlib.sha256(s.encode("utf-8")).hexdigest()


def sha_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def strict_json(text):
    """拒重複鍵、NaN/Infinity；頂層須為物件。"""
    def pairs(items):
        out = {}
        for k, v in items:
            if k in out:
                raise ValueError(f"重複鍵 {k}")
            out[k] = v
        return out

    def bad(c):
        raise ValueError(f"不接受 {c}")
    obj = json.loads(text, object_pairs_hook=pairs, parse_constant=bad)
    if not isinstance(obj, dict):
        raise json.JSONDecodeError("頂層必須是 JSON 物件", text, 0)
    return obj


def read_json(p):
    return strict_json(Path(p).read_text(encoding="utf-8-sig"))


def write_json(p, obj):
    """原子替換。暫存檔由 mkstemp 獨佔建立：POSIX 一律 0o600（umask 只能更窄），Windows 沿用資料夾繼承的 ACL，不另改。"""
    p = Path(p)
    fd, tmp = tempfile.mkstemp(prefix=p.name + ".", suffix=".tmp", dir=p.parent)
    try:
        with open(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(json.dumps(obj, ensure_ascii=False, indent=2) + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, p)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def is_link(p):
    """symlink 或 Windows reparse point（含 junction）。"""
    st = os.lstat(p)
    return stat.S_ISLNK(st.st_mode) or bool(getattr(st, "st_file_attributes", 0) & 0x400)


def same_path(a, b):
    return os.path.normcase(os.path.realpath(a)) == os.path.normcase(os.path.realpath(b))


def overlaps(a, b):
    a, b = Path(os.path.realpath(a)), Path(os.path.realpath(b))
    na, nb = os.path.normcase(str(a)), os.path.normcase(str(b))
    return na == nb or na.startswith(nb.rstrip("\\/") + os.sep) or nb.startswith(na.rstrip("\\/") + os.sep)


def make_readonly(root):
    for d, _, fs in os.walk(root):
        for f in fs:
            os.chmod(os.path.join(d, f), stat.S_IREAD)


def rmtree(p):
    def fix(func, path, _exc):
        os.chmod(path, stat.S_IWRITE)
        func(path)
    if Path(p).exists():
        shutil.rmtree(p, onexc=fix) if sys.version_info >= (3, 12) else shutil.rmtree(p, onerror=fix)


def account():
    """目前 OS 帳號（取自行程 token，不信環境變數）。"""
    if os.name == "nt":
        buf, n = ctypes.create_unicode_buffer(512), ctypes.c_ulong(512)
        if ctypes.windll.secur32.GetUserNameExW(2, buf, ctypes.byref(n)):
            return buf.value.lower()
        n = ctypes.c_ulong(512)
        if ctypes.windll.advapi32.GetUserNameW(buf, ctypes.byref(n)):
            return buf.value.lower()
        raise Stop(DENIED, "ACCOUNT_UNKNOWN", "無法取得目前主機帳號")
    import pwd
    return pwd.getpwuid(os.geteuid()).pw_name


def operator_name(owner, delegated):
    """Linux 維護程序仍以服主執行；交由其他登入者操作時，只採信核心的原登入身分。"""
    me = account()
    if os.name == "nt":
        return me
    if me != owner:
        raise Stop(DENIED, "OWNER_ONLY", "Linux 工具必須以工作區擁有者帳號執行")
    import pwd
    try:
        uid = int(Path("/proc/self/loginuid").read_text().strip())
        if 0 <= uid < 4294967295:
            return pwd.getpwuid(uid).pw_name
    except (OSError, ValueError, KeyError, OverflowError) as e:
        if delegated:
            raise Stop(DENIED, "ACCOUNT_UNKNOWN", "無法核實 Linux 原登入者") from e
    if delegated:
        raise Stop(DENIED, "ACCOUNT_UNKNOWN", "多人操作需要有 Linux 登入稽核身分")
    return me


def lua_folder(server):
    """與 Export.lua X.folder() 相同的伺服器資料夾名。"""
    name = re.sub(r"[^A-Za-z0-9\-_]", "_", server)
    return "MinidoracatVehicleManager/" + (name or "default") + "/"


# ------------------------------------------------------------------ 封存範圍 ---
def collect(root, server):
    """回 {rel(posix): Path}。範圍：Server/<server>.ini 與 <server>_*、Saves/Multiplayer/<server>/、db/<server>.db、
    server-console.txt、Lua/、mod_storage/、mods/、Workshop/。範圍內出現 symlink 或 junction 一律拒絕。"""
    root = Path(root)
    files = {}

    def add(p):
        rel = p.relative_to(root).as_posix()
        cur = root
        for part in Path(rel).parts:
            cur = cur / part
            if is_link(cur):
                raise Stop(UNSAFE, "SYMLINK", f"拒絕連結：{cur}")
        if p.is_file():
            files[rel] = p
    srv = root / "Server"
    if srv.is_dir():
        key = os.path.normcase(server)  # Windows 檔名不分大小寫，SRV.ini 也是 srv 的設定
        for p in sorted(srv.iterdir()):
            n = os.path.normcase(p.name)
            if n == key + ".ini" or n.startswith(key + "_"):
                add(p)
    # SQLite 附屬檔只在存在時收；當機現場未 checkpoint 的 -wal/-journal 不能漏
    for single in ("server-console.txt", *(f"db/{server}.db{s}" for s in ("", "-wal", "-shm", "-journal"))):
        if (root / single).exists():
            add(root / single)
    for top in (f"Saves/Multiplayer/{server}", "Lua", "mod_storage", "mods", "Workshop"):
        base = root / top
        if not base.exists():
            continue
        cur = root
        for part in Path(top).parts:
            cur = cur / part
            if is_link(cur):
                raise Stop(UNSAFE, "SYMLINK", f"拒絕連結：{cur}")
        for d, dirs, fs in os.walk(base):
            for n in dirs + fs:
                if is_link(os.path.join(d, n)):
                    raise Stop(UNSAFE, "SYMLINK", f"拒絕連結：{os.path.join(d, n)}")
            for n in fs:
                files[(Path(d) / n).relative_to(root).as_posix()] = Path(d) / n
    return files


def world_rel(server, name=""):
    return f"Saves/Multiplayer/{server}/{name}" if name else f"Saves/Multiplayer/{server}"


def is_ledger_rel(rel, server):
    """帳本覆寫只准這些：主檔、分片、global_mod_data.bin（世界資料夾第一層）。"""
    head = world_rel(server) + "/"
    if not rel.startswith(head) or "/" in rel[len(head):]:
        return False
    name = rel[len(head):]
    return name == GMD or bool(LEDGER_RE.match(name))


def other_globals(path):
    """只讀 GlobalModData.java:215-251 的分段，不重編遊戲檔；哨兵以外須逐位元相同。"""
    raw = memoryview(path.read_bytes())
    if len(raw) < 8:
        return None
    digest = hashlib.sha256(raw[:8])
    pos, found = 8, False
    for _ in range(int.from_bytes(raw[4:8], "big")):
        end = pos + 4 + int.from_bytes(raw[pos:pos + 4], "big")
        width = int.from_bytes(raw[pos + 4:pos + 6], "big")
        if not 0 < width < 32768 or pos + 6 + width + 4 > end or end > len(raw):
            return None
        if raw[pos + 6:pos + 6 + width] == b"MinidoracatVehicleManagerSentinel":
            if found:
                return None
            found = True
        else:
            digest.update(raw[pos:end])
        pos = end
    return digest.hexdigest() if found and pos == len(raw) else None


def host_shards(files, server):
    """主機端每片查檔：{k: {"size","sha"}}（只列存在者）；k=0 為主檔。"""
    out = {}
    for rel, (size, sha) in files.items():
        if is_ledger_rel(rel, server):
            m = LEDGER_RE.match(rel.rsplit("/", 1)[1])
            if m:
                out[int(m.group(1) or 0)] = {"size": size, "sha": sha}
    return out


# ------------------------------------------------------------------ 停服檢查 ---
def _arg(cmd, pattern):
    m = re.search(pattern, cmd)
    return next((g for g in m.groups() if g), None) if m else None


def blocking(proc, cache, server):
    """proc=(pid, name, cmdline 或 None[, 行程擁有者家目錄或 None])。同 cachedir、同伺服器名的 PZ 專服算活動中；
    讀不到命令列的 PZ/java/無名行程、或推不出 cachedir 者一律保守算活動中。"""
    _pid, name, cmd = proc[:3]
    base = re.sub(r"\.exe$", "", (name or "").lower())
    pz = base.startswith("projectzomboid")  # Linux comm 截成 15 字（ProjectZomboid6）
    if cmd is None:
        return pz or base in ("java", "javaw", "", "?")
    if "zombie.network.GameServer" not in cmd and not pz:
        return False
    if os.path.normcase(_arg(cmd, r'-servername\s+(?:"([^"]+)"|(\S+))') or "servertest") != os.path.normcase(server):
        return False
    found = _arg(cmd, r'"-cachedir=([^"]+)"|-cachedir=(?:"([^"]+)"|([^\s"]+))')
    if not found:
        home = _arg(cmd, r'"-Duser\.home=([^"]+)"|-Duser\.home=(?:"([^"]+)"|([^\s"]+))') or (proc[3] if len(proc) > 3 else None)
        if not home:
            return True  # 預設 cachedir 取決於行程擁有者，不能拿本工具帳號的家目錄猜
        found = str(Path(home) / "Zomboid")
    return same_path(found, cache)


def processes():
    """[(pid, name, cmdline 或 None, 擁有者家目錄或 None)]。"""
    if os.name == "nt":
        # 直接跑 python 時 PowerShell 5.1 預設用 ANSI 碼頁輸出；強制無 BOM UTF-8，解碼失敗就當列不出（不 replace 掉路徑）
        ps = ("[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false; "
              "Get-CimInstance Win32_Process | Select-Object ProcessId,Name,CommandLine | ConvertTo-Json -Compress")
        try:
            r = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", ps], stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, text=True, encoding="utf-8", timeout=60, check=False)
            data = json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else None
        except (OSError, subprocess.SubprocessError, ValueError) as e:  # UnicodeDecodeError、JSONDecodeError 皆屬 ValueError
            raise Stop(UNSAFE, "PROCESS_LIST_UNAVAILABLE", f"無法列出行程，無法確認已停服：{e}") from e
        if data is None:
            raise Stop(UNSAFE, "PROCESS_LIST_UNAVAILABLE", "無法列出行程，無法確認已停服")
        data = data if isinstance(data, list) else [data]
        # shortcut: Windows 不查行程擁有者（GetOwner 逐一呼叫太慢），未帶 cachedir 的同名專服一律保守阻擋
        return [(d.get("ProcessId"), d.get("Name"), d.get("CommandLine"), None) for d in data]
    import pwd
    out = []
    for d in Path("/proc").glob("[0-9]*"):
        try:
            name = (d / "comm").read_text(encoding="utf-8", errors="replace").strip() or "?"
        except FileNotFoundError:
            continue
        except OSError:
            name = "?"
        try:
            args = (d / "cmdline").read_bytes().split(b"\0")
        except FileNotFoundError:
            continue
        except OSError:
            out.append((int(d.name), name, None, None))
            continue
        try:
            home = pwd.getpwuid(d.stat().st_uid).pw_dir
        except (KeyError, OSError):
            home = None
        # fsdecode 保留非 UTF-8 位元組（surrogateescape），路徑比對不會因 replace 失真
        cmd = " ".join(f'"{a}"' if " " in a else a for a in (os.fsdecode(x) for x in args if x))
        out.append((int(d.name), name, cmd, home))
    if not out:
        raise Stop(UNSAFE, "PROCESS_LIST_UNAVAILABLE", "無法列出行程，無法確認已停服")
    return out


def snapshot(files):
    out = {}
    for rel, p in files.items():
        try:
            st = p.stat()
            out[rel] = (st.st_size, st.st_mtime_ns)
        except FileNotFoundError:  # 例如 SQLite -shm 在等待期間消失：記成變動，不當內部錯誤
            out[rel] = None
    return out


def ensure_stopped(cache, server, settle=3.0):
    live = [p for p in processes() if blocking(p, cache, server)]
    if live:
        raise Stop(UNSAFE, "SERVER_RUNNING", "仍有專服或無法辨識的 PZ/java 行程：" + ", ".join(f"{p[0]}:{p[1]}" for p in live))
    a = snapshot(collect(cache, server))
    time.sleep(settle)
    if snapshot(collect(cache, server)) != a:
        raise Stop(UNSAFE, "STILL_WRITING", "世界檔仍在變動，請確認已停服並停止外部寫入")


# ------------------------------------------------------------------ 稽核 ---
def _audit_chain(path):
    prev, out = "0" * 64, []
    if path.exists():
        for i, line in enumerate(path.read_text(encoding="utf-8").splitlines()):
            try:
                rec = json.loads(line)
            except ValueError:
                rec = {}
            if rec.get("prev") != prev or rec.get("seq") != i:
                raise Stop(FAIL, "AUDIT_TAMPERED", f"稽核第 {i + 1} 行雜湊鏈不符")
            prev = sha_text(line)
            out.append(rec)
    return out, prev


def audit_records(path):
    """讀並驗雜湊鏈；被改過就停。"""
    return _audit_chain(path)[0]


def audit_append(path, event, **data):
    recs, prev = _audit_chain(path)
    line = canon({"seq": len(recs), "t": iso(), "prev": prev, "event": event, **data})
    try:
        with open(path, "a", encoding="utf-8", newline="\n") as f:
            f.write(line + "\n")
            f.flush()
            os.fsync(f.fileno())
    except OSError as e:
        raise Stop(FAIL, "AUDIT_WRITE_FAILED", str(e)) from e


# ------------------------------------------------------------------ 申請檔 ---
REQUEST_FIELDS = {"case": str, "action": str, "reason": str, "confirm": str, "backup": int, "shards": list, "orphan": str}
ACTION_FIELDS = {"backup": "restore", "shards": "accept_loss", "orphan": "orphan_release"}


def parse_request(text, *, online=False):
    """嚴格解析申請：未知欄位、重複鍵、型別錯、欄位與動作不符一律拒絕。回正規化 dict。"""
    try:
        obj = strict_json(text.removeprefix("\ufeff"))
    except ValueError as e:
        raise Stop(DENIED, "REQUEST_MALFORMED", str(e)) from e
    for k, v in obj.items():
        if k not in REQUEST_FIELDS:
            raise Stop(DENIED, "REQUEST_UNKNOWN_FIELD", k)
        if isinstance(v, bool) or not isinstance(v, REQUEST_FIELDS[k]):
            raise Stop(DENIED, "REQUEST_BAD_TYPE", k)
    for k in ("case", "action", "reason", "confirm"):
        if k not in obj:
            raise Stop(DENIED, "REQUEST_MISSING_FIELD", k)
    if obj["action"] not in ("",) + ACTIONS:
        raise Stop(DENIED, "REQUEST_BAD_ACTION", obj["action"])
    for k, act in ACTION_FIELDS.items():
        if k in obj and obj["action"] != act:
            raise Stop(DENIED, "REQUEST_FIELD_ACTION_MISMATCH", f"{k} 只用於 {act}")
    if "shards" in obj and not all(isinstance(x, int) and not isinstance(x, bool) and 1 <= x <= SHARD_MAX for x in obj["shards"]):
        raise Stop(DENIED, "REQUEST_BAD_TYPE", "shards 須為 1–60 的整數")
    if "shards" in obj and len(set(obj["shards"])) != len(obj["shards"]):
        raise Stop(DENIED, "REQUEST_BAD_TYPE", "shards 重複")
    if "backup" in obj and not 1 <= obj["backup"] <= 9999:
        raise Stop(DENIED, "REQUEST_BAD_TYPE", "backup 須為 1–9999 的整數")
    if not online and obj["action"] == "restore" and "backup" not in obj:
        raise Stop(DENIED, "REQUEST_MISSING_FIELD", "restore 要填 backup 編號")
    if obj["action"] == "orphan_release" and not obj.get("orphan"):
        raise Stop(DENIED, "REQUEST_MISSING_FIELD", "orphan_release 要填 orphan")
    if obj["action"] and not obj["reason"].strip():
        raise Stop(DENIED, "REQUEST_MISSING_FIELD", "reason 不可空白")
    if len(obj["reason"]) > 500 or any(c in obj["reason"] for c in "\r\n\0"):
        raise Stop(DENIED, "REQUEST_BAD_TYPE", "reason 限單行 500 字內")
    if "shards" in obj:
        obj["shards"] = sorted(obj["shards"])
    return obj


def request_core(req):
    return {k: v for k, v in req.items() if k != "confirm"}


# ------------------------------------------------------------------ 一次性碼 ---
def norm_code(code):
    return re.sub(r"[\s\-]", "", code or "").upper()


def code_hash(salt, code, binding):
    return hashlib.sha256(f"{salt}:{norm_code(code)}:{binding}".encode()).hexdigest()


def issue_code(binding, operator, t=None):
    t = now() if t is None else t
    code = "-".join("".join(secrets.choice(CODE_ALPHABET) for _ in range(4)) for _ in range(3))
    salt = secrets.token_hex(16)
    return code, {"salt": salt, "hash": code_hash(salt, code, binding), "binding": binding, "operator": operator,
                  "issued": t, "expires": t + CODE_TTL, "tries": 0}


def check_code(entry, code, binding, operator, t=None):
    """回 None＝通過；否則回拒絕原因。呼叫端負責累計 tries。"""
    t = now() if t is None else t
    if entry is None:
        return "NO_CODE"
    if entry["tries"] >= CODE_TRIES:
        return "CODE_LOCKED"
    if t > entry["expires"]:
        return "CODE_EXPIRED"
    if entry["operator"] != operator:
        return "CODE_OPERATOR_MISMATCH"
    if entry["binding"] != binding:
        return "CASE_CHANGED"
    if not hmac.compare_digest(entry["hash"], code_hash(entry["salt"], code, binding)):
        return "CODE_WRONG"
    return None


# ------------------------------------------------------------------ 判定 ---
def facts(r):
    """引擎回報中用來比對與綁定的部分（去掉 runner 細節）。"""
    if not r.get("ok"):
        return {"ok": False, "error": r.get("error", "ENGINE_FAILED")}
    keep = ("ok", "ready", "ledgerId", "revision", "sentinelId", "sentinelRevision", "expected", "records", "mainFlag",
            "sentinelFlag", "fault", "checkBroken", "gosLimit", "counts", "schema", "worldVersion", "digest", "tableDigests",
            "lossAccepted", "reserved", "reservedNames", "sizesMatch")
    f = {k: r.get(k) for k in keep}
    f["shards"] = sorted(r.get("shards") or [], key=lambda s: s.get("k", 0))
    f["orphans"] = sorted(r.get("orphans") or [])
    return f


def flags(f):
    return [x for x in (f.get("mainFlag"), f.get("sentinelFlag"), f.get("fault")) if x]


def healthy(f):
    return bool(f.get("ok") and f.get("ready") and not flags(f))


def corrupt_evidence(k, info, faults):
    """只認空檔、明顯壞檔頭，或兩次同類且可歸屬到本片讀取區間的格式錯誤；打不開不算。"""
    if info.get("size") == 0:
        return "0 B"
    head = info.get("head", b"")
    if info.get("size", 0) < 8:
        return "檔頭不完整"
    if head[:4] != b"GLOS":
        return "檔頭不是 GLOS"
    hits = [next((x for x in run if x.get("k") == k and x.get("proven") is True), None) for run in faults]
    if len(hits) == 2 and all(hits) and hits[0].get("kind") == hits[1].get("kind"):
        return f"兩次引擎例外：{hits[0].get('message', '')[:120]}"
    return None


def assess_accept_loss(f, host, heads, faults, chosen=()):
    """accept_loss 能否進行。回 (阻擋原因 list, 缺片 list, 可選整片損毀 {k: 證據})。
    host={k:{size,sha}, "gmd":bool}（k=0 主檔），heads={k: 檔頭 8 bytes}，faults=每次 inspect 的 runner.loadFaults。"""
    block, missing, corrupt = [], [], {}
    if not f.get("ok"):
        return ["INSPECT_FAILED"], [], {}
    if f.get("checkBroken"):
        block.append("CHECK_UNAVAILABLE")
    if f.get("gosLimit"):
        block.append("GOS_LIMIT")
    if 0 not in host or "LEDGER_MAIN_MISSING" in flags(f):
        block.append("MAIN_MISSING")
    if not host.get("gmd"):
        block.append("SENTINEL_MISSING")
    if not f.get("ledgerId") or f.get("ledgerId") != f.get("sentinelId"):
        block.append("LEDGER_ID_CONFLICT")
    if f.get("revision") != f.get("sentinelRevision"):
        block.append("REVISION_CONFLICT")
    for x in flags(f):
        if x not in ACCEPTABLE_FLAGS:
            block.append(f"FLAG_NOT_ACCEPTABLE:{x}")
    if not flags(f):
        block.append("NOTHING_TO_ACCEPT")
    seen = set()
    for s in f.get("shards", []):
        k, state = s.get("k"), s.get("state")
        seen.add(k)
        present = k in host
        if state in ("unknown", "limit", "duplicate"):
            block.append(f"SHARD_{k}_{state.upper()}")
        elif state == "missing":
            if present:
                block.append(f"SHARD_{k}_HOST_ENGINE_DISAGREE")
            else:
                missing.append(k)
        elif state == "unreadable":
            if not present:
                block.append(f"SHARD_{k}_HOST_ENGINE_DISAGREE")
                continue
            info = dict(host[k], head=heads.get(k, b""))
            if info["size"] >= 8 and info["head"][:4] == b"GLOS" and int.from_bytes(info["head"][4:8], "big") > (f.get("worldVersion") or 0):
                block.append(f"SHARD_{k}_NEWER_VERSION")
                continue
            ev = corrupt_evidence(k, info, faults)
            if ev:
                corrupt[k] = ev
            if k not in chosen:
                block.append(f"SHARD_{k}_UNREADABLE" + ("_CHOOSE_DROP" if ev else "_FIX_FIRST"))
        elif state in ("read", "new"):
            if (state == "read") != present:
                block.append(f"SHARD_{k}_HOST_ENGINE_DISAGREE")
        else:
            block.append(f"SHARD_{k}_STATE_{state}")
    for k in host:
        if isinstance(k, int) and k > 0 and k not in seen:
            block.append(f"SHARD_{k}_NOT_INSPECTED")
    for k in chosen:
        if k not in corrupt:
            block.append(f"SHARD_{k}_NOT_PROVEN_CORRUPT")
    return block, sorted(missing), corrupt


def verify_ignored(rel, server):
    """verify 比對整套檔時唯一可不同的：主檔與 global_mod_data.bin（記號在內，內容另以引擎摘要核對）、
    診斷日誌，以及 Lua 資料夾裡線上收件與給人看的匯出（vehicles.json 由帳本導出、不回寫）。"""
    if rel in (world_rel(server, MAIN + ".bin"), world_rel(server, GMD), "server-console.txt"):
        return True
    name = rel.rsplit("/", 1)[-1]
    return any(rel == f"{root}/{lua_folder(server)}{name}" and (name == "vehicles.json" or name.startswith("recovery."))
               for root in LUA_ROOTS)


def manifest_diff(base, inc, server):
    """兩份封存清冊中，除 verify_ignored 外有差異（含增減）的檔。"""
    return sorted(r for r in set(base) | set(inc) if not verify_ignored(r, server) and base.get(r) != inc.get(r))


def assess_verify(f, baselines, inc_meta, server):
    """事前獨立清冊：只認本工具在停服時從原服直接建立、早於事故封存的 baseline（不認 import-backup）。
    同帳本、同版次、資料摘要逐表相同（摘要不含 recovery 記號），且整套檔清冊除 verify_ignored 外逐位元組相同，
    才能只清記號；有任何其他差異就視為可能混代。baselines 每筆須帶 files（封存清冊）。回 (阻擋, 清冊 id)。"""
    if not f.get("ok"):
        return ["INSPECT_FAILED"], None
    block = [b for b, c in (("CHECK_UNAVAILABLE", f.get("checkBroken")), ("GOS_LIMIT", f.get("gosLimit")),
                            ("NOTHING_TO_VERIFY", not flags(f))) if c]
    if not f.get("sizesMatch") or f.get("fault") or any(s["state"] != "read" for s in f["shards"]):
        block.append("SHARD_METADATA_MISMATCH")
    data = [b for b in baselines if b["kind"] == "baseline" and b["id"] < inc_meta["id"]
            and b.get("otherGlobals") and b["otherGlobals"] == inc_meta.get("otherGlobals")
            and b["ledgerId"] == f.get("ledgerId") and b["revision"] == f.get("revision") and b["digest"] == f.get("digest")
            and b["tableDigests"] == f.get("tableDigests") and b["counts"] == f.get("counts")]
    match = [b for b in data if not manifest_diff(b["files"], inc_meta["files"], server)]
    if not data:
        block.append("NO_MATCHING_BASELINE")
    elif not match:
        diff = manifest_diff(data[-1]["files"], inc_meta["files"], server)
        block.append(f"FILES_DIFFER_FROM_BASELINE:{len(diff)}:" + ",".join(diff[:5]))
    return block, (match[-1]["id"] if match else None)


def diff_tables(before, after, allowed):
    """回不在 allowed 卻變了的表。缺鍵也算變動。"""
    keys = set(before or {}) | set(after or {})
    return sorted(k for k in keys if k not in allowed and (before or {}).get(k) != (after or {}).get(k))


def allowed_tables(action, steam):
    if action == "accept_loss":
        return {"meta", "sentinel"} | ({"identityBindings"} if steam else set())
    if action == "orphan_release":
        return {"meta", "sentinel"}
    return set()


def check_applied(action, inc, r, plan, steam):
    """寫入後的引擎回報是否只含核准差異。回錯誤 list。"""
    f = facts(r)
    if not f.get("ok"):
        return [f"ENGINE: {f.get('error')}"]
    err = []
    if not f["ready"]:
        err.append("NOT_READY")
    if flags(f):
        err.append("FLAGS_REMAIN:" + ",".join(flags(f)))
    if set(f.get("tableDigests") or {}) != set(TABLES):
        err.append("TABLE_DIGESTS_INCOMPLETE")
    if f["ledgerId"] != inc["ledgerId"] or f["sentinelId"] != inc["ledgerId"]:
        err.append("LEDGER_ID_CHANGED")
    if f["revision"] != f["sentinelRevision"]:
        err.append("REVISION_CONFLICT")
    want_rev = inc["revision"] + (0 if action == "verify" else 1)
    if f["revision"] != want_rev:
        err.append(f"REVISION {f['revision']} != {want_rev}")
    bad = diff_tables(inc.get("tableDigests"), f.get("tableDigests"), allowed_tables(action, steam))
    if bad:
        err.append("UNAPPROVED_TABLE_CHANGE:" + ",".join(bad))
    if action == "accept_loss":
        if f["records"] != plan["records"] or f["expected"] != plan["records"]:
            err.append(f"RECORDS {f['records']}/{f['expected']} != {plan['records']}")
        if not f.get("lossAccepted"):
            err.append("LOSS_NOT_MARKED")
    if action == "orphan_release" and plan["orphan"] in f["orphans"]:
        err.append("ORPHAN_NOT_RELEASED")
    if action == "verify" and f.get("digest") != inc.get("digest"):
        err.append("DIGEST_CHANGED")
    return err


def check_reread(ref, r):
    """候選重開驗讀：可就緒、無記號、資料摘要與寫入後相同。"""
    f = facts(r)
    if not f.get("ok"):
        return [f"ENGINE: {f.get('error')}"]
    err = []
    if not healthy(f):
        err.append("NOT_READY_OR_FLAGGED:" + ",".join(flags(f)))
    if not f.get("sizesMatch") or f["expected"] != f["records"] or f["sentinelRevision"] != f["revision"]:
        err.append("REREAD_METADATA_MISMATCH")
    for k in ("ledgerId", "revision", "digest", "tableDigests", "counts", "orphans"):
        if f.get(k) != ref.get(k):
            err.append(f"{k.upper()}_DIFFERS")
    return err


# ------------------------------------------------------------------ 工作區 ---
class Workspace:
    def __init__(self, cache, server):
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", server or "") or server.endswith("."):
            raise Stop(UNSAFE, "BAD_SERVER_NAME", server)
        self.cache = Path(os.path.realpath(cache))
        self.server = server
        self.root = self.cache / "vm-recovery" / server
        self.world = self.cache / world_rel(server)
        self.audit = self.root / "audit.jsonl"
        self.request = self.root / "recovery.request.json"
        self.status_path = self.root / "recovery.status.json"
        self.lock_path = self.root / ".lock"
        self.config = None
        self.operator = None

    # 權限 ---------------------------------------------------------------
    def init(self, game, steam):
        me = account()
        if operator_name(me, False) != me:
            raise Stop(DENIED, "OWNER_ONLY", "請服主本人登入初始化")
        if (self.root / "config.json").exists():
            raise Stop(DENIED, "ALREADY_INITIALIZED", str(self.root))
        if not self.world.is_dir():
            raise Stop(UNSAFE, "WORLD_MISSING", str(self.world))
        game = Path(os.path.realpath(game))
        if overlaps(game, self.cache):
            raise Stop(UNSAFE, "PATH_OVERLAP", "遊戲目錄與 cachedir 重疊")
        for p in (self.cache / "vm-recovery", self.root):
            if p.exists() and is_link(p):
                raise Stop(UNSAFE, "SYMLINK", str(p))
        self.root.mkdir(parents=True, exist_ok=True)
        if is_link(self.root):
            raise Stop(UNSAFE, "SYMLINK", str(self.root))
        if os.name != "nt":
            if os.stat(self.root).st_uid != os.geteuid():
                raise Stop(UNSAFE, "WORKSPACE_PERMISSIONS", f"工作區資料夾屬於其他帳號：{self.root}")
            os.chmod(self.root, 0o700)
        self.lock()  # 多個帳號同時 init 時只有一個能設定服主
        try:
            if (self.root / "config.json").exists():
                raise Stop(DENIED, "ALREADY_INITIALIZED", str(self.root))
            write_json(self.root / "config.json", {"server": self.server, "cache": str(self.cache), "game": str(game),
                                                   "steam": bool(steam), "owner": me, "accounts": [me], "created": iso()})
            audit_append(self.audit, "init", operator=me, game=str(game), steam=bool(steam))
        finally:
            self.unlock()

    def load(self):
        cfgp = self.root / "config.json"
        if not cfgp.exists():
            raise Stop(DENIED, "NOT_INITIALIZED", f"先執行 init：{self.root}")
        for p in (self.cache / "vm-recovery", self.root, cfgp):
            if is_link(p):
                raise Stop(UNSAFE, "SYMLINK", str(p))
        # shortcut: Windows 只靠工作區所在使用者設定檔的 ACL，未逐一檢查 DACL；多人共用主機時請另設資料夾權限。
        st = None if os.name == "nt" else (os.stat(self.root), os.stat(cfgp))
        # 工作區只准擁有者進出（init 設 700）：群組可進就能改子資料夾裡的案件與稽核
        if st and (st[0].st_mode & 0o077 or st[1].st_mode & 0o022):
            raise Stop(UNSAFE, "WORKSPACE_PERMISSIONS", "工作區須為 chmod 700、config.json 不可被其他帳號寫入")
        self.config = read_json(cfgp)
        if not same_path(self.config["cache"], self.cache) or self.config["server"] != self.server:
            raise Stop(DENIED, "WRONG_SERVER", "工作區屬於其他伺服器或 cachedir")
        if st:
            import pwd
            try:
                owner = pwd.getpwnam(self.config["owner"]).pw_uid
            except KeyError:
                owner = None
            if any(s.st_uid not in (owner, 0) for s in st):
                raise Stop(UNSAFE, "WORKSPACE_PERMISSIONS", "工作區或 config.json 不屬於服主帳號")
        me = operator_name(self.config["owner"], len(self.config["accounts"]) > 1)
        if me not in self.config["accounts"]:
            raise Stop(DENIED, "NOT_AUTHORIZED", f"主機帳號 {me} 未獲此伺服器的維護授權")
        self.operator = me
        audit_records(self.audit)
        return self

    def grant(self, who, add):
        if self.operator != self.config["owner"]:
            raise Stop(DENIED, "OWNER_ONLY", "只有服主帳號能調整授權")
        who = who.lower() if os.name == "nt" else who
        if os.name != "nt" and add:
            operator_name(self.config["owner"], True)
            import pwd
            try:
                pwd.getpwnam(who)
            except KeyError as e:
                raise Stop(DENIED, "ACCOUNT_UNKNOWN", "無此 Linux 帳號") from e
        accts = [a for a in self.config["accounts"] if a != who] + ([who] if add else [])
        if self.config["owner"] not in accts:
            raise Stop(DENIED, "OWNER_ONLY", "不能移除服主")
        self.config["accounts"] = accts
        audit_append(self.audit, "grant" if add else "revoke", operator=self.operator, account=who)
        write_json(self.root / "config.json", self.config)

    def lock(self):
        try:
            fd = os.open(self.lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        except FileExistsError as e:
            raise Stop(DENIED, "BUSY", f"另一個操作進行中；確認沒有其他工具在跑後刪除 {self.lock_path}") from e
        os.write(fd, f"{os.getpid()} {iso()}\n".encode())
        os.close(fd)

    def unlock(self):
        self.lock_path.unlink(missing_ok=True)

    # 狀態 ---------------------------------------------------------------
    def status(self, state, cause="", case=None, action="", candidate="", nxt=""):
        f = (case or {}).get("facts", {})
        obj = {"case": (case or {}).get("id", ""), "ledgerId": f.get("ledgerId") or "", "revision": f.get("revision"),
               "state": state, "cause": cause, "action": action, "candidate": candidate, "next": nxt, "updated": iso()}
        write_json(self.status_path, obj)
        return obj

    def current_case(self):
        p = self.root / "cases" / "current"
        if not p.exists():
            raise Stop(DENIED, "NO_CASE", "沒有進行中的案件，先執行 check")
        cid = p.read_text(encoding="utf-8").strip()
        events = audit_records(self.audit)
        opened = next((r for r in reversed(events) if r["event"] in ("case_open", "check_healthy")), None)
        if not opened or opened.get("case") != cid or not re.fullmatch(r"[0-9a-f-]{36}", cid):
            raise Stop(DENIED, "NO_CASE", "案件已失效，請重新 check")
        directory = p.parent / cid
        case = read_json(directory / "case.json")
        report = read_json(directory / "report.json")
        digest = sha_text(canon(report))
        if (case.get("id") != cid or case.get("reportDigest") != digest or opened["reportDigest"] != digest
                or any(k != "state" and case.get(k) != v for k, v in report.items())
                or case["steam"] != self.config["steam"] or case["cache"] != str(self.cache) or case["server"] != self.server):
            raise Stop(FAIL, "CASE_TAMPERED", "案件、報告或簽發環境與稽核不符")
        return case

    def save_case(self, case):
        write_json(self.root / "cases" / case["id"] / "case.json", case)

    # 封存 ---------------------------------------------------------------
    def archive(self, src, kind):
        src = Path(os.path.realpath(src))
        # 現場封存的來源就是 cachedir（工作區在 cachedir/vm-recovery，不在封存範圍內）；匯入的備份不可與原服或工作區重疊
        if kind == "import" and (overlaps(src, self.root) or overlaps(src, self.world) or same_path(src, self.cache)):
            raise Stop(UNSAFE, "PATH_OVERLAP", "備份來源不可指回原世界或工作區")
        files = collect(src, self.server)
        if f"Server/{self.server}.ini" not in files or not any(r.startswith(world_rel(self.server) + "/") for r in files):
            raise Stop(UNSAFE, "INCOMPLETE_SOURCE", f"{src} 缺 Server/{self.server}.ini 或世界資料夾")
        if "server-console.txt" not in files:  # 隔離專服靠它核對同版同 MOD
            raise Stop(UNSAFE, "CONSOLE_MISSING", f"{src} 缺原服最後一次執行的 server-console.txt")
        total = sum(p.stat().st_size for p in files.values())
        (self.root / "archives").mkdir(exist_ok=True)
        if shutil.disk_usage(self.root).free < total * 1.1 + (64 << 20):
            raise Stop(UNSAFE, "DISK_FULL", f"封存需要約 {total >> 20} MB")
        ids = [int(p.name) for p in (self.root / "archives").iterdir() if p.name.isdigit()]
        aid = max(ids, default=0) + 1
        dst = self.root / "archives" / f"{aid:04d}"
        dst.mkdir()
        manifest = {}
        for rel, p in files.items():
            h, n, out = hashlib.sha256(), 0, dst / "files" / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            with open(p, "rb") as i, open(out, "xb") as o:
                for b in iter(lambda: i.read(1 << 20), b""):
                    h.update(b)
                    o.write(b)
                    n += len(b)
                o.flush()
                os.fsync(o.fileno())
            manifest[rel] = [n, h.hexdigest()]
        # 第二次讀來源、讀封存：都要與第一次一致，否則表示仍有寫入或封存不完整
        if set(collect(src, self.server)) != set(manifest):
            raise Stop(UNSAFE, "SOURCE_CHANGED", "封存期間來源檔案增減")
        for rel, (_n, h) in manifest.items():
            if sha_file(files[rel]) != h:
                raise Stop(UNSAFE, "SOURCE_CHANGED", f"封存期間來源變動：{rel}")
            if sha_file(dst / "files" / rel) != h:
                raise Stop(FAIL, "ARCHIVE_CORRUPT", rel)
        heads = {}
        for rel in manifest:
            if is_ledger_rel(rel, self.server):
                with open(dst / "files" / rel, "rb") as fh:
                    heads[rel] = fh.read(8).hex()
        global_file = dst / "files" / world_rel(self.server, GMD)
        meta = {"id": aid, "kind": kind, "created": iso(), "operator": self.operator, "source": str(src),
                "server": self.server, "files": manifest, "heads": heads,
                "otherGlobals": other_globals(global_file) if global_file.is_file() else None}
        write_json(dst / "archive.json", meta)
        make_readonly(dst)
        audit_append(self.audit, "archive", operator=self.operator, archive=aid, kind=kind, source=str(src),
                     digest=sha_text(canon(meta)), files=len(manifest), bytes=total)
        return meta

    def archive_meta(self, aid, deep=False):
        d = self.root / "archives" / f"{aid:04d}"
        try:
            meta = read_json(d / "archive.json")
        except (OSError, ValueError) as e:
            raise Stop(FAIL, "ARCHIVE_MISSING", f"封存 {aid}") from e
        rec = [r for r in audit_records(self.audit) if r["event"] == "archive" and r.get("archive") == aid]
        if not rec or rec[-1]["digest"] != sha_text(canon(meta)):
            raise Stop(FAIL, "ARCHIVE_TAMPERED", f"封存 {aid} 與稽核不符")
        if deep:
            for rel, (_n, h) in meta["files"].items():
                if sha_file(d / "files" / rel) != h:
                    raise Stop(FAIL, "ARCHIVE_TAMPERED", f"封存 {aid}：{rel}")
        return meta

    def source_unchanged(self, meta):
        files = collect(self.cache, self.server)
        if set(files) != set(meta["files"]):
            raise Stop(UNSAFE, "SOURCE_CHANGED", "封存後來源檔案增減，請重新 check")
        for rel, (n, h) in meta["files"].items():
            if files[rel].stat().st_size != n or sha_file(files[rel]) != h:
                raise Stop(UNSAFE, "SOURCE_CHANGED", f"封存後來源變動：{rel}，請重新 check")

    def materialize(self, src_dir, manifest, dst, skip=lambda rel: False):
        """從封存或候選建一份全新的 cache（目錄不可已存在），逐檔驗雜湊。"""
        if dst.exists():
            raise Stop(FAIL, "WORK_EXISTS", str(dst))
        need = sum(n for rel, (n, _h) in manifest.items() if not skip(rel))
        dst.parent.mkdir(parents=True, exist_ok=True)
        if shutil.disk_usage(dst.parent).free < need * 1.1 + (64 << 20):
            raise Stop(UNSAFE, "DISK_FULL", f"副本需要約 {need >> 20} MB")
        for rel, (_n, h) in manifest.items():
            if skip(rel):
                continue
            out = dst / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src_dir / rel, out)
            if sha_file(out) != h:
                raise Stop(FAIL, "COPY_MISMATCH", rel)
        return dst

    def baselines_with_files(self):
        """verify 用：清冊連同封存檔案清單（封存與稽核須一致）。"""
        out = []
        for b in self.backups():
            if b["kind"] == "baseline":
                meta = self.archive_meta(b["id"])
                out.append(dict(b, files=meta["files"], otherGlobals=meta["otherGlobals"]))
        return out

    def backups(self):
        """經兩次 inspect 驗明健康、且與稽核一致的整套備份。"""
        out = []
        for r in audit_records(self.audit):
            if r["event"] == "baseline":
                out = [b for b in out if b["id"] != r["archive"]] + [{
                    "id": r["archive"], "created": r["t"], "ledgerId": r["ledgerId"], "revision": r["revision"],
                    "digest": r["digest"], "tableDigests": r["tableDigests"], "counts": r["counts"], "kind": r["kind"]}]
        return out


# ------------------------------------------------------------------ 引擎 ---
def engine(ctx, cache, action, **kw):
    try:
        sys.path.insert(0, str(HERE))
        import vm_engine
    except ImportError as e:
        return {"ok": False, "error": f"ENGINE_MISSING: {e}"}
    try:
        r = vm_engine.run(cache, ctx.server, Path(ctx.config["game"]), action, steam=bool(ctx.config["steam"]), **kw)
    except (OSError, ValueError, subprocess.SubprocessError) as e:
        return {"ok": False, "error": f"ENGINE_CRASH: {type(e).__name__}: {e}"}
    return r if isinstance(r, dict) else {"ok": False, "error": "ENGINE_BAD_RESULT"}


def keep_log(ctx, case_id, step, r):
    con = (r.get("runner") or {}).get("console")
    logs = ctx.root / "cases" / case_id / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    write_json(logs / f"{step}.json", {k: v for k, v in r.items()})
    if con and Path(con).is_file():
        shutil.copyfile(con, logs / f"{step}.console.txt")


def inspect_pair(ctx, src_dir, manifest, work, tag, reopen=False):
    """兩份各自從封存建立的副本各 inspect 一次。reopen=True 時第二份改用第一份存回的帳本檔（存後另開重驗）。"""
    out = []
    try:
        for i in (1, 2):
            dst = ctx.materialize(src_dir, manifest, work / f"{tag}{i}")
            if i == 2 and reopen:
                for rel in ledger_rels_in(dst, ctx.server):
                    (dst / rel).unlink()
                for rel in ledger_rels_in(work / "saved", ctx.server):
                    shutil.copyfile(work / "saved" / rel, dst / rel)
            r = engine(ctx, dst, "inspect")
            keep_log(ctx, work.name, f"{tag}{i}", r)
            out.append(r)
            if i == 1 and reopen:
                (work / "saved" / world_rel(ctx.server)).mkdir(parents=True)
                for rel in ledger_rels_in(dst, ctx.server):
                    (dst / rel).rename(work / "saved" / rel)
            rmtree(dst)
        return out
    finally:
        rmtree(work)


def ledger_rels_in(root, server):
    d = Path(root) / world_rel(server)
    return sorted(world_rel(server, p.name) for p in d.iterdir() if is_ledger_rel(world_rel(server, p.name), server))


def load_faults(*rs):
    return [list((r.get("runner") or {}).get("loadFaults") or []) for r in rs]


# ------------------------------------------------------------------ 報告 ---
STATE_TEXT = {"read": "已讀", "new": "未建", "missing": "缺檔", "unreadable": "讀不到", "unknown": "查不了",
              "limit": "超過系統上限", "duplicate": "重複"}


def report_text(case):
    f, lines = case["facts"], []
    lines.append(f"車籍復原報告　案件 {case['id']}　{case['created']}")
    lines.append(f"伺服器 {case['server']}；操作者 {case['operator']}；封存編號 {case['archive']}（原世界未更動）")
    if not f.get("ok"):
        lines.append(f"引擎檢查失敗：{f.get('error')}")
    else:
        lines.append(f"帳本 {f.get('ledgerId')} 版次 {f.get('revision')}；哨兵 {f.get('sentinelId')} 版次 {f.get('sentinelRevision')}")
        lines.append(f"警示：主檔 {f.get('mainFlag') or '無'}；哨兵 {f.get('sentinelFlag') or '無'}；本次載入 {f.get('fault') or '無'}")
        exp = f.get("expected")
        lines.append(f"車籍：原記 {exp if exp is not None else '原數未知'} 筆 → 實讀 {f.get('records')} 筆"
                     + ("（可能全失）" if f.get("records") == 0 else ""))
        for s in f.get("shards", []):
            host = case["host"].get(str(s["k"]))
            lines.append(f"  第 {s['k']} 片：{STATE_TEXT.get(s.get('state'), s.get('state'))}；預期 {s.get('expected')}，實讀 {s.get('records')}；"
                         + (f"主機檔 {host['size']} B" if host else "主機無檔"))
        lines.append("各表筆數：" + "、".join(f"{k}={v}" for k, v in sorted((f.get("counts") or {}).items())))
        if f.get("orphans"):
            lines.append(f"只剩見證待核的車：{len(f['orphans'])} 台（逐台用 orphan_release 另案處理）")
            lines.extend(f"  {key}" for key in f["orphans"])
        if f.get("reservedNames"):
            lines.append("待核實的保留帳號：" + canon(f["reservedNames"]))
    if not case["agree"]:
        lines.append("兩次獨立檢查結果不一致：除還原備份外不開放任何處理。")
    lines.append("未能核實：名額與分享的損失範圍、沒載入的車、外部整合狀態。vehicles.json 只供查閱。")
    lines.append("可選途徑：")
    for act, info in case["routes"].items():
        lines.append(f"  {act}：" + ("可用" if not info["block"] else "不可用（" + "、".join(info["block"]) + "）")
                     + (f"；{info['note']}" if info.get("note") else ""))
    if case.get("suggestion"):
        lines.append(f"線上已受理的申請建議：{case['suggestion']['action']}（只當參考，仍須本機確認）")
    lines.append(f"下一步：編輯 {case['request']}，填 action 與 reason，再執行 apply。")
    return "\n".join(lines) + "\n"


def online_suggestion(src_dir, server, f, root):
    """只帶入本版引擎收過的線上意向；沒有選定編號的 restore 仍須由主機補齊。"""
    if root not in ("Lua", "mod_storage"):
        return None
    d = src_dir / LUA_ROOTS[int(root == "mod_storage")] / lua_folder(server)
    try:
        req = parse_request((d / "recovery.request.json").read_text(encoding="utf-8"), online=True)
        st = read_json(d / "recovery.status.json")
    except (OSError, ValueError, Stop):
        return None
    if (st.get("state") == "submitted" and st.get("case") == req["case"] and f.get("ledgerId")
            and st.get("ledgerId") == f["ledgerId"] and set(req) <= {"case", "action", "reason", "confirm", "backup"}
            and req["confirm"] == "" and req["action"] in ("restore", "verify", "accept_loss")
            and st.get("action") == req["action"] and st.get("backup") == req.get("backup")):
        return {k: req[k] for k in ("action", "reason", "backup") if k in req}
    return None


# ------------------------------------------------------------------ 命令 ---
def routes(f, agree, host, heads, faults, backups, verify):
    r = {"restore": {"block": [] if backups else ["NO_HEALTHY_BACKUP"],
                     "note": "可選編號：" + ",".join(str(b["id"]) for b in backups) if backups else ""}}
    if not agree:
        for a in ("verify", "accept_loss", "orphan_release"):
            r[a] = {"block": ["INSPECT_UNSTABLE"]}
        return r
    vb, bid = verify
    r["verify"] = {"block": vb, "note": f"清冊 {bid}" if bid else ""}
    ab, missing, corrupt = assess_accept_loss(f, host, heads, faults, chosen=())
    note = []
    if missing:
        note.append("確定缺檔：" + ",".join(map(str, missing)))
    if corrupt:
        note.append("可明選整片損失：" + ",".join(f"{k}（{v}）" for k, v in corrupt.items()))
    r["accept_loss"] = {"block": [b for b in ab if not b.endswith("_CHOOSE_DROP")], "note": "；".join(note)}
    r["orphan_release"] = {"block": [] if healthy(f) and f.get("orphans") else ["NO_ORPHANS_OR_NOT_READY"]}
    return r


def host_view(meta, server):
    files = {rel: tuple(v) for rel, v in meta["files"].items()}
    host = host_shards(files, server)
    host["gmd"] = world_rel(server, GMD) in files
    heads = {k: bytes.fromhex(meta["heads"].get(world_rel(server, f"{MAIN}_{k}.bin"), "")) for k in host if isinstance(k, int) and k}
    return host, heads


def cmd_check(ctx, args):
    ensure_stopped(ctx.cache, ctx.server)
    meta = ctx.archive(ctx.cache, "incident")
    cid = str(uuid.uuid4())
    work = ctx.root / "work" / cid
    src = ctx.root / "archives" / f"{meta['id']:04d}" / "files"
    r1, r2 = inspect_pair(ctx, src, meta["files"], work, "check")
    f1, f2 = facts(r1), facts(r2)
    agree = f1 == f2
    current = ctx.root / "cases" / "current"
    if current.exists():
        old = ctx.current_case()
        if old["state"] in ("awaiting_choice", "awaiting_confirm"):
            old["state"], old["code"] = "superseded", None
            ctx.save_case(old)
            audit_append(ctx.audit, "case_superseded", operator=ctx.operator, case=old["id"], by=cid)
        current.unlink()
    if agree and healthy(f1) and not f1["orphans"]:
        audit_append(ctx.audit, "check_healthy", operator=ctx.operator, archive=meta["id"], ledgerId=f1["ledgerId"],
                     revision=f1["revision"], digest=f1["digest"])
        st = ctx.status("healthy", "", {"facts": f1}, nxt="帳本健康；可執行 baseline 登記健康備份")
        print("帳本健康，不需復原。")
        return st
    host, heads = host_view(meta, ctx.server)
    backups = ctx.backups()
    verify = assess_verify(f1, ctx.baselines_with_files(), meta, ctx.server)
    case = {"id": cid, "created": iso(), "operator": ctx.operator, "server": ctx.server, "cache": str(ctx.cache),
            "archive": meta["id"], "archiveDigest": sha_text(canon(meta)), "facts": f1, "facts2": f2, "agree": agree,
            "host": {str(k): v for k, v in host.items() if isinstance(k, int)}, "steam": bool(ctx.config["steam"]),
            "loadFaults": load_faults(r1, r2), "routes": routes(f1, agree, host, heads, load_faults(r1, r2), backups, verify),
            "suggestion": online_suggestion(src, ctx.server, f1, (r1.get("runner") or {}).get("root")),
            "state": "awaiting_choice", "request": str(ctx.request)}
    d = ctx.root / "cases" / cid
    d.mkdir(parents=True, exist_ok=True)
    report = dict(case)
    write_json(d / "report.json", report)
    (d / "report.txt").write_text(report_text(case), encoding="utf-8")
    case["reportDigest"] = sha_text(canon(report))
    ctx.save_case(case)
    audit_append(ctx.audit, "case_open", operator=ctx.operator, case=cid, archive=meta["id"],
                 archiveDigest=case["archiveDigest"], reportDigest=case["reportDigest"], agree=agree,
                 ledgerId=f1.get("ledgerId"), revision=f1.get("revision"), flags=flags(f1) if f1.get("ok") else [])
    sug = case["suggestion"] or {}
    write_json(ctx.request, {"case": cid, "action": sug.get("action", ""), "reason": sug.get("reason", ""), "confirm": "",
                             **({"backup": sug["backup"]} if "backup" in sug else {})})
    current.write_text(cid + "\n", encoding="utf-8")
    print(report_text(case))
    return ctx.status("awaiting_choice", ",".join(flags(f1)) if f1.get("ok") else f1.get("error", ""), case,
                      nxt=f"報告：{d / 'report.txt'}；編輯 {ctx.request} 後執行 apply")


def plan_for(ctx, case, req):
    """依案件事實與申請算出最終差異；有阻擋就拒絕。"""
    f, act = case["facts"], req["action"]
    if act != "restore" and not case["agree"]:
        raise Stop(DENIED, "INSPECT_UNSTABLE", "兩次獨立檢查不一致，只能還原備份")
    if act == "restore":
        b = [x for x in ctx.backups() if x["id"] == req["backup"]]
        if not b:
            raise Stop(DENIED, "BACKUP_UNKNOWN", f"備份編號 {req['backup']} 不在健康備份清單")
        meta = ctx.archive_meta(req["backup"])
        return {"action": act, "backup": b[0]["id"], "backupDigest": sha_text(canon(meta)), "backupCreated": b[0]["created"],
                "ledgerId": b[0]["ledgerId"], "revision": b[0]["revision"], "digest": b[0]["digest"],
                "loss": "整個世界回到備份當時，之後的遊戲進度全部失去"}
    if act == "verify":
        block, bid = assess_verify(f, ctx.baselines_with_files(), ctx.archive_meta(case["archive"]), ctx.server)
        if block:
            raise Stop(DENIED, "VERIFY_BLOCKED", ",".join(block))
        return {"action": act, "baseline": bid, "baselineDigest": sha_text(canon(ctx.archive_meta(bid))),
                "ledgerId": f["ledgerId"], "revision": f["revision"],
                "clear": flags(f), "loss": "無；只解除警示記號"}
    if act == "orphan_release":
        if not (healthy(f) and req["orphan"] in f["orphans"] and req["orphan"] in case["facts2"]["orphans"]):
            raise Stop(DENIED, "ORPHAN_UNKNOWN", "該見證不在兩次檢查的待核清單，或帳本未就緒")
        return {"action": act, "orphan": req["orphan"], "ledgerId": f["ledgerId"], "revision": f["revision"],
                "loss": "釋出這台車的見證，之後可被重新認領"}
    host, heads = host_view(ctx.archive_meta(case["archive"]), ctx.server)
    block, missing, corrupt = assess_accept_loss(f, host, heads, case["loadFaults"], chosen=req.get("shards", []))
    if block:
        raise Stop(DENIED, "ACCEPT_LOSS_BLOCKED", ",".join(block))
    lost = [{"k": s["k"], "state": s["state"], "expected": s.get("expected"), "records": s.get("records")}
            for s in f["shards"] if s["k"] in missing or s["k"] in req.get("shards", []) or
            (s.get("expected") is not None and (s.get("records") or 0) < s["expected"])]
    return {"action": act, "ledgerId": f["ledgerId"], "revision": f["revision"], "expected": f.get("expected"),
            "records": f["records"], "missing": missing, "drop": req.get("shards", []),
            "dropEvidence": {str(k): corrupt[k] for k in req.get("shards", [])}, "lost": lost, "allLost": f["records"] == 0,
            "unknown": ["名額與分享的損失範圍", "沒載入的車（日後遇到時再核對）"] + (["Steam 服未核實帳號將保留不讓同名繼承"] if ctx.config["steam"] else []),
            "loss": "永久接受列明與未知的損失；結果標記曾接受損失，不是資料完整"}


def binding_of(ctx, case, req, plan):
    return sha_text(canon({"operator": ctx.operator, "server": ctx.server, "cache": str(ctx.cache), "case": case["id"],
                           "archive": case["archive"], "archiveDigest": case["archiveDigest"],
                           "reportDigest": case["reportDigest"], "facts": case["facts"], "request": request_core(req),
                           "plan": plan, "steam": bool(ctx.config["steam"])}))


def plan_text(plan):
    lines = [f"處理方式：{plan['action']}", f"帳本 {plan.get('ledgerId')} 版次 {plan.get('revision')}", f"後果：{plan['loss']}"]
    if plan["action"] == "accept_loss":
        exp = plan["expected"]
        lines.append(f"車籍：原記 {exp if exp is not None else '原數未知'} 筆 → 保留 {plan['records']} 筆"
                     + ("（全部遺失）" if plan["allLost"] else ""))
        for x in plan["lost"]:
            lines.append(f"  第 {x['k']} 片：{STATE_TEXT.get(x['state'], x['state'])}，預期 {x['expected']}，保留 {x['records']}")
        if plan["drop"]:
            lines.append("明選整片損失：" + ",".join(f"{k}（{v}）" for k, v in plan["dropEvidence"].items()))
        lines.append("未知：" + "、".join(plan["unknown"]))
    if plan["action"] == "restore":
        lines.append(f"備份 {plan['backup']}（{plan['backupCreated']}）")
    if plan["action"] == "orphan_release":
        lines.append(f"見證：{plan['orphan']}")
    return "\n".join(lines)


def cmd_apply(ctx, args):
    case = ctx.current_case()
    if case["state"] not in ("awaiting_choice", "awaiting_confirm"):
        raise Stop(DENIED, "CASE_CLOSED", f"案件狀態 {case['state']}，請重新 check")
    if args.action:
        req = {"case": case["id"], "action": args.action, "reason": args.reason or "", "confirm": ""}
        for k in ("backup", "orphan"):
            if getattr(args, k) is not None:
                req[k] = getattr(args, k)
        if args.shards:
            try:
                req["shards"] = [int(x) for x in args.shards.split(",")]
            except ValueError as e:
                raise Stop(DENIED, "REQUEST_BAD_TYPE", "shards 請填以逗號分隔的片號") from e
        write_json(ctx.request, req)
    req = parse_request(ctx.request.read_text(encoding="utf-8"))
    if req["confirm"]:
        write_json(ctx.request, {**req, "confirm": ""})
        raise Stop(DENIED, "CONFIRM_TOO_EARLY", "確認碼要在 apply 簽發後才填；已清除")
    if req["case"] != case["id"]:
        raise Stop(DENIED, "WRONG_CASE", "申請的 case 不是目前案件（可能是線上案件或舊案）")
    if not req["action"]:
        raise Stop(DENIED, "REQUEST_MISSING_FIELD", "action 未填")
    ensure_stopped(ctx.cache, ctx.server)
    meta = ctx.archive_meta(case["archive"], deep=True)
    if sha_text(canon(meta)) != case["archiveDigest"]:
        raise Stop(FAIL, "CASE_TAMPERED", "案件與封存不符")
    ctx.source_unchanged(meta)
    plan = plan_for(ctx, case, req)
    if req["action"] == "restore":
        ctx.archive_meta(req["backup"], deep=True)
    binding = binding_of(ctx, case, req, plan)
    code, entry = issue_code(binding, ctx.operator)
    case.update(state="awaiting_confirm", requestCore=request_core(req), plan=plan, code=entry)
    audit_append(ctx.audit, "code_issued", operator=ctx.operator, case=case["id"], binding=binding, action=req["action"],
                 reason=req["reason"], plan=plan, expires=iso(entry["expires"]), entryDigest=sha_text(canon(entry)))
    ctx.save_case(case)
    print(plan_text(plan))
    print(f"確認碼 5 分鐘內有效（只顯示這一次，不寫進檔案）。執行 confirm 輸入，或填回 {ctx.request.name} 的 confirm。")
    print(f"CONFIRM CODE: {code}", flush=True)
    return ctx.status("awaiting_confirm", "", case, req["action"], nxt="執行 confirm 並輸入確認碼；逾時或取消都不執行")


def cmd_confirm(ctx, args, ask=None):
    case = ctx.current_case()
    req = parse_request(ctx.request.read_text(encoding="utf-8"))
    typed = req["confirm"]
    if req["confirm"]:
        write_json(ctx.request, {**req, "confirm": ""})  # 收件後立即移除明碼
    if case["state"] != "awaiting_confirm" or not case.get("code"):
        raise Stop(DENIED, "NOT_AWAITING_CONFIRM", f"案件狀態 {case['state']}")
    if not typed and ask:
        typed = ask("輸入確認碼（直接 Enter 取消）：").strip()
    if not typed:
        audit_append(ctx.audit, "cancelled", operator=ctx.operator, case=case["id"])
        return ctx.status("awaiting_confirm", "CANCELLED", case, case["plan"]["action"], nxt="未執行；可再 confirm 或重新 apply")
    if request_core(req) != case["requestCore"]:
        raise Stop(DENIED, "REQUEST_CHANGED", "申請內容在簽發後被改過，請重新 apply")
    recs = audit_records(ctx.audit)
    issued = [r for r in recs if r["event"] == "code_issued" and r.get("case") == case["id"]]
    if any(r["event"] == "code_used" and r.get("case") == case["id"] for r in recs):
        raise Stop(DENIED, "REPLAY", "此案件已執行過")
    if not issued or issued[-1]["entryDigest"] != sha_text(canon(dict(case["code"], tries=0))):
        raise Stop(FAIL, "CASE_TAMPERED", "簽發紀錄與稽核不符")
    case["code"]["tries"] = sum(r.get("case") == case["id"] and r.get("cause") == "CODE_WRONG"
                                for r in recs[issued[-1]["seq"] + 1:])
    binding = binding_of(ctx, case, req, case["plan"])
    why = check_code(case["code"], typed, binding, ctx.operator)
    if why:
        audit_append(ctx.audit, "rejected", operator=ctx.operator, case=case["id"], cause=why)
        raise Stop(DENIED, why, "確認碼不符、過期、已鎖或案件已變；未執行")
    # 執行前重新核權核檔
    ensure_stopped(ctx.cache, ctx.server)
    meta = ctx.archive_meta(case["archive"], deep=True)
    ctx.source_unchanged(meta)
    if case["plan"]["action"] == "restore":
        bmeta = ctx.archive_meta(case["plan"]["backup"], deep=True)
        if sha_text(canon(bmeta)) != case["plan"]["backupDigest"]:
            raise Stop(FAIL, "BACKUP_CHANGED", "備份與簽發時不同")
    audit_append(ctx.audit, "code_used", operator=ctx.operator, case=case["id"], binding=binding)
    case.update(state="executing", code=None)
    ctx.save_case(case)
    try:
        cand, result = build_candidate(ctx, case, meta)
        audit_append(ctx.audit, "candidate_ready", operator=ctx.operator, case=case["id"], action=case["plan"]["action"],
                     reason=case["requestCore"]["reason"], before=case["facts"].get("digest"), after=result["digest"],
                     candidateDigest=result["candidateDigest"], plan=case["plan"])
    except Exception as exc:  # 碼已用掉：任何失敗都要落成 candidate_failed，不能卡在 executing
        e = Stop(ENGINE, exc.cause, exc.msg) if isinstance(exc, Stop) else Stop(ENGINE, "INTERNAL", f"{type(exc).__name__}: {exc}")
        case.update(state="candidate_failed", cause=e.cause)
        ctx.save_case(case)
        bad = ctx.root / "candidates" / case["id"]
        if bad.exists():
            bad.rename(bad.with_name(case["id"] + ".rejected"))
        audit_append(ctx.audit, "candidate_failed", operator=ctx.operator, case=case["id"], cause=e.cause, detail=e.msg)
        ctx.status("candidate_failed", f"{e.cause}: {e.msg}", case, case["plan"]["action"],
                   nxt="候選未通過，未放行；原世界與封存未動。檢查 cases/<id>/logs 後重新 check")
        raise e from exc
    finally:
        rmtree(ctx.root / "work" / case["id"])
    case.update(state="candidate_ready", candidate=str(cand))
    ctx.save_case(case)
    print(f"候選已通過兩次重開驗讀，尚未切換：{cand}")
    return ctx.status("candidate_ready", "", case, case["plan"]["action"], str(cand),
                      nxt="候選已通過，尚未切換。切換整套世界是另行授權的停服操作")


def build_candidate(ctx, case, meta):
    plan, act = case["plan"], case["plan"]["action"]
    work = ctx.root / "work" / case["id"]
    rmtree(work)
    cand = ctx.root / "candidates" / case["id"]
    if cand.exists():
        raise Stop(FAIL, "CANDIDATE_EXISTS", str(cand))
    src = ctx.root / "archives" / f"{meta['id']:04d}" / "files"
    if act == "restore":
        bmeta = ctx.archive_meta(plan["backup"])
        ctx.materialize(ctx.root / "archives" / f"{plan['backup']:04d}" / "files", bmeta["files"], cand / "files")
        b = next(x for x in ctx.backups() if x["id"] == plan["backup"])
        ref = {k: b[k] for k in ("ledgerId", "revision", "digest", "tableDigests", "counts")}
        base_files = bmeta["files"]
    else:
        drop = {world_rel(ctx.server, f"{MAIN}_{k}.bin") for k in plan.get("drop", [])}
        apply_dir = ctx.materialize(src, meta["files"], work / "apply", skip=lambda rel: rel in drop)
        kw = {"missing": sorted(set(plan["missing"]) | set(plan["drop"]))} if act == "accept_loss" else {}
        if act == "orphan_release":
            kw = {"orphan": plan["orphan"]}
        r = engine(ctx, apply_dir, act, **kw)
        keep_log(ctx, case["id"], "apply", r)
        err = check_applied(act, case["facts"], r, plan, bool(ctx.config["steam"]))
        if err:
            raise Stop(ENGINE, "APPLY_REJECTED", "；".join(err))
        ref = facts(r)
        fixed = {world_rel(ctx.server, MAIN + ".bin"), world_rel(ctx.server, GMD)}
        if not meta["otherGlobals"] or other_globals(apply_dir / world_rel(ctx.server, GMD)) != meta["otherGlobals"]:
            raise Stop(ENGINE, "OTHER_GLOBAL_DATA_CHANGED", "哨兵以外的全域資料改變或無法核對")
        replace = set(ledger_rels_in(apply_dir, ctx.server)) if act == "accept_loss" else fixed
        ctx.materialize(src, meta["files"], cand / "files", skip=replace.__contains__)
        for rel in replace:
            shutil.copyfile(apply_dir / rel, cand / "files" / rel)
        rmtree(apply_dir)
        base_files = meta["files"]
    manifest = {}
    for d, _, fs in os.walk(cand / "files"):
        for n in fs:
            p = Path(d) / n
            manifest[p.relative_to(cand / "files").as_posix()] = [p.stat().st_size, sha_file(p)]
    changed = sorted(r for r in set(manifest) | set(base_files) if manifest.get(r) != base_files.get(r))
    if any(not is_ledger_rel(r, ctx.server) for r in changed):
        raise Stop(ENGINE, "UNAPPROVED_FILE_CHANGE", ",".join(r for r in changed if not is_ledger_rel(r, ctx.server)))
    r1, r2 = inspect_pair(ctx, cand / "files", manifest, work, "reread", reopen=True)
    if act == "restore":
        ref["orphans"] = facts(r1).get("orphans")
    err = [f"第 {i} 次：{e}" for i, r in ((1, r1), (2, r2)) for e in check_reread(ref, r)]
    if err:
        raise Stop(ENGINE, "REREAD_FAILED", "；".join(err))
    info = {"case": case["id"], "action": act, "created": iso(), "operator": ctx.operator, "baseArchive": meta["id"] if act != "restore" else plan["backup"],
            "changed": changed, "files": manifest, "digest": ref["digest"], "verified": [facts(r1), facts(r2)]}
    write_json(cand / "candidate.json", info)
    make_readonly(cand)
    return cand, {"digest": ref["digest"], "candidateDigest": sha_text(canon(info))}


def cmd_baseline(ctx, args, src=None):
    kind = "import" if src else "baseline"
    if not src:
        ensure_stopped(ctx.cache, ctx.server)
    meta = ctx.archive(src or ctx.cache, kind)
    work = ctx.root / "work" / f"baseline-{meta['id']:04d}"
    rmtree(work)
    r1, r2 = inspect_pair(ctx, ctx.root / "archives" / f"{meta['id']:04d}" / "files", meta["files"], work, "inspect")
    f1, f2 = facts(r1), facts(r2)
    if not (f1 == f2 and healthy(f1) and f1["sizesMatch"] and meta["otherGlobals"]
            and set(f1.get("tableDigests") or {}) == set(TABLES)):
        audit_append(ctx.audit, "baseline_rejected", operator=ctx.operator, archive=meta["id"],
                     cause=f1.get("error") or ",".join(flags(f1)) or ("UNSTABLE" if f1 != f2 else "NOT_READY"))
        raise Stop(ENGINE, "NOT_HEALTHY", f"封存 {meta['id']} 未通過兩次健康檢查，不列為健康備份（封存仍保留）")
    audit_append(ctx.audit, "baseline", operator=ctx.operator, archive=meta["id"], kind=kind, ledgerId=f1["ledgerId"],
                 revision=f1["revision"], digest=f1["digest"], tableDigests=f1["tableDigests"], counts=f1["counts"])
    print(f"健康備份 {meta['id']}：帳本 {f1['ledgerId']} 版次 {f1['revision']} 車籍 {f1['records']} 筆")
    return {"backup": meta["id"]}


def cmd_backups(ctx, args):
    bs = ctx.backups()
    for b in bs:
        print(f"{b['id']:>4}  {b['created']}  {b['kind']:<8} 帳本 {b['ledgerId']} 版次 {b['revision']}")
    if not bs:
        print("沒有健康備份。停服時執行 baseline 建立。")
    return bs


# ------------------------------------------------------------------ 入口 ---
def build_parser():
    ap = argparse.ArgumentParser(prog="vm-recovery", description="車籍帳本主機復原工具（需停服、主機帳號）")
    ap.add_argument("--cache", help="伺服器 cachedir（預設 ~/Zomboid）")
    ap.add_argument("--server", help="伺服器名稱（-servername）")
    sub = ap.add_subparsers(dest="cmd")
    p = sub.add_parser("init")
    p.add_argument("--game", required=True)
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--steam", dest="steam", action="store_true")
    g.add_argument("--no-steam", dest="steam", action="store_false")
    for n in ("grant", "revoke"):
        sub.add_parser(n).add_argument("account")
    sub.add_parser("baseline")
    sub.add_parser("import-backup").add_argument("--from", dest="src", required=True)
    sub.add_parser("backups")
    sub.add_parser("check")
    p = sub.add_parser("apply")
    p.add_argument("--action", choices=ACTIONS)
    p.add_argument("--reason")
    p.add_argument("--backup", type=int)
    p.add_argument("--shards")
    p.add_argument("--orphan")
    sub.add_parser("confirm")
    sub.add_parser("status")
    return ap


def dispatch(args, ask=None):
    cache = Path(args.cache or Path.home() / "Zomboid")
    ctx = Workspace(cache, args.server)
    if args.cmd == "init":
        ctx.init(args.game, args.steam)
        print(f"已建立工作區 {ctx.root}，服主 {account()}")
        return
    ctx.load()
    if args.cmd == "status":
        print(ctx.status_path.read_text(encoding="utf-8") if ctx.status_path.exists() else "尚無狀態")
        return
    ctx.lock()
    try:
        ctx.load()  # 等候其他主機操作時可能已被撤權。
        if args.cmd in ("grant", "revoke"):
            return ctx.grant(args.account, args.cmd == "grant")
        if args.cmd == "baseline":
            return cmd_baseline(ctx, args)
        if args.cmd == "import-backup":
            return cmd_baseline(ctx, args, Path(args.src))
        if args.cmd == "backups":
            return cmd_backups(ctx, args)
        cmd = {"check": cmd_check, "apply": cmd_apply, "confirm": lambda c, a: cmd_confirm(c, a, ask)}[args.cmd]
        try:
            return cmd(ctx, args)
        except Stop as e:
            if e.code != ENGINE:  # 引擎與候選失敗已寫 candidate_failed
                case = None
                try:
                    case = ctx.current_case()
                except (Stop, OSError, ValueError):
                    pass
                if e.cause not in ("CODE_WRONG", "CODE_EXPIRED", "CODE_LOCKED", "CODE_OPERATOR_MISMATCH", "CASE_CHANGED", "NO_CODE"):
                    audit_append(ctx.audit, "rejected", operator=ctx.operator, command=args.cmd,
                                 case=(case or {}).get("id"), cause=e.cause, detail=e.msg)
                ctx.status("rejected", f"{e.cause}: {e.msg}", case, nxt="依原因排除後再執行（apply 被拒可修正申請檔）")
            raise
    finally:
        ctx.unlock()


def interactive():
    """雙擊模式：逐步詢問，與命令列走相同檢查。"""
    def ask(q, default=""):
        v = input(f"{q}" + (f" [{default}]" if default else "") + "：").strip()
        return v or default
    cache = ask("伺服器 cachedir", str(Path.home() / "Zomboid"))
    mp = Path(cache) / "Saves" / "Multiplayer"
    names = sorted(p.name for p in mp.iterdir() if p.is_dir()) if mp.is_dir() else []
    server = ask("伺服器名稱" + (f"（{', '.join(names)}）" if names else ""), names[0] if len(names) == 1 else "")
    base = ["--cache", cache, "--server", server]
    ws = Workspace(cache, server)
    if not (ws.root / "config.json").exists():
        game = ask("原服使用的遊戲安裝目錄")
        mode = ask("原服是 Steam 模式嗎？(y/n)").lower()
        while mode not in ("y", "yes", "n", "no"):
            mode = ask("請明確選擇 Steam (y) 或非 Steam (n)").lower()
        rc = run(base + ["init", "--game", game, "--steam" if mode in ("y", "yes") else "--no-steam"])
        if rc:
            return rc
    menu = {"1": "check", "2": "apply", "3": "confirm", "4": "baseline", "5": "backups", "6": "status"}
    while True:
        print("\n1 檢查並封存事故現況  2 選擇處理方式並取得確認碼  3 輸入確認碼執行  4 登記健康備份  5 列出備份  6 狀態  0 離開")
        c = ask("選擇")
        if c == "0" or c not in menu:
            return OK
        extra = []
        if menu[c] == "apply" and ask("在這裡選擇處理方式？否則讀 recovery.request.json (y/n)", "n").lower().startswith("y"):
            act = ask("處理方式 restore/verify/accept_loss/orphan_release")
            extra = ["--action", act, "--reason", ask("原因")]
            if act == "restore":
                extra += ["--backup", ask("備份編號")]
            if act == "accept_loss":
                s = ask("明選整片損失的片號（逗號分隔，沒有就留空）")
                extra += ["--shards", s] if s else []
            if act == "orphan_release":
                extra += ["--orphan", ask("見證鍵")]
        run(base + [menu[c]] + extra, ask=lambda q: input(q))


def run(argv, ask=None):
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return DENIED if e.code else OK
    if not args.cmd:
        build_parser().print_help()
        return DENIED
    if not args.server:
        print("缺 --server")
        return DENIED
    try:
        dispatch(args, ask)
        return OK
    except Stop as e:
        print(f"[{e.cause}] {e.msg}", file=sys.stderr)
        return e.code
    except (OSError, ValueError, subprocess.SubprocessError) as e:
        print(f"[INTERNAL] {type(e).__name__}: {e}", file=sys.stderr)
        return FAIL


def main():
    for s in (sys.stdout, sys.stderr):
        if hasattr(s, "reconfigure"):
            s.reconfigure(encoding="utf-8", errors="replace")
    if len(sys.argv) == 1:
        try:
            return interactive()
        except Stop as e:
            print(f"[{e.cause}] {e.msg}", file=sys.stderr)
            return e.code
        except (KeyboardInterrupt, EOFError):
            return OK
    ask = (lambda q: input(q)) if sys.stdin.isatty() else None
    return run(sys.argv[1:], ask)


if __name__ == "__main__":
    sys.exit(main())
