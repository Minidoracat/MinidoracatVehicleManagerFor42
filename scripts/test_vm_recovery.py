"""vm_recovery 純函式與檔案流程小測（不啟動專服、不呼叫引擎）。python -m unittest scripts/test_vm_recovery.py"""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import vm_recovery as V

SRV = "srv"
TD = {t: "h" + t for t in V.TABLES}


def facts(**kw):
    f = {"ok": True, "ready": False, "ledgerId": "L1", "revision": 3, "sentinelId": "L1", "sentinelRevision": 3,
         "expected": 3, "records": 2, "mainFlag": "LEDGER_RECORDS_MISSING", "sentinelFlag": "LEDGER_RECORDS_MISSING",
         "fault": "", "checkBroken": False, "gosLimit": False, "worldVersion": 253, "digest": "d", "tableDigests": dict(TD),
         "counts": {"recordsByOid": 2}, "orphans": [], "sizesMatch": True,
         "shards": [{"k": 1, "state": "read", "records": 1, "expected": 1},
                    {"k": 2, "state": "read", "records": 0, "expected": 1},
                    {"k": 3, "state": "read", "records": 1, "expected": 1}]}
    f.update(kw)
    return f


def host(*ks, **sizes):
    h = {k: {"size": sizes.get(f"s{k}", 751), "sha": "x"} for k in (0, *ks)}
    h["gmd"] = True
    return h


GOOD = b"GLOS" + (253).to_bytes(4, "big")


class Request(unittest.TestCase):
    def ok(self, **kw):
        return json.dumps({"case": "c", "action": "", "reason": "", "confirm": "", **kw})

    def deny(self, text, cause):
        with self.assertRaises(V.Stop) as e:
            V.parse_request(text)
        self.assertEqual(e.exception.cause, cause)

    def test_valid_and_rejections(self):
        r = V.parse_request(self.ok(action="restore", reason="回到昨晚", backup=2))
        self.assertEqual(r["backup"], 2)
        self.deny('{"case":"c","case":"d","action":"","reason":"","confirm":""}', "REQUEST_MALFORMED")
        self.deny(self.ok(owner="me"), "REQUEST_UNKNOWN_FIELD")
        self.deny(self.ok(action="restore", reason="x", backup=True), "REQUEST_BAD_TYPE")
        self.deny(self.ok(action="verify", reason="x", backup=1), "REQUEST_FIELD_ACTION_MISMATCH")
        self.deny(self.ok(action="accept_loss", reason=" "), "REQUEST_MISSING_FIELD")
        self.deny(self.ok(action="accept_loss", reason="x", shards=[2, 2]), "REQUEST_BAD_TYPE")
        self.deny(self.ok(action="restore", reason="x"), "REQUEST_MISSING_FIELD")
        self.deny('[1]', "REQUEST_MALFORMED")
        self.deny('{"case":"c","action":"","reason":"","confirm":"","x":NaN}', "REQUEST_MALFORMED")


class Code(unittest.TestCase):
    def test_code_binding_expiry_operator(self):
        code, e = V.issue_code("B", "host\\owner", t=1000)
        self.assertIsNone(V.check_code(e, code.lower().replace("-", " "), "B", "host\\owner", t=1100))
        self.assertEqual(V.check_code(e, code, "B", "host\\owner", t=1000 + V.CODE_TTL + 1), "CODE_EXPIRED")
        self.assertEqual(V.check_code(e, code, "B2", "host\\owner", t=1100), "CASE_CHANGED")
        self.assertEqual(V.check_code(e, code, "B", "host\\other", t=1100), "CODE_OPERATOR_MISMATCH")
        self.assertEqual(V.check_code(e, "AAAA-AAAA-AAAA", "B", "host\\owner", t=1100), "CODE_WRONG")
        e["tries"] = V.CODE_TRIES
        self.assertEqual(V.check_code(e, code, "B", "host\\owner", t=1100), "CODE_LOCKED")
        self.assertNotIn(code, json.dumps(e))


class Audit(unittest.TestCase):
    def test_chain_detects_edit(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "audit.jsonl"
            V.audit_append(p, "a", x=1)
            V.audit_append(p, "b", reason="中文")
            self.assertEqual([r["event"] for r in V.audit_records(p)], ["a", "b"])
            p.write_text(p.read_text(encoding="utf-8").replace('"x":1', '"x":2'), encoding="utf-8")
            with self.assertRaises(V.Stop) as e:
                V.audit_records(p)
            self.assertEqual(e.exception.cause, "AUDIT_TAMPERED")


class Processes(unittest.TestCase):
    def test_blocking(self):
        with tempfile.TemporaryDirectory() as d:
            gs = "java.exe -cp x zombie.network.GameServer"
            self.assertTrue(V.blocking((1, "java.exe", f'{gs} "-cachedir={d}" -servername srv'), d, SRV))
            self.assertTrue(V.blocking((1, "java.exe", f"{gs} -cachedir={d} -servername srv"), d, SRV))
            self.assertFalse(V.blocking((1, "java.exe", f"{gs} -cachedir={d}/work -servername srv"), d, SRV))
            self.assertFalse(V.blocking((1, "java.exe", f"{gs} -cachedir={d} -servername other"), d, SRV))
            self.assertTrue(V.blocking((1, "ProjectZomboid64", None), d, SRV))
            self.assertFalse(V.blocking((1, "notepad.exe", None), d, SRV))
            self.assertFalse(V.blocking((1, "java.exe", "java -jar tool.jar"), d, SRV))

    def test_blocking_fails_closed(self):
        with tempfile.TemporaryDirectory() as h:
            cache, gs = str(Path(h) / "Zomboid"), "java -cp x zombie.network.GameServer -servername srv"
            self.assertTrue(V.blocking((1, "?", None, None), cache, SRV))  # /proc 讀不到命令列
            self.assertTrue(V.blocking((1, "ProjectZomboid6", f"./ProjectZomboid64 -cachedir={cache} -servername srv"), cache, SRV))
            self.assertTrue(V.blocking((1, "java", gs, None), cache, SRV))  # 不知擁有者家目錄
            self.assertTrue(V.blocking((1, "java", gs, h), cache, SRV))
            self.assertFalse(V.blocking((1, "java", gs, str(Path(h) / "other")), cache, SRV))
            if os.name == "nt":
                self.assertTrue(V.blocking((1, "java.exe", f"{gs[:-3]}SRV -cachedir={cache}"), cache, SRV))

    def test_server_name_matches_engine(self):
        for bad in ("my srv", "伺服器", "srv.", ""):
            with self.assertRaises(V.Stop) as e:
                V.Workspace(tempfile.gettempdir(), bad)
            self.assertEqual(e.exception.cause, "BAD_SERVER_NAME")


class AcceptLoss(unittest.TestCase):
    def test_empty_shard_and_missing_ok(self):
        f = facts(shards=[{"k": 1, "state": "read", "records": 1, "expected": 1}, {"k": 2, "state": "missing", "expected": 1}])
        self.assertEqual(V.assess_accept_loss(f, host(1), {}, [[], []]), ([], [2], {}))
        self.assertEqual(V.assess_accept_loss(facts(), host(1, 2, 3), {}, [[], []])[0], [])

    def test_blockers(self):
        cases = [
            (facts(), dict(host(1, 2, 3), gmd=False), "SENTINEL_MISSING"),
            (facts(mainFlag="LEDGER_MAIN_MISSING"), host(1, 2, 3), "MAIN_MISSING"),
            (facts(revision=2), host(1, 2, 3), "REVISION_CONFLICT"),
            (facts(sentinelId="L0"), host(1, 2, 3), "LEDGER_ID_CONFLICT"),
            (facts(mainFlag="LEDGER_OLDER_THAN_SENTINEL"), host(1, 2, 3), "FLAG_NOT_ACCEPTABLE:LEDGER_OLDER_THAN_SENTINEL"),
            (facts(checkBroken=True), host(1, 2, 3), "CHECK_UNAVAILABLE"),
            (facts(mainFlag="", sentinelFlag=""), host(1, 2, 3), "NOTHING_TO_ACCEPT"),
            (facts(shards=[{"k": 1, "state": "missing"}]), host(1), "SHARD_1_HOST_ENGINE_DISAGREE"),
            (facts(shards=[{"k": 1, "state": "unknown"}]), host(1), "SHARD_1_UNKNOWN"),
            (facts(shards=[{"k": 1, "state": "read"}]), host(1, 4), "SHARD_4_NOT_INSPECTED"),
        ]
        for f, h, want in cases:
            self.assertIn(want, V.assess_accept_loss(f, h, {k: GOOD for k in range(1, 5)}, [[], []])[0], want)

    def test_unreadable_needs_proof(self):
        f = facts(shards=[{"k": 1, "state": "read"}, {"k": 2, "state": "unreadable", "expected": 1}])
        # 讀不到但檔頭正常、非 0 B、例外沒帶檔名：不算損毀，也不能明選
        unproven = [[{"k": 2, "kind": "truncated", "proven": False}]] * 2
        b, _, c = V.assess_accept_loss(f, host(1, 2), {2: GOOD}, unproven, chosen=[2])
        self.assertIn("SHARD_2_NOT_PROVEN_CORRUPT", b)
        self.assertEqual(c, {})
        # 0 B：要明選才放行
        b, _, c = V.assess_accept_loss(f, host(1, 2, s2=0), {2: b""}, [[], []])
        self.assertIn("SHARD_2_UNREADABLE_CHOOSE_DROP", b)
        self.assertEqual(V.assess_accept_loss(f, host(1, 2, s2=0), {2: b""}, [[], []], chosen=[2])[0], [])
        # 檔頭壞、兩次引擎都帶檔名
        self.assertEqual(V.assess_accept_loss(f, host(1, 2), {2: b"XXXX\0\0\0\xfd"}, [[], []], chosen=[2])[0], [])
        proven = [[{"k": 2, "proven": True, "message": "EOFException ..._2.bin"}]] * 2
        self.assertEqual(V.assess_accept_loss(f, host(1, 2), {2: GOOD}, proven, chosen=[2])[0], [])
        self.assertIn("SHARD_2_UNREADABLE_FIX_FIRST", V.assess_accept_loss(f, host(1, 2), {2: GOOD}, proven[:1] + [[]])[0])
        # 新版存檔不是損毀
        newer = b"GLOS" + (999).to_bytes(4, "big")
        self.assertIn("SHARD_2_NEWER_VERSION", V.assess_accept_loss(f, host(1, 2), {2: newer}, [[], []], chosen=[2])[0])


class Verify(unittest.TestCase):
    def test_baseline_must_match(self):
        w = V.world_rel(SRV)
        files = {f"{w}/{V.MAIN}.bin": [1, "a"], f"{w}/{V.MAIN}_1.bin": [1, "s"], f"{w}/map_0_0.bin": [1, "m"],
                 "server-console.txt": [1, "c"], "db/srv.db": [1, "p"]}
        b = {"id": 4, "kind": "baseline", "ledgerId": "L1", "revision": 3, "digest": "d", "tableDigests": dict(TD),
             "counts": {"recordsByOid": 2}, "files": files, "otherGlobals": "world"}
        # 只差主檔、GMD、console、線上收件：可 verify
        inc = {"id": 9, "otherGlobals": "world", "files": dict(files, **{f"{w}/{V.MAIN}.bin": [2, "b"], "server-console.txt": [2, "d"],
                                               f"Lua/{V.lua_folder(SRV)}recovery.status.json": [1, "r"]})}
        self.assertEqual(V.assess_verify(facts(), [b], inc, SRV), ([], 4))
        self.assertIn("NO_MATCHING_BASELINE", V.assess_verify(facts(), [b], dict(inc, otherGlobals="stale"), SRV)[0])
        self.assertIn("SHARD_METADATA_MISMATCH", V.assess_verify(facts(sizesMatch=False), [b], inc, SRV)[0])
        self.assertIn("NO_MATCHING_BASELINE", V.assess_verify(facts(digest="e"), [b], inc, SRV)[0])
        self.assertIn("NO_MATCHING_BASELINE", V.assess_verify(facts(revision=2), [b], inc, SRV)[0])
        # 事後匯入的備份、晚於事故的封存都不算事前清冊
        self.assertIn("NO_MATCHING_BASELINE", V.assess_verify(facts(), [dict(b, kind="import")], inc, SRV)[0])
        self.assertIn("NO_MATCHING_BASELINE", V.assess_verify(facts(), [dict(b, id=10)], inc, SRV)[0])
        # 分片、地圖、玩家庫、位置日誌任一不同或增減＝可能混代
        for extra in ({f"{w}/{V.MAIN}_1.bin": [1, "old"]}, {f"{w}/map_0_0.bin": [1, "x"]}, {"db/srv.db": [1, "x"]},
                      {f"Lua/{V.lua_folder(SRV)}positions.txt": [1, "x"]}):
            blk = V.assess_verify(facts(), [b], dict(inc, files=dict(inc["files"], **extra)), SRV)[0]
            self.assertTrue(any(x.startswith("FILES_DIFFER_FROM_BASELINE:1:") for x in blk), extra)


class Applied(unittest.TestCase):
    def after(self, **kw):
        r = facts(ready=True, mainFlag="", sentinelFlag="", revision=4, sentinelRevision=4, expected=2, lossAccepted=True)
        r.update(kw)
        return r

    def test_accept_loss_diff(self):
        inc, plan = facts(), {"records": 2}
        td = dict(TD, meta="m2", sentinel="s2")
        self.assertEqual(V.check_applied("accept_loss", inc, self.after(tableDigests=td), plan, False), [])
        ib = dict(td, identityBindings="i2")
        self.assertEqual(V.check_applied("accept_loss", inc, self.after(tableDigests=ib), plan, True), [])
        self.assertTrue(any("UNAPPROVED_TABLE_CHANGE:identityBindings" in e
                            for e in V.check_applied("accept_loss", inc, self.after(tableDigests=ib), plan, False)))
        self.assertTrue(any("UNAPPROVED_TABLE_CHANGE:quotaOverrides" in e
                            for e in V.check_applied("accept_loss", inc, self.after(tableDigests=dict(td, quotaOverrides="q")), plan, True)))
        self.assertIn("REVISION 3 != 4", V.check_applied("accept_loss", inc, self.after(revision=3, sentinelRevision=3), plan, False))
        self.assertIn("LOSS_NOT_MARKED", V.check_applied("accept_loss", inc, self.after(lossAccepted=False), plan, False))
        self.assertTrue(V.check_applied("accept_loss", inc, {"ok": False, "error": "x"}, plan, False))

    def test_verify_keeps_everything(self):
        inc = facts()
        self.assertEqual(V.check_applied("verify", inc, self.after(revision=3, sentinelRevision=3), {}, False), [])
        self.assertIn("DIGEST_CHANGED", V.check_applied("verify", inc, self.after(revision=3, sentinelRevision=3, digest="z"), {}, False))


class Files(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.cache = Path(self.tmp) / "Zomboid"
        w = self.cache / "Saves" / "Multiplayer" / SRV
        w.mkdir(parents=True)
        (self.cache / "Server").mkdir()
        (self.cache / "Server" / f"{SRV}.ini").write_text("Mods=x\n")
        (self.cache / "Server" / f"{SRV}2.ini").write_text("other\n")
        (w / f"{V.MAIN}.bin").write_bytes(GOOD + b"main")
        (w / f"{V.MAIN}_1.bin").write_bytes(GOOD + b"s1")
        (w / V.GMD).write_bytes(b"gmd")
        (w / "map_0_0.bin").write_bytes(b"map")
        (self.cache / "server-console.txt").write_text("version=42\n")
        (self.cache / "vm-engine").mkdir()
        (self.cache / "vm-engine" / "console.txt").write_text("stale")
        self.ws = V.Workspace(self.cache, SRV)
        self.ws.root.mkdir(parents=True)
        self.ws.operator = "tester"

    def tearDown(self):
        V.rmtree(self.tmp)  # 封存檔是唯讀，要用工具的 rmtree

    def test_archive_materialize_and_change_detection(self):
        meta = self.ws.archive(self.cache, "incident")
        self.assertIn(f"Server/{SRV}.ini", meta["files"])
        self.assertNotIn(f"Server/{SRV}2.ini", meta["files"])
        self.assertFalse(any(r.startswith(("vm-recovery", "vm-engine")) for r in meta["files"]))
        self.assertIn("server-console.txt", meta["files"])
        self.assertEqual(V.host_view(meta, SRV)[0][1]["size"], 10)
        self.assertEqual(self.ws.archive_meta(meta["id"], deep=True)["id"], meta["id"])
        self.ws.source_unchanged(meta)
        dst = self.ws.materialize(self.ws.root / "archives" / "0001" / "files", meta["files"], Path(self.tmp) / "c1",
                                  skip=lambda rel: V.is_ledger_rel(rel, SRV))
        self.assertTrue((dst / V.world_rel(SRV, "map_0_0.bin")).exists())
        self.assertFalse((dst / V.world_rel(SRV, V.GMD)).exists())
        (self.cache / V.world_rel(SRV, f"{V.MAIN}_1.bin")).write_bytes(b"")
        with self.assertRaises(V.Stop) as e:
            self.ws.source_unchanged(meta)
        self.assertEqual(e.exception.cause, "SOURCE_CHANGED")

    def test_globals_compare_only_outside_sentinel(self):
        p = self.cache / V.world_rel(SRV, V.GMD)

        def entry(name, data):
            row = len(name).to_bytes(2, "big") + name + data
            return len(row).to_bytes(4, "big") + row

        def value(sentinel, other):
            p.write_bytes(b"\0\0\0\xfb\0\0\0\2" + entry(b"MinidoracatVehicleManagerSentinel", sentinel) + entry(b"other", other))
            return V.other_globals(p)

        self.assertEqual(value(b"good", b"same"), value(b"recovery", b"same"))
        self.assertNotEqual(value(b"good", b"same"), value(b"good", b"lost"))
        p.write_bytes(p.read_bytes()[:-1])
        self.assertIsNone(V.other_globals(p))

    def test_db_sidecars_and_vanishing_files(self):
        db = self.cache / "db"
        db.mkdir()
        for n in (f"{SRV}.db", f"{SRV}.db-wal", f"{SRV}.db-journal", f"{SRV}2.db-wal"):
            (db / n).write_bytes(b"x")
        files = V.collect(self.cache, SRV)
        self.assertTrue({f"db/{SRV}.db", f"db/{SRV}.db-wal", f"db/{SRV}.db-journal"} <= set(files))
        self.assertNotIn(f"db/{SRV}.db-shm", files)
        self.assertNotIn(f"db/{SRV}2.db-wal", files)
        (db / f"{SRV}.db-wal").unlink()
        self.assertIsNone(V.snapshot(files)[f"db/{SRV}.db-wal"])

    def test_json_secrecy_and_bom(self):
        p = self.ws.root / "x.json"
        old = os.umask(0o002)
        try:
            V.write_json(p, {"a": "車"})
        finally:
            os.umask(old)
        if os.name != "nt":
            self.assertEqual(p.stat().st_mode & 0o777, 0o600)
        self.assertEqual(V.read_json(p), {"a": "車"})
        p.write_bytes(b"\xef\xbb\xbf" + p.read_bytes())
        self.assertEqual(V.read_json(p), {"a": "車"})
        self.assertEqual([q.name for q in self.ws.root.iterdir()], ["x.json"])  # 不留暫存檔

    def test_init_grant_load_permissions(self):
        game = Path(self.tmp) / "game"
        game.mkdir()
        self.ws.lock()  # 另一個帳號正在 init
        with self.assertRaises(V.Stop) as e:
            self.ws.init(game, False)
        self.assertEqual(e.exception.cause, "BUSY")
        self.assertFalse((self.ws.root / "config.json").exists())
        self.ws.unlock()
        self.ws.init(game, False)
        with self.assertRaises(V.Stop) as e:
            V.Workspace(self.cache, SRV).init(game, False)
        self.assertEqual(e.exception.cause, "ALREADY_INITIALIZED")
        ws = V.Workspace(self.cache, SRV).load()
        old = os.umask(0o002)
        try:
            if os.name == "nt":
                ws.grant("someone", True)
            else:
                with self.assertRaisesRegex(V.Stop, "ACCOUNT_UNKNOWN"):
                    ws.grant("vm-no-such-user-94876215", True)
        finally:
            os.umask(old)
        ws = V.Workspace(self.cache, SRV).load()
        if os.name == "nt":
            self.assertIn("someone", ws.config["accounts"])
        if os.name != "nt":
            os.chmod(ws.root, 0o770)
            with self.assertRaises(V.Stop) as e:
                V.Workspace(self.cache, SRV).load()
            self.assertEqual(e.exception.cause, "WORKSPACE_PERMISSIONS")
            os.chmod(ws.root, 0o700)

    def test_console_required(self):
        (self.cache / "server-console.txt").unlink()
        with self.assertRaises(V.Stop) as e:
            self.ws.archive(self.cache, "incident")
        self.assertEqual(e.exception.cause, "CONSOLE_MISSING")

    def test_archive_tamper_and_overlap(self):
        meta = self.ws.archive(self.cache, "incident")
        f = self.ws.root / "archives" / "0001" / "files" / V.world_rel(SRV, V.GMD)
        os.chmod(f, 0o666)
        f.write_bytes(b"evil")
        with self.assertRaises(V.Stop) as e:
            self.ws.archive_meta(meta["id"], deep=True)
        self.assertEqual(e.exception.cause, "ARCHIVE_TAMPERED")
        with self.assertRaises(V.Stop) as e:
            self.ws.archive(self.cache, "import")
        self.assertEqual(e.exception.cause, "PATH_OVERLAP")

    def test_symlink_rejected(self):
        target = Path(self.tmp) / "elsewhere"
        target.mkdir()
        try:
            os.symlink(target, self.cache / "Lua", target_is_directory=True)
        except OSError:
            if os.name != "nt":
                self.skipTest("此帳號不能建 symlink")
            import subprocess  # Windows 一般帳號建不了 symlink，改測 junction（同樣是 reparse point）
            subprocess.run(["cmd", "/c", "mklink", "/J", str(self.cache / "Lua"), str(target)], check=True, capture_output=True)
        with self.assertRaises(V.Stop) as e:
            V.collect(self.cache, SRV)
        self.assertEqual(e.exception.cause, "SYMLINK")

    def test_online_suggestion_only_when_submitted(self):
        d = self.cache / "Lua" / V.lua_folder(SRV)
        d.mkdir(parents=True)
        (d / "recovery.request.json").write_text(json.dumps({"case": "u1", "action": "accept_loss", "reason": "r", "confirm": ""}))
        st = {"case": "u1", "ledgerId": "L1", "state": "submitted", "action": "accept_loss"}
        (d / "recovery.status.json").write_text(json.dumps(st))
        self.assertEqual(V.online_suggestion(self.cache, SRV, facts(), "Lua"), {"action": "accept_loss", "reason": "r"})
        self.assertIsNone(V.online_suggestion(self.cache, SRV, facts(ledgerId="L2"), "Lua"))
        self.assertIsNone(V.online_suggestion(self.cache, SRV, facts(), "mod_storage"))
        new = self.cache / V.LUA_ROOTS[1] / V.lua_folder(SRV)
        new.mkdir(parents=True)
        req = json.dumps({"case": "u1", "action": "restore", "reason": "r", "confirm": ""})
        (new / "recovery.request.json").write_text(req, encoding="utf-8-sig")
        (new / "recovery.status.json").write_text(json.dumps(dict(st, action="restore")))
        self.assertEqual(V.online_suggestion(self.cache, SRV, facts(), "mod_storage"), {"action": "restore", "reason": "r"})
        with self.assertRaisesRegex(V.Stop, "REQUEST_MISSING_FIELD"):
            V.parse_request(req)
        (d / "recovery.status.json").write_text(json.dumps(dict(st, state="waiting")))
        self.assertIsNone(V.online_suggestion(self.cache, SRV, facts(), "Lua"))

    def test_changed_case_and_attempts_cannot_replace_issued_code(self):
        self.ws.config = {"steam": False}
        cid = str(V.uuid.uuid4())
        folder = self.ws.root / "cases" / cid
        folder.mkdir(parents=True)
        (folder.parent / "current").write_text(cid)
        report = {"id": cid, "state": "awaiting_choice", "facts": facts(), "steam": False, "server": SRV,
                  "cache": str(self.cache), "archive": 1, "archiveDigest": "sha"}
        digest = V.sha_text(V.canon(report))
        V.write_json(folder / "report.json", report)
        V.audit_append(self.ws.audit, "case_open", case=cid, reportDigest=digest)
        case = dict(report, reportDigest=digest, state="awaiting_confirm", plan={"action": "accept_loss"})
        req = {"case": cid, "action": "accept_loss", "reason": "abc", "confirm": ""}
        case["requestCore"] = V.request_core(req)
        binding = V.binding_of(self.ws, case, req, case["plan"])
        code, entry = V.issue_code(binding, self.ws.operator)
        V.audit_append(self.ws.audit, "code_issued", case=cid, binding=binding, entryDigest=V.sha_text(V.canon(entry)))
        case["code"] = entry
        V.write_json(self.ws.request, req)
        self.ws.save_case(dict(case, facts=facts(records=99)))
        with self.assertRaisesRegex(V.Stop, "CASE_TAMPERED"):
            self.ws.current_case()
        self.ws.save_case(case)
        for _ in range(3):
            with self.assertRaisesRegex(V.Stop, "CODE_WRONG"):
                V.cmd_confirm(self.ws, None, lambda _: "x")
        with self.assertRaisesRegex(V.Stop, "CODE_LOCKED"):
            V.cmd_confirm(self.ws, None, lambda _: code)
        V.audit_append(self.ws.audit, "code_used", case=cid, binding=binding)
        with self.assertRaisesRegex(V.Stop, "REPLAY"):
            V.cmd_confirm(self.ws, None, lambda _: code)


if __name__ == "__main__":
    unittest.main()
