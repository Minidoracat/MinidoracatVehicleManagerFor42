"""vm_engine 小測：解析／判定函式＋假專服（Python 腳本冒充 java）跑完整流程，驗隔離設定、報告摘要與收尾還原。
python -m unittest scripts/test_vm_engine.py"""
import sys
import tempfile
import unittest
import zipfile
from hashlib import sha256
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import vm_engine as E

VERSION = "LOG  : General      f:0 st:1> version=42.22.2 3d39148846 integrity=pending demo=false\n"
LOADING = "LOG  : Mod          f:0 st:2> loading MinidoracatUIFor42\nLOG  : Mod          f:0 st:2> loading MinidoracatVehicleManagerFor42\n"
ROWS = ['["meta","s:id","x"]', '["sentinel","s:id","y"]', '["recordsByOid","n:1","{}"]', '["knownUsers","s:u1","1"]',
        '["recordsByOid","n:2","{}"]']
COUNTS = dict({t: 0 for t in E.TABLES}, recordsByOid=2, knownUsers=1)

# 假專服：讀控制檔、檢查注入與隔離設定、改寫 ini（引擎開服會重寫）、寫報告、印 DONE、收到 quit 才存檔結束
FAKE = r'''
import json, os, sys, time
from pathlib import Path
cache, server, root, version, mode = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), sys.argv[4], sys.argv[5]
con = open(cache / "server-console.txt", "w", encoding="utf-8")
def log(s):
    con.write(s + "\n"); con.flush()
log("LOG  : General      f:0 st:1> version=" + version + " integrity=pending demo=false")
if mode == "hang":
    time.sleep(60)
log("LOG  : Mod          f:0 st:2> loading MinidoracatUIFor42")
log("LOG  : Mod          f:0 st:2> loading MinidoracatVehicleManagerFor42")
ini = (cache / "Server" / (server + ".ini")).read_text(encoding="utf-8")
probe = list(cache.glob("mods/*/42/media/lua/server/MinidoracatVehicleManager_Maintenance.lua"))
ctl = (root / "vm-maintenance.txt").read_text(encoding="utf-8").split("\n")
(cache / "Server" / (server + ".ini")).write_text(ini + "Extra=1\n", encoding="utf-8")
(cache / "Server" / (server + "_SandboxVars.lua")).write_text("new", encoding="utf-8")
seen = {"probe": len(probe), "public": "Public=false" in ini, "upnp": "UPnP=false" in ini, "open": "Open=false" in ini,
        "rcon": "RCONPassword=\n" in ini, "discord": "DiscordEnable=false" in ini, "ctl": ctl}
rows = ''' + repr(ROWS) + r'''
if mode == "luafail":  # vm_maintenance.lua 失敗：先寫只有 ok/error 的報告，console 只印原因第一行
    (root / "vm-maintenance.json").write_text(json.dumps({"ok": False, "error": "unreadable shard 2\nat readShard"}), encoding="utf-8")
    log("LOG  : Lua          f:0 st:4> [VM-MAINT] ERROR unreadable shard 2")
    sys.stdin.readline()
    sys.exit(1)
if mode == "pipe":  # DONE 後管線已斷（專服自行收掉 stdin）
    sys.stdin.close()
    os.close(0)
    log("LOG  : Lua          f:0 st:4> [VM-MAINT] DONE")
    time.sleep(30)
if mode == "luaerr":
    log("ERROR: Lua          f:0 st:3 at Lua((MOD:Other)).x > attempted index: foo of non-table")
(root / "vm-maintenance-rows.txt").write_bytes(("\n".join(rows) + "\n").encode())
(root / "vm-maintenance.json").write_text(json.dumps({"ok": True, "action": ctl[0], "ready": True, "counts": ''' + repr(COUNTS) + r''',
    "shards": [{"k": 1, "state": "read"}], "seen": seen}), encoding="utf-8")
log("LOG  : Lua          f:0 st:4> [VM-MAINT] DONE")
assert sys.stdin.readline().strip() == "quit"
log("LOG  : General      f:0 st:5> Saving finish")
con.close()
'''


def make_cache(tmp, steam=False, rc4=False):
    cache, game = tmp / "cache", tmp / "game"
    (cache / "Server").mkdir(parents=True)
    (cache / "Saves" / "Multiplayer" / "srv").mkdir(parents=True)
    (cache / "Server" / "srv.ini").write_bytes(b"DefaultPort=16261\r\nPublic=true\r\nMods=\\MinidoracatUIFor42;\\" + E.VM.encode()
                                              + b"\r\nWorkshopItems=111\r\nRCONPassword=secret\r\n")
    (cache / "Server" / "srv_SandboxVars.lua").write_text("orig", encoding="utf-8")
    (cache / "server-console.txt").write_text(VERSION + LOADING, encoding="utf-8")
    vm_root = (game / "steamapps/workshop/content/108600/111/mods") if steam else (cache / "mods")
    for mid in ("MinidoracatUIFor42", E.VM):
        d = vm_root / mid / "42"
        (d / "media/lua/server").mkdir(parents=True)
        (d / "mod.info").write_text(f"id={mid}\nmodversion=1.0\n", encoding="utf-8")
    (vm_root / E.VM / "42/media/lua/server" / E.ANCHOR).write_text("-- anchor", encoding="utf-8")
    game.mkdir(exist_ok=True)
    jar = tmp / "projectzomboid.jar"
    with zipfile.ZipFile(jar, "w") as z:
        z.writestr("zombie/Lua/ModStorage.class" if rc4 else "zombie/Other.class", b"")
    probe = tmp / "vm_maintenance.lua"
    probe.write_text("-- probe", encoding="utf-8")
    return cache, game, jar, probe


def run_fake(tmp, cache, game, jar, probe, action="inspect", mode="ok", version="42.22.2 3d39148846", **kw):
    fake = tmp / "fake_server.py"
    fake.write_text(FAKE, encoding="utf-8")

    def launch(_game, c, server, _port, _admin):
        root = c / "mod_storage" / E.VM.lower() if E._jar_has_mod_storage(jar) else c / "Lua"
        return [sys.executable, str(fake), str(c), server, str(root), version, mode], jar

    with mock.patch.object(E, "_launch_cmd", launch), mock.patch.object(E, "PROBE_SRC", probe), \
            mock.patch.object(E, "START_TIMEOUT", 15):
        return E.run(cache, "srv", game, action, steam=kw.pop("steam", False), **kw)


class Flow(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.tmp = Path(self._t.name)

    def tearDown(self):
        self._t.cleanup()

    def assert_restored(self, cache, ini):
        self.assertEqual((cache / "Server" / "srv.ini").read_bytes(), ini)
        self.assertEqual((cache / "Server" / "srv_SandboxVars.lua").read_text(encoding="utf-8"), "orig")
        self.assertEqual(list(cache.rglob(E.PROBE_NAME)), [])
        self.assertEqual(list(cache.rglob("vm-maintenance.txt")), [])
        self.assertEqual((cache / "server-console.txt").read_text(encoding="utf-8"), VERSION + LOADING)

    def test_inspect_isolated_digest_and_restore(self):
        cache, game, jar, probe = make_cache(self.tmp)
        ini = (cache / "Server" / "srv.ini").read_bytes()
        (cache / "Server" / "srv_old").mkdir()  # 同名前綴的資料夾不是要還原的檔，收尾不能卡在它
        r = run_fake(self.tmp, cache, game, jar, probe)
        self.assertTrue(r["ok"], r)
        self.assertTrue((cache / "Server" / "srv_old").is_dir())
        self.assertEqual(r["seen"], {"probe": 1, "public": True, "upnp": True, "open": True, "rcon": True, "discord": True,
                                     "ctl": ["inspect", "0", "", "", ""]})
        want = sha256("".join(x + "\n" for x in sorted(ROWS)).encode()).hexdigest()
        self.assertEqual(r["digest"], want)
        self.assertEqual(len(r["tableDigests"]), 11)
        self.assertEqual(r["tableDigests"]["rvStays"], sha256(b"").hexdigest())
        self.assertEqual(r["runner"]["root"], "Lua")
        self.assert_restored(cache, ini)
        self.assertTrue((cache / "vm-engine" / "console.txt").is_file())
        self.assertFalse((cache / "Lua" / "vm-maintenance.json").exists())
        again = run_fake(self.tmp, cache, game, jar, probe)
        self.assertFalse(again["ok"])  # 同一份 cache 不重跑

    def test_rc4_root_and_workshop_copy_removed(self):
        cache, game, jar, probe = make_cache(self.tmp, steam=True, rc4=True)
        r = run_fake(self.tmp, cache, game, jar, probe, action="accept_loss", steam=True, missing=[3, 2])
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["runner"]["root"], "mod_storage")
        self.assertEqual(r["seen"]["ctl"], ["accept_loss", "1", "2,3", "", ""])
        self.assertFalse((cache / "mods" / E.VM).exists())
        self.assertTrue((game / "steamapps/workshop/content/108600/111/mods" / E.VM / "42/media/lua/server" / E.ANCHOR).is_file())
        self.assertEqual(list(game.rglob(E.PROBE_NAME)), [])

    def test_version_mismatch_refused_and_restored(self):
        cache, game, jar, probe = make_cache(self.tmp)
        ini = (cache / "Server" / "srv.ini").read_bytes()
        r = run_fake(self.tmp, cache, game, jar, probe, mode="hang", version="42.23.0-RC4 07fd1381b1")
        self.assertFalse(r["ok"])
        self.assertIn("game version", r["error"])
        self.assert_restored(cache, ini)

    def test_lua_failure_keeps_report_reason(self):
        cache, game, jar, probe = make_cache(self.tmp)
        ini = (cache / "Server" / "srv.ini").read_bytes()
        r = run_fake(self.tmp, cache, game, jar, probe, mode="luafail")
        self.assertFalse(r["ok"])
        self.assertEqual(r["error"], "maintenance Lua reported: unreadable shard 2\nat readShard")
        self.assert_restored(cache, ini)

    def test_broken_stdin_refused_and_restored(self):
        cache, game, jar, probe = make_cache(self.tmp)
        ini = (cache / "Server" / "srv.ini").read_bytes()
        r = run_fake(self.tmp, cache, game, jar, probe, mode="pipe")
        self.assertFalse(r["ok"])
        self.assertIn("stdin closed before quit", r["error"])
        self.assertNotIn("cleanup failed", r["error"])
        self.assert_restored(cache, ini)
        self.assertTrue((cache / "vm-engine" / "console.txt").is_file())

    def test_cleanup_failure_fails_run_but_restores_rest(self):
        cache, game, jar, probe = make_cache(self.tmp, steam=True)
        ini = (cache / "Server" / "srv.ini").read_bytes()
        with mock.patch.object(E.shutil, "rmtree", side_effect=OSError("locked")):
            r = run_fake(self.tmp, cache, game, jar, probe, steam=True)
        self.assertFalse(r["ok"])
        self.assertIn("cleanup failed", r["error"])
        self.assertIn("locked", r["error"])
        self.assert_restored(cache, ini)

    def test_mod_lua_error_refused(self):
        cache, game, jar, probe = make_cache(self.tmp)
        r = run_fake(self.tmp, cache, game, jar, probe, mode="luaerr")
        self.assertFalse(r["ok"])
        self.assertIn("attempted index", r["error"])

    def test_missing_original_console_refused(self):
        cache, game, jar, probe = make_cache(self.tmp)
        (cache / "server-console.txt").unlink()
        r = run_fake(self.tmp, cache, game, jar, probe)
        self.assertFalse(r["ok"])
        self.assertFalse((cache / "vm-engine").exists())


GOS_HDR = "ERROR: General      f:0 st:9> SGlobalObjectSystem.load> Exception thrown\n"
STACK = "\t\tLua((MOD:Minidoracat Vehicle Manager for B42)).readShard(MinidoracatVehicleManager_OwnershipSystem.lua:269)\n"


class Judge(unittest.TestCase):
    def test_load_faults(self):
        text = (GOS_HDR + "\tjava.io.IOException: doesn't appear to be a GlobalObjectSystem file:C:\\x\\" + E.LEDGER
                + "_2.bin at SGlobalObjectSystem.load(SGlobalObjectSystem.java:258).\n" + STACK
                + GOS_HDR + "\tjava.lang.IllegalArgumentException: newLimit < 0: (-1 < 0) at Buffer.createLimitException(null:-1).\n"
                + STACK)
        rep = {"shards": [{"k": 1, "state": "read"}, {"k": 2, "state": "unreadable"}, {"k": 3, "state": "unreadable"}]}
        faults, bad = E._load_faults(text, rep, "inspect")
        self.assertEqual(bad, [])
        other = text.replace(E.ANCHOR, "OtherMod_Shards.lua")  # 別的 MOD 的 readShard 不能當帳本分片損毀證明
        self.assertEqual(len(E._load_faults(other, rep, "inspect")[1]), 2)
        self.assertEqual([(f["k"], f["kind"], f["proven"]) for f in faults], [(2, "bad_header", True), (3, "truncated", False)])
        bounded = "[VM-MAINT] READ 3\n" + GOS_HDR + "\tjava.nio.BufferUnderflowException\n" + STACK + "[VM-MAINT] END 3\n"
        self.assertTrue(E._load_faults(bounded, rep, "inspect")[0][0]["proven"])
        same_time = bounded.replace("READ 3", "READ 2").replace("END 3", "END 2") + bounded
        faults, bad = E._load_faults(same_time, rep, "inspect")
        self.assertEqual(bad, [])
        self.assertEqual([(f["k"], f["proven"]) for f in faults], [(2, True), (3, True)])
        faults, bad = E._load_faults(same_time.replace("[VM-MAINT] END 2", ""), rep, "inspect")
        self.assertEqual(bad, [])
        self.assertEqual([(f["k"], f["proven"]) for f in faults], [(2, False), (3, True)])
        self.assertFalse(E._load_faults(bounded.replace("END 3", "END 4"), rep, "inspect")[0])
        self.assertTrue(E._load_faults(text, rep, "accept_loss")[1])
        rep["shards"][2]["state"] = "read"  # 例外對不到 unreadable 的片
        self.assertTrue(E._load_faults(text, rep, "inspect")[1])
        other = GOS_HDR + "\tjava.io.IOException: boom\n\t\tzombie.globalObjects.SGlobalObjects.initSystems(x)\n"
        self.assertTrue(E._load_faults(other, {"shards": []}, "inspect")[1])

    def test_console_errors(self):
        known = ("ERROR: General      f:0 st:1> AdvancedAnimator$1.visitFileFailed> Exception thrown\n"
                 "\tjava.nio.file.NoSuchFileException: C:\\m\\common\\media\\AnimSets at X.\n"
                 "ERROR: Sound        f:0 st:1 at BrokenFences.addBrokenTiles         > Missing ThumpSound for x\n")
        allowed, fatal = E._console_errors(known)
        self.assertEqual((len(allowed), fatal), (2, []))
        unknown = "ERROR: General      f:0 st:1> Foo.bar> Exception thrown\n\tjava.lang.NullPointerException: x\n"
        self.assertEqual(len(E._console_errors(unknown)[1]), 1)
        trace = "LOG  : General      f:0 st:1> STACK TRACE\n"
        self.assertEqual(len(E._console_errors(trace)[1]), 1)
        # 已知例外的路徑含本 MOD 名稱（本 MOD 沒 AnimSets，或 cachedir 取了這名字）仍放行；換例外、帶 Lua 痕跡、非例外提到本 MOD 都致命
        path_known = ("ERROR: General      f:0 st:1> AdvancedAnimator$1.visitFileFailed> Exception thrown\n"
                      "\tjava.nio.file.NoSuchFileException: D:\\MinidoracatVehicleManager\\mods\\" + E.VM
                      + "\\common\\media\\AnimSets at X.\n")
        self.assertEqual(E._console_errors(path_known), ([E._head(E._blocks(path_known)[0])], []))
        self.assertEqual(len(E._console_errors(path_known.replace("NoSuchFileException", "AccessDeniedException"))[1]), 1)
        lua = path_known + "\t\tLua((MOD:Minidoracat Vehicle Manager for B42)).f(MinidoracatVehicleManager_Server.lua:1)\n"
        self.assertEqual(len(E._console_errors(lua)[1]), 1)
        self.assertEqual(len(E._console_errors("ERROR: General      f:0 st:1> MinidoracatVehicleManager bad state\n")[1]), 1)

    def test_mods_loaded_ids_with_spaces(self):
        text = ("LOG  : Mod          f:0 st:1> loading Mysterious Vehicle Claim Key  \r\n"
                "LOG  : Mod          f:0 st:1> loading translation mod \"CatLangFor42\"\n"
                "LOG  : General      f:0 st:1> loading 5341 zones from map_zone.bin\n"
                "LOG  : Mod          f:0 st:2> loading " + E.VM + "\n")
        wanted = E._mods_loaded(text)
        self.assertEqual(wanted, ["Mysterious Vehicle Claim Key", E.VM])
        with tempfile.TemporaryDirectory() as t:
            cache = Path(t)
            for mid, folder in (("Mysterious Vehicle Claim Key", "MVCK"), (E.VM, E.VM)):
                d = cache / "mods" / folder / "42"
                d.mkdir(parents=True)
                (d / "mod.info").write_text(f"id={mid}\n", encoding="utf-8")
            ini = "Mods=\\Mysterious Vehicle Claim Key;\\" + E.VM + "\n"
            self.assertEqual([m["id"] for m in E._resolve_mods(cache, cache, ini, False, 42022, wanted)], wanted)
            with self.assertRaises(E.Refused):  # Mods= 有、原服沒載入：仍擋
                E._resolve_mods(cache, cache, ini, False, 42022, [E.VM])

    def test_digests_reject_truncation(self):
        raw = ("\n".join(ROWS) + "\n").encode()
        E._digests(raw, COUNTS)
        with self.assertRaises(E.Refused):
            E._digests(raw[:-5], COUNTS)  # 最後一行寫斷
        with self.assertRaises(E.Refused):
            E._digests(raw, dict(COUNTS, knownUsers=2))
        with self.assertRaises(E.Refused):
            E._digests(raw.replace(b"\n", b"\r\n"), COUNTS)

    def test_args(self):
        self.assertEqual(E._args("orphan_release", {"steam": True, "orphan": "1|2|Base.Van|3|4"}), (True, [], "1|2|Base.Van|3|4"))
        for action, kw in (("inspect", {"steam": False, "missing": [1]}), ("inspect", {}), ("verify", {"steam": 1}),
                           ("accept_loss", {"steam": False, "missing": [0]}), ("inspect", {"steam": False, "orphan": "x"}),
                           ("orphan_release", {"steam": False, "orphan": "a\nb"}), ("restore", {"steam": False}),
                           ("verify", {"steam": False, "port": 1})):
            with self.assertRaises(E.Refused, msg=(action, kw)):
                E._args(action, kw)

    def test_ini_set_appends_missing(self):
        out = E._ini_set("Public=true\nPort=1\n", {"Public": "false", "UPnP": "false"})
        self.assertIn("Public=false", out)
        self.assertIn("UPnP=false", out)
        self.assertNotIn("Public=true", out)


if __name__ == "__main__":
    unittest.main()
