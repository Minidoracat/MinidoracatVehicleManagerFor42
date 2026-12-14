"""VM 隔離維護 runner：在主機工具交來的一次性 cachedir 副本內開同版專服、跑 vm_maintenance.lua、收報告、存檔關服。

只動傳入的 cache（全新、呼叫端獨占）；不碰 game 安裝目錄、不碰原服 cachedir。隔離：steam=0（只掃 cache/mods）、
-ip 127.0.0.1、隨機空埠、Public/UPnP/Open/RCON/Discord/開服備份關閉、隨機密碼。開服前比對原服最後一次 console
（cache/server-console.txt）的 version= 與 Mod 載入清單，不同就中止。結束後 Server/<server>* 還原原檔位元組，
注入的 Lua、控制檔與臨時複製的 workshop MOD 移除；console 與報告留在 cache/vm-engine/。
介面（與 vm_recovery.py 約定）：run(cache, server, game, action, steam=bool, missing=[int], orphan=str) -> dict。"""
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import zipfile
from hashlib import sha256
from pathlib import Path

VM = "MinidoracatVehicleManagerFor42"
LEDGER = "gos_MinidoracatVehicleManagerOwnership"
PROBE_NAME = "MinidoracatVehicleManager_Maintenance.lua"
ANCHOR = "MinidoracatVehicleManager_OwnershipSystem.lua"
PROBE_SRC = Path(__file__).resolve().parent / "vm_maintenance.lua"
ACTIONS = ("inspect", "accept_loss", "verify", "orphan_release")
TABLES = ("recordsByOid", "ownerActivity", "knownUsers", "quotaOverrides", "pendingRebindByLegacyKey", "migratedLegacyIds",
          "identityBindings", "guardOverrides", "rvStays")  # = OwnershipSystem.lua O.SHARDED_MAPS
START_TIMEOUT, QUIT_TIMEOUT = 1200, 600
DONE, FAIL = "[VM-MAINT] DONE", "[VM-MAINT] ERROR"
FAULT_KINDS = (("doesn't appear to be a GlobalObjectSystem file", "bad_header"), ("newLimit < 0", "truncated"),
               ("EOFException", "truncated"), ("BufferUnderflowException", "truncated"))
# 原版已知、與帳本無關的非致命例外（兩版隔離專服健康場次都有）：MOD 沒有 AnimSets／actiongroups 資料夾、原版地圖屬性缺漏。
# 只放行、照樣回報；其他 Java 例外與任何 MOD Lua 錯誤一律中止
KNOWN_EXC = (("AdvancedAnimator$1.visitFileFailed>", "java.nio.file.NoSuchFileException"),
             ("IsoPropertyType.lookupOrDefaultStr>", "IsoPropertyTypeNotFoundException"))
LUA_MARKERS = ("dumping Lua stack trace", "STACK TRACE", "tried to call", "attempted index", "LuaError", "SecurityException",
               "is not available to mods", "Lua((MOD:", "Lua(MOD:")


class Refused(Exception):
    pass


def _version(console_text):
    m = re.search(r"> version=(\S+ \S+)", console_text)
    return m.group(1) if m else None


def _mods_loaded(console_text):
    """ZomboidFileSystem.loadMod 印 "loading " + modId，ID 可含空白；翻譯 MOD 另印 loading translation mod "<id>"，不是載入。"""
    return [m for m in re.findall(r"(?m)^LOG  : Mod +.*?> loading (.+?)\s*$", console_text)
            if not re.fullmatch(r'translation mod ".*"', m)]


def _ini_get(ini, key):
    m = re.search(rf"(?m)^{key}=(.*)$", ini)
    return m.group(1).strip() if m else ""


def _ini_set(ini, values):
    for k, v in values.items():
        line = f"{k}={v}"
        ini, n = re.subn(rf"(?m)^{k}=.*$", lambda _m, line=line: line, ini)
        if not n:  # 沒寫的選項會用引擎預設（UPnP、Open 預設 true），一定要補
            ini = ini.rstrip("\r\n") + "\n" + line + "\n"
    return ini


def _vint(name):
    """ZomboidFileSystem.getGameVersionIntFromName：major*1000 + min(minor, 999)，不是數字就 0。"""
    parts = name.split(".")
    try:
        return int(parts[0]) * 1000 + (min(int(parts[1]), 999) if len(parts) > 1 else 0)
    except ValueError:
        return 0


def _mod_ids(folder):
    ids = set()
    for info in folder.glob("*/mod.info"):
        m = re.search(r"(?m)^id=(.*?)\s*$", info.read_text(encoding="utf-8", errors="replace"))
        if m and m.group(1) != "\\":
            ids.add(m.group(1))
    return ids


def _mod_roots(cache, game, ini, steam):
    """原服掃 MOD 的順序（ZomboidFileSystem.getAllModFolders：workshop,steam,mods；前兩者只在 Steam 模式）。"""
    roots = []
    if steam:
        roots += sorted(cache.glob("Workshop/*/Contents/mods"))
        content = game / "steamapps" / "workshop" / "content" / "108600"
        for item in filter(None, (x.strip() for x in _ini_get(ini, "WorkshopItems").split(";"))):
            if (content / item / "mods").is_dir():
                roots.append(content / item / "mods")
    roots.append(cache / "mods")
    return roots


def _resolve_mods(cache, game, ini, steam, game_int, wanted):
    """wanted＝原服最後一次實際載入的 MOD（含 require 帶進來的）；Mods= 必須都在裡面。"""
    listed = [x.strip() for x in _ini_get(ini, "Mods").replace("\\", "").split(";") if x.strip()]
    if VM not in listed or set(listed) - set(wanted):
        raise Refused(f"Mods= {listed} must include {VM} and match what the original server loaded {wanted}")
    found = {m: [] for m in wanted}
    for root in _mod_roots(cache, game, ini, steam):
        for folder in sorted(p for p in root.iterdir() if p.is_dir() and p.name.lower() != "examplemod") if root.is_dir() else ():
            for mid in _mod_ids(folder) & found.keys():
                found[mid].append(folder)
    mods = []
    for mid, where in found.items():
        if not where:
            raise Refused(f"mod {mid} listed in Mods= but not installed where the server looks")
        if len(where) > 1:  # 引擎選哪份依掃描細節而定，分不清就不跑
            raise Refused(f"mod {mid} found in several folders: " + ", ".join(map(str, where)))
        folder = where[0]
        info = max((d for d in folder.iterdir() if (d / "mod.info").is_file() and 42000 <= _vint(d.name) <= game_int),
                   key=lambda d: _vint(d.name), default=folder / "common")
        text = (info / "mod.info").read_text(encoding="utf-8", errors="replace") if (info / "mod.info").is_file() else ""
        m = re.search(r"(?m)^modversion=(.*?)\s*$", text)
        mods.append({"id": mid, "folder": folder, "versionDir": info.name, "modversion": m.group(1) if m else ""})
    return mods


def _free_port():
    for _ in range(200):
        p = 20000 + secrets.randbelow(39000)
        socks = []
        try:
            for q, kind in ((p, socket.SOCK_DGRAM), (p + 1, socket.SOCK_DGRAM), (p, socket.SOCK_STREAM)):
                s = socket.socket(socket.AF_INET, kind)
                socks.append(s)
                s.bind(("127.0.0.1", q))
            return p
        except OSError:
            continue
        finally:
            for s in socks:
                s.close()
    raise Refused("no free local port pair")


def _launch_cmd(game, cache, server, port, admin):
    win = os.name == "nt"
    java = game / "jre64" / "bin" / ("java.exe" if win else "java")
    jar = game / "java" / "projectzomboid.jar"
    cp = ["java/", "java/projectzomboid.jar"] if jar.is_file() else ["./", "projectzomboid.jar"]
    jar = jar if jar.is_file() else game / "projectzomboid.jar"
    if not java.is_file() or not jar.is_file():
        raise Refused(f"game install incomplete: {java} / {jar}")
    natives = "natives/;natives/win64/;./" if win else "linux64/:natives/:."
    xmx = "-Xmx4g"
    try:
        launcher = json.loads((game / "ProjectZomboid64.json").read_text(encoding="utf-8"))
        if "GameServer" in launcher.get("mainClass", ""):
            xmx = next((a for a in launcher.get("vmArgs", []) if a.startswith("-Xmx")), xmx)
    except (OSError, ValueError):
        pass
    jvm = [str(java), "-Djava.awt.headless=true", "-Dzomboid.steam=0", "-Dzomboid.znetlog=1", "-XX:-CreateCoredumpOnCrash",
           "-XX:-OmitStackTraceInFastThrow", f"-XX:ErrorFile={cache / 'vm-engine' / 'hs_err_%p.log'}",
           f"-XX:ReplayDataFile={cache / 'vm-engine' / 'replay_%p.log'}", xmx, f"-Djava.library.path={natives}",
           # sqlite-jdbc 解出原生庫到暫存目錄，共用系統 Temp 會和別的實例互刪（Slf4jBridge AccessDeniedException）
           f"-Djava.io.tmpdir={cache / 'vm-engine' / 'tmp'}"]
    if win:
        jvm.append("-XX:+UseZGC")
    return jvm + ["-cp", os.pathsep.join(cp), "zombie.network.GameServer", f"-cachedir={cache}", "-servername", server,
                  "-adminpassword", admin, "-ip", "127.0.0.1", "-port", str(port), "-udpport", str(port + 1)], jar


def _blocks(text):
    """console 的 ERROR 段：一行標頭＋其後縮排的明細。"""
    out, cur = [], None
    for ln in text.splitlines():
        if cur is not None and ln[:1] in ("\t", " "):
            cur.append(ln)
            continue
        cur = [ln] if ln.startswith("ERROR") else None
        if cur is not None:
            out.append(cur)
    return out


def _head(block):
    return block[0][-200:] + (" | " + block[1].strip()[:300] if len(block) > 1 else "")


def _console_errors(text):
    """GOS 例外以外的 console 錯誤：回（放行但回報, 致命）。"""
    allowed, fatal = [], []
    for block in _blocks(text):
        body = "\n".join(block)
        if "SGlobalObject" in block[0] and "Exception" in block[0]:
            continue  # _load_faults 判
        java = "Exception thrown" in block[0] or any(re.match(r"\s+[\w.$]+(Exception|Error)\b", ln) for ln in block[1:2])
        if any(m in body for m in LUA_MARKERS):
            fatal.append(_head(block))
        elif java:  # 已知例外先判：缺資料夾的路徑可能含本 MOD 或 cachedir 名稱
            (allowed if any(h in block[0] and e in body for h, e in KNOWN_EXC) else fatal).append(_head(block))
        elif "Minidoracat Vehicle Manager" in body or "MinidoracatVehicleManager" in body:
            fatal.append(_head(block))
        else:
            allowed.append(_head(block))  # 原版資料警示（缺音效、房間 metaID 等），不是例外
    # 不在 ERROR 段裡的 Lua 錯誤痕跡（STACK TRACE 等可能記成 LOG／WARN）
    fatal += [ln[-300:] for ln in text.splitlines() if not ln.startswith(("ERROR", "\t", " "))
              and any(m in ln for m in LUA_MARKERS[:7])]
    return allowed, fatal


def _read_blocks(text):
    """依出現位置歸片；同一毫秒的例外標頭可能完全相同。未閉合或錯號的區間不作證據。"""
    start, opened = 0, None
    for marker in re.finditer(r"(?m)(?:^|> )\[VM-MAINT\] (READ|END) (\d+)\r?$", text):
        event, k = marker[1], int(marker[2])
        closed = k if event == "END" and k == opened else None
        for block in _blocks(text[start:marker.start()]):
            yield block, closed
        start, opened = marker.end(), k if event == "READ" else None
    for block in _blocks(text[start:]):
        yield block, None


def _load_faults(text, report, action):
    """SGlobalObjectSystem 讀檔例外：只容許 inspect 時 VM 帳本分片讀壞，標明片號與損壞種類；其他一律算錯。
    例外要有檔名或同一次 readShard 的起訖記錄；只按時序推定片號時不作為損毀證明。"""
    faults, unnamed, bad = [], [], []
    frame = f".readShard({ANCHOR}:"  # 本 MOD 讀分片的 Lua 堆疊框，別的 MOD 同名函式不算
    for block, bounded in _read_blocks(text):
        if "SGlobalObject" not in block[0] or "Exception" not in block[0]:
            continue
        body = "\n".join(block)
        if "SGlobalObjectSystem.load>" not in block[0] or frame not in body:
            bad.append(_head(block))
            continue
        kind = next((k for s, k in FAULT_KINDS if s in body), None)
        name = re.search(LEDGER + r"_(\d+)\.bin", body)
        msg = block[1].strip()[:300] if len(block) > 1 else ""
        if kind is None:
            bad.append("unknown GOS read failure: " + msg)
        elif name and bounded and int(name.group(1)) != bounded:
            bad.append("shard name disagrees with read interval: " + msg)
        elif name or bounded:
            k = int(name.group(1)) if name else bounded
            faults.append({"k": k, "kind": kind, "proven": True, "message": msg})
        else:
            unnamed.append({"kind": kind, "proven": False, "message": msg})
    if unnamed:  # 分片依 k 升冪開（loadLedger），按時序對 Lua 判 unreadable 的片
        named = {f["k"] for f in faults}
        rest = sorted(s["k"] for s in report.get("shards", []) if s.get("state") == "unreadable" and s.get("k") not in named)
        if len(rest) != len(unnamed):
            bad.append(f"{len(unnamed)} GOS read failures without file name, {len(rest)} unreadable shards left to match")
        else:
            faults += [dict(u, k=k) for u, k in zip(unnamed, rest)]
    states = {s.get("k"): s.get("state") for s in report.get("shards", [])}
    for f in faults:
        if states.get(f["k"]) != "unreadable":
            bad.append(f"shard {f['k']} threw {f['kind']} on load but report says {states.get(f['k'])!r}")
    if faults and action != "inspect":
        bad.append(f"{action} must run on a candidate without damaged shards: " + ", ".join(str(f["k"]) for f in faults))
    return sorted(faults, key=lambda f: f["k"]), bad


def _digests(raw, counts):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        raise Refused(f"vm-maintenance-rows.txt is not UTF-8: {e}")
    if "\r" in text:
        raise Refused("vm-maintenance-rows.txt contains CR")
    lines = text[:-1].split("\n") if text.endswith("\n") else text.split("\n")
    per = {t: [] for t in TABLES + ("meta", "sentinel")}
    for i, ln in enumerate(lines, 1):
        try:
            row = json.loads(ln)
        except ValueError:
            raise Refused(f"vm-maintenance-rows.txt line {i} is not complete JSON (truncated write?)")
        if not isinstance(row, list) or len(row) != 3 or row[0] not in per:
            raise Refused(f"vm-maintenance-rows.txt line {i}: unexpected row head {str(row)[:80]}")
        per[row[0]].append(ln.encode("utf-8"))
    if len(per["meta"]) != 1 or len(per["sentinel"]) != 1:
        raise Refused(f"vm-maintenance-rows.txt needs one meta and one sentinel row, got {len(per['meta'])}/{len(per['sentinel'])}")
    if sorted(counts) != sorted(TABLES):
        raise Refused(f"report counts tables {sorted(counts)} != {sorted(TABLES)}")
    short = [f"{t} {len(per[t])}/{counts[t]}" for t in TABLES if len(per[t]) != counts[t]]
    if short:
        raise Refused("vm-maintenance-rows.txt row count differs from counts: " + ", ".join(short))

    def h(rows):
        return sha256(b"".join(r + b"\n" for r in sorted(rows))).hexdigest()

    return h([r for rows in per.values() for r in rows]), {t: h(rows) for t, rows in per.items()}


def _args(action, kw):
    if action not in ACTIONS:
        raise Refused(f"unknown action {action!r}")
    extra = set(kw) - {"steam", "missing", "orphan"}
    if extra:
        raise Refused(f"unknown arguments {sorted(extra)}")
    steam, missing, orphan = kw.get("steam"), kw.get("missing", []), kw.get("orphan", "")
    if not isinstance(steam, bool):
        raise Refused("steam must be True or False (the original server's mode)")
    if not isinstance(missing, list) or not all(type(k) is int and k > 0 for k in missing):
        raise Refused("missing must be a list of positive shard numbers")
    if missing and action == "inspect":
        raise Refused("inspect takes no missing shards")
    if not isinstance(orphan, str) or re.search(r"[\r\n]", orphan) or bool(orphan) != (action == "orphan_release"):
        raise Refused("orphan is a one-line witness key, required for orphan_release only")
    return steam, sorted(set(missing)), orphan


def _lua_failure(text, out_json):
    """Lua 先寫完報告才印 ERROR：報告的 error 是完整原因；沒報告（寫不出）才用 console 那行。"""
    try:
        report = json.loads(out_json.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        report = None
    if isinstance(report, dict) and report.get("ok") is False and isinstance(report.get("error"), str):
        return report["error"]
    return (text.split(FAIL, 1)[1].splitlines() or [""])[0].strip()


def _jar_has_mod_storage(jar):
    with zipfile.ZipFile(jar) as z:
        return "zombie/Lua/ModStorage.class" in z.namelist()


class _Tail:
    def __init__(self, path):
        self.path, self.pos, self.text = path, 0, ""

    def poll(self):
        if self.path.exists():
            with open(self.path, "rb") as fh:
                fh.seek(self.pos)
                chunk = fh.read()
            self.pos += len(chunk)
            self.text += chunk.decode("utf-8", errors="replace")
        return self.text


def run(cache: Path, server: str, game: Path, action: str, **kwargs) -> dict:
    cache, game = Path(cache).resolve(), Path(game).resolve()
    runner = {"action": action}
    try:
        steam, missing, orphan = _args(action, kwargs)
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", server or "") or server.endswith("."):
            raise Refused(f"bad server name {server!r}")
        return _run(cache, server, game, action, steam, missing, orphan, runner)
    except Refused as e:
        return {"ok": False, "error": str(e), "action": action, "runner": runner}


def _run(cache, server, game, action, steam, missing, orphan, runner):
    work = cache / "vm-engine"
    ini_path = cache / "Server" / f"{server}.ini"
    if work.exists():
        raise Refused("this cache was already used by a run; give each run a fresh copy")
    if not ini_path.is_file() or not (cache / "Saves" / "Multiplayer" / server).is_dir():
        raise Refused(f"cache lacks Server/{server}.ini or Saves/Multiplayer/{server}/")
    if not PROBE_SRC.is_file():
        raise Refused(f"maintenance Lua missing: {PROBE_SRC}")
    console = cache / "server-console.txt"
    original = console.read_text(encoding="utf-8", errors="replace") if console.is_file() else ""
    want_version, want_mods = _version(original), _mods_loaded(original)
    if set(want_mods) - {VM, "MinidoracatUIFor42"}:
        # 額外 MOD 可能自行連外，關閉原版網路功能不足以隔離它們。
        if os.name == "nt":
            cmd = "$ErrorActionPreference='Stop'; Get-NetIPInterface -ConnectionState Connected | Where-Object InterfaceIndex -ne 1 | Select-Object -ExpandProperty InterfaceIndex"
            network = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", cmd],
                                     capture_output=True, timeout=30, check=False)
            offline = network.returncode == 0 and not network.stdout.strip()
        else:
            try:
                interfaces = Path("/sys/class/net")
                offline = (interfaces / "lo").is_dir() and all(
                    p.name == "lo" or p.is_file() or (p / "operstate").read_text().strip() == "down"
                    for p in interfaces.iterdir())
            except OSError as e:
                raise Refused(f"無法確認維護環境網路隔離：{e}") from e
        if not offline:
            raise Refused("額外 MOD 的連外功能未隔離。請在網路介面已停用的專用維護環境處理整套副本。")
    if not want_version or not want_mods:
        raise Refused("cache has no server-console.txt with version= and mod loading lines from the original server; "
                      "cannot prove same game version and mods")
    runner["version"] = want_version
    ini = ini_path.read_text(encoding="utf-8", errors="replace")
    mods = _resolve_mods(cache, game, ini, steam, _vint(want_version.split()[0]), want_mods)
    port, admin = _free_port(), secrets.token_hex(16)
    cmd, jar = _launch_cmd(game, cache, server, port, admin)
    root = cache / "mod_storage" / VM.lower() if _jar_has_mod_storage(jar) else cache / "Lua"
    runner["root"] = "mod_storage" if root.parent.name == "mod_storage" else "Lua"

    vm = next(m for m in mods if m["id"] == VM)
    (work / "tmp").mkdir(parents=True)
    saved = {p: p.read_bytes() for p in (cache / "Server").glob(f"{server}*") if p.is_file()}
    copied, probe, control = [], None, root / "vm-maintenance.txt"
    out_json, out_data = root / "vm-maintenance.json", root / "vm-maintenance-rows.txt"
    shutil.move(console, work / "original-console.txt")
    proc = None
    try:
        # steam=0 只掃 cache/mods：原服從 workshop 讀的 MOD 複製一份進來（結束移除）
        for m in mods:
            if m["folder"].parent != cache / "mods":
                dst = cache / "mods" / m["folder"].name
                if dst.exists():
                    raise Refused(f"cache/mods/{dst.name} exists but is not the copy the server uses ({m['folder']})")
                shutil.copytree(m["folder"], dst)
                copied.append(dst)
                m["folder"] = dst
        target = next((vm["folder"] / d / "media" / "lua" / "server" for d in (vm["versionDir"], "common")
                       if (vm["folder"] / d / "media" / "lua" / "server" / ANCHOR).is_file()), None)
        if target is None:
            raise Refused(f"{VM} has no {ANCHOR} in {vm['versionDir']}/ or common/")
        if (target / PROBE_NAME).exists():
            raise Refused(f"{target / PROBE_NAME} already present; the server copy carries a probe")
        probe = target / PROBE_NAME
        shutil.copyfile(PROBE_SRC, probe)
        for r in (cache / "Lua", cache / "mod_storage" / VM.lower()):
            for n in (control.name, out_json.name, out_data.name):
                (r / n).unlink(missing_ok=True)
        root.mkdir(parents=True, exist_ok=True)
        control.write_bytes(f"{action}\n{int(steam)}\n{','.join(map(str, missing))}\n{orphan}\n".encode())
        ini_path.write_bytes(_ini_set(ini, {
            "DefaultPort": port, "UDPPort": port + 1, "Public": "false", "UPnP": "false", "Open": "false",
            "Password": secrets.token_hex(16), "RCONPort": 0, "RCONPassword": "", "DiscordEnable": "false", "DiscordToken": "",
            "BackupsOnStart": "false", "BackupsOnVersionChange": "false"}).encode("utf-8"))
        runner["mods"] = [{"id": m["id"], "folder": str(m["folder"]), "versionDir": m["versionDir"],
                           "modversion": m["modversion"]} for m in mods]

        with open(work / "stdout.txt", "wb") as so:
            proc = subprocess.Popen(cmd, cwd=game, stdin=subprocess.PIPE, stdout=so, stderr=subprocess.STDOUT,
                                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            tail, t0, checked = _Tail(console), time.time(), False
            while True:
                text = tail.poll()
                if not checked and _version(text):
                    checked = True
                    if _version(text) != want_version:
                        raise Refused(f"game version {_version(text)} != original server {want_version}")
                if FAIL in text and ("\n" in text.split(FAIL, 1)[1] or proc.poll() is not None):  # 等整行寫完
                    raise Refused("maintenance Lua reported: " + _lua_failure(text, out_json))
                if DONE in text:
                    break
                if proc.poll() is not None:
                    raise Refused(f"server exited (rc={proc.returncode}) before {DONE}; see {work / 'console.txt'}")
                if time.time() - t0 > START_TIMEOUT:
                    raise Refused(f"no {DONE} within {START_TIMEOUT}s")
                time.sleep(0.5)
            try:
                proc.stdin.write(b"quit\n")
                proc.stdin.flush()
            except OSError as e:  # 專服已自行結束：沒存檔證明
                raise Refused(f"server stdin closed before quit ({e}); see {work / 'console.txt'}")
            try:
                proc.wait(QUIT_TIMEOUT)
            except subprocess.TimeoutExpired:
                raise Refused(f"server did not exit within {QUIT_TIMEOUT}s after quit")
        text = tail.poll()
        after = text.split(DONE, 1)[1]
        if proc.returncode != 0 or "Saving finish" not in after:
            raise Refused(f"server did not save and stop cleanly (rc={proc.returncode})")
        if _version(text) != want_version:
            raise Refused("isolated server did not report the original build")
        loaded = _mods_loaded(text)
        if loaded != want_mods:
            raise Refused(f"isolated server loaded {loaded}, original loaded {want_mods}")

        if not out_json.is_file():
            raise Refused(f"no report at {out_json}")
        try:
            report = json.loads(out_json.read_text(encoding="utf-8"))
        except ValueError as e:
            raise Refused(f"vm-maintenance.json unreadable: {e}")
        if isinstance(report, dict) and report.get("ok") is False:
            raise Refused(f"maintenance Lua reported: {report.get('error')}")
        if not isinstance(report, dict) or report.get("ok") is not True or report.get("action") != action:
            raise Refused("report is not a vm-maintenance.json for this action")
        faults, bad = _load_faults(text, report, action)
        allowed, fatal = _console_errors(text)
        runner["loadFaults"], runner["errors"], runner["fatal"] = faults, allowed[:100], fatal[:100]
        if bad or fatal:
            raise Refused("console errors: " + " || ".join(bad + fatal)[:2000])
        if not out_data.is_file():
            raise Refused(f"no table evidence at {out_data}")
        result = dict(report, runner=runner)
        result["digest"], result["tableDigests"] = _digests(out_data.read_bytes(), report.get("counts") or {})
        return result
    finally:
        # 每步各自收尾，一步失敗不擋後面還原；有失敗整次作廢（不回 ok）
        errs = []

        def tidy(f, *a):
            try:
                f(*a)
            except (OSError, subprocess.TimeoutExpired) as e:
                errs.append(f"{getattr(f, '__name__', f)}: {e}")

        if proc is not None:
            if proc.poll() is None:
                tidy(proc.kill)  # 未正常 quit 就中止：不存檔，這份 cache 只能丟棄
                tidy(proc.wait, 30)
            try:
                proc.stdin.close()
            except OSError:
                pass  # 管線已斷時 close 會重送沒送出的 quit；行程已收掉，沒有要還原的東西
        if console.exists():
            tidy(shutil.move, console, work / "console.txt")
        runner["console"] = str(work / "console.txt")
        tidy(shutil.move, work / "original-console.txt", console)
        for p in (cache / "Server").glob(f"{server}*"):
            if p not in saved and p.is_file():
                tidy(p.unlink)
        for p, raw in saved.items():
            tidy(p.write_bytes, raw)
        if probe is not None:
            tidy(probe.unlink, True)
        tidy(control.unlink, True)
        for p in (out_json, out_data):
            if p.exists():
                tidy(shutil.move, p, work / p.name)
        for d in copied:
            tidy(shutil.rmtree, d)
        if errs:
            pending = sys.exc_info()[1]
            raise Refused((f"{pending}; " if pending else "") + "cleanup failed: " + "; ".join(errs))
