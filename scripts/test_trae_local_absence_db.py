#!/usr/bin/env python3
"""Offline SQLite/source-wiring self-check; does NOT execute or compile Swift."""
from pathlib import Path
import re
import sqlite3
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "src/ios/Providers/ProviderConfigDB.swift").read_text()
TABLE = "provider_trae_entry_absence"


def function(name):
    match = re.search(r"(?m)^    (?:(?:private|static) )*func " + name + r"\b", SOURCE)
    if not match:
        raise AssertionError("Missing Swift function: " + name)
    end = SOURCE.index("\n    }", match.start()) + len("\n    }")
    return SOURCE[match.start():end]


def sql_in(source):
    return [textwrap.dedent(s) for s in re.findall(r'"""\n(.*?)\n\s*"""', source, re.S)]


DDL = sql_in(function("ensureTraeEntryAbsenceTable"))[0]
WRITE = function("replaceTraeEntryAbsences")
INSERT = sql_in(WRITE)[0]
DELETE = re.search(r'Self.exec\(db: db, "(DELETE FROM ' + TABLE + r')"\)', WRITE).group(1)
READ = sql_in(function("loadTraeEntryAbsences"))[0]
SYNC_DDL = [s for s in sql_in(function("runMigrations"))
            if re.match(r"CREATE TABLE provider_(instances|model_entries|model_groups)\b", s)]
ENTRY_INSERT = sql_in(function("upsertEntryRow"))[0]
INSTANCE_INSERT = sql_in(function("upsertInstanceRow"))[0]
INSTANCES = [("cn", "trae"), ("intl", "traeInternational"), ("other", "openAI")]
ENTRIES = [("entry-cn", "cn", 1700000000.125),
           ("entry-intl", "intl", 1700000001.75),
           ("entry-other", "other", 1700000002.5)]


def connect(path=":memory:"):
    db = sqlite3.connect(path)
    db.execute("PRAGMA foreign_keys = ON")
    # Sidecar creation really runs before the version gate / initial sync DDL.
    db.execute(DDL)
    for sql in SYNC_DDL:
        db.execute(sql)
    db.execute("PRAGMA user_version = 2")
    for iid, kind in INSTANCES:
        db.execute("INSERT INTO provider_instances (id,label,provider_type,created_at,updated_at,extras_json) "
                   "VALUES (?,?,?,100,200,?)", (iid, iid, kind, '{"unknown":"keep-instance"}'))
    for eid, iid, _ in ENTRIES:
        db.execute("INSERT INTO provider_model_entries "
                   "(id,provider_instance_id,base_model_json,updated_at,extras_json) VALUES (?,?,?,300,?)",
                   (eid, iid, '{"id":"catalog-model"}', '{"unknown":"keep-entry"}'))
    db.commit()
    return db


def maintain(db, entries=ENTRIES, instances=INSTANCES):
    """Execute extracted SQL; mirror the source-asserted Trae/nil filters only."""
    trae_ids = {iid for iid, kind in instances if kind in ("trae", "traeInternational")}
    db.execute(DELETE)
    for eid, iid, since in entries:
        if iid in trae_ids and since is not None:
            db.execute(INSERT, (eid, iid, since))


def read_back(db):
    return {(eid, iid): since for eid, iid, since in db.execute(READ)}


def raw_state(db):
    return db.execute("SELECT * FROM " + TABLE + " ORDER BY entry_id, instance_id").fetchall()


def synced_rows(db):
    return {table: db.execute("SELECT * FROM " + table + " ORDER BY id").fetchall()
            for table in ("provider_instances", "provider_model_entries", "provider_model_groups")}


def replacement_values(db, sql, table, row_id):
    cols = re.search(r"\((.*?)\)\s*VALUES", sql, re.S).group(1)
    return db.execute("SELECT " + cols + " FROM " + table + " WHERE id = ?", (row_id,)).fetchone()


class TraeLocalAbsenceTests(unittest.TestCase):
    def setUp(self):
        self.db = connect()
        self.addCleanup(self.db.close)

    def test_source_wiring_and_sync_boundary(self):
        migrations = function("runMigrations")
        self.assertLess(migrations.index("Self.ensureTraeEntryAbsenceTable(db: db)"),
                        migrations.index("if current >= schemaVersion"))
        self.assertIn("static let schemaVersion: Int32 = 2", SOURCE)
        self.assertEqual(len(SYNC_DDL), 3)
        for sql in SYNC_DDL:
            self.assertNotIn("absent", sql)
        bulk = function("bulkReplace")
        hook = "\n        replaceTraeEntryAbsences(from: config)"
        self.assertEqual(bulk.count(hook), 1)
        self.assertLess(bulk.index("insertAgentLoopIdRow(kind: \"group\""), bulk.index(hook))
        self.assertLess(bulk.index(hook), bulk.index('Self.exec(db: db, "COMMIT")'))
        dump = function("dumpProviderConfig")
        self.assertIn("let traeEntryAbsences = loadTraeEntryAbsences()", dump)
        self.assertIn("absentSince: traeEntryAbsences[id]?[instanceId]", dump)
        load = function("loadTraeEntryAbsences")
        self.assertIn("result[Self.text(stmt, 0), default: [:]][Self.text(stmt, 1)]", load)
        self.assertIn("Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))", load)
        self.assertIn("$0.providerType == .trae || $0.providerType == .traeInternational", WRITE)
        self.assertIn("}.map(\\.id))", WRITE)
        self.assertIn("for entry in config.modelEntries where traeInstanceIds.contains(entry.providerInstanceId)", WRITE)
        self.assertIn("guard let since = entry.absentSince else { continue }", WRITE)
        self.assertLess(WRITE.index(DELETE), WRITE.index("for entry in config.modelEntries"))
        self.assertIn("sqlite3_bind_text(stmt, 1, entry.uuid,", WRITE)
        self.assertIn("sqlite3_bind_text(stmt, 2, entry.providerInstanceId,", WRITE)
        self.assertIn("sqlite3_bind_double(stmt, 3, since.timeIntervalSince1970)", WRITE)
        self.assertIn("sqlite3_reset(stmt)", WRITE)
        self.assertIn("sqlite3_clear_bindings(stmt)", WRITE)
        for name in ("loadAllEntryRows", "loadAllInstanceRows", "loadAllGroupRows", "counts",
                     "upsertEntryRow", "upsertInstanceRow", "upsertGroupRow"):
            self.assertNotIn(TABLE, function(name))
            self.assertNotIn("absentSince", function(name))
        self.assertEqual(SOURCE.count(TABLE), 4)  # CREATE / INSERT / DELETE / local SELECT only
        self.assertNotIn("extras_json", DDL + INSERT + DELETE + READ)
        self.assertNotIn("updated_at", DDL + INSERT + DELETE + READ)
        self.assertNotIn("FOREIGN KEY", DDL.upper())
        self.assertNotIn("TRIGGER", DDL.upper())

    def test_create_is_idempotent_at_current_schema_version(self):
        before = synced_rows(self.db)
        columns = self.db.execute("PRAGMA table_info(provider_model_entries)").fetchall()
        self.db.execute("DROP TABLE " + TABLE)  # existing v2 install predating this local table
        self.db.execute(DDL)
        self.db.execute(DDL)
        self.assertEqual(self.db.execute("PRAGMA user_version").fetchone(), (2,))
        self.assertEqual(self.db.execute("PRAGMA foreign_key_list(" + TABLE + ")").fetchall(), [])
        self.assertEqual(self.db.execute("PRAGMA table_info(provider_model_entries)").fetchall(), columns)
        self.assertEqual(synced_rows(self.db), before)

    def test_cold_reopen_round_trip_leaves_sync_rows_unchanged(self):
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / "provider-config.db")
            db = connect(path)
            before = synced_rows(db)
            maintain(db)
            db.commit()
            db.close()
            db = sqlite3.connect(path)
            try:
                db.execute(DDL)
                self.assertEqual(read_back(db), {("entry-cn", "cn"): ENTRIES[0][2],
                                                ("entry-intl", "intl"): ENTRIES[1][2]})
                self.assertEqual(synced_rows(db), before)
            finally:
                db.close()

    def test_repeated_local_snapshot_preserves_first_absence_without_timestamp_bump(self):
        before = synced_rows(self.db)
        maintain(self.db)
        for _ in range(3):
            entries = [(eid, iid, since) for (eid, iid), since in read_back(self.db).items()]
            maintain(self.db, entries)
        self.assertEqual(read_back(self.db)[("entry-cn", "cn")], ENTRIES[0][2])
        self.assertEqual(synced_rows(self.db), before)

    def test_recovery_clears_absence_without_changing_synced_rows(self):
        maintain(self.db)
        before = synced_rows(self.db)
        maintain(self.db, [(eid, iid, None) for eid, iid, _ in ENTRIES])
        self.assertEqual(raw_state(self.db), [])
        self.assertEqual(read_back(self.db), {})
        self.assertEqual(synced_rows(self.db), before)

    def test_non_trae_instance_is_excluded(self):
        maintain(self.db)
        self.assertEqual(len(raw_state(self.db)), 2)
        self.assertNotIn(("entry-other", "other"), read_back(self.db))

    def test_entry_replace_from_sync_preserves_local_absence(self):
        maintain(self.db)
        values = list(replacement_values(self.db, ENTRY_INSERT, "provider_model_entries", "entry-cn"))
        for remote_stamp in (999999.0, 1.0):  # independent of newer/older entry.updated_at
            values[8] = remote_stamp
            self.db.execute(ENTRY_INSERT, values)
            self.assertEqual(read_back(self.db)[("entry-cn", "cn")], ENTRIES[0][2])
        before = synced_rows(self.db)
        # Actual inbound flow: DB dump overlays local state before bulkReplace.
        maintain(self.db, [(eid, iid, since) for (eid, iid), since in read_back(self.db).items()])
        self.assertEqual(read_back(self.db)[("entry-cn", "cn")], ENTRIES[0][2])
        self.assertEqual(synced_rows(self.db), before)

    def test_instance_replace_does_not_cascade_delete_sidecar(self):
        maintain(self.db)
        saved = raw_state(self.db)
        entry = replacement_values(self.db, ENTRY_INSERT, "provider_model_entries", "entry-cn")
        instance = list(replacement_values(self.db, INSTANCE_INSERT, "provider_instances", "cn"))
        instance[1] = "remote label"
        self.db.execute(INSTANCE_INSERT, instance)
        # Verify foreign_keys=ON really exercised REPLACE's delete cascade.
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM provider_model_entries WHERE id='entry-cn'").fetchone(), (0,))
        self.assertEqual(raw_state(self.db), saved)
        self.assertNotIn(("entry-cn", "cn"), read_back(self.db))  # do not expose an orphan
        self.db.execute(ENTRY_INSERT, entry)
        self.assertEqual(read_back(self.db)[("entry-cn", "cn")], ENTRIES[0][2])
        maintain(self.db, [(eid, iid, since) for (eid, iid), since in read_back(self.db).items()])
        self.assertEqual(raw_state(self.db), saved)

    def test_deleted_entry_and_instance_are_cleaned_at_snapshot_end(self):
        maintain(self.db)
        self.db.execute("DELETE FROM provider_model_entries WHERE id='entry-cn'")
        self.db.execute("DELETE FROM provider_instances WHERE id='intl'")
        self.assertEqual(read_back(self.db), {})
        maintain(self.db, [ENTRIES[2]], [INSTANCES[0], INSTANCES[2]])
        self.assertEqual(raw_state(self.db), [])

    def test_reparent_and_type_change_do_not_leak_old_state(self):
        maintain(self.db)
        self.db.execute("UPDATE provider_model_entries SET provider_instance_id='intl' WHERE id='entry-cn'")
        self.db.execute("UPDATE provider_instances SET provider_type='openAI' WHERE id='intl'")
        self.assertEqual(read_back(self.db), {})
        maintain(self.db, [("entry-cn", "intl", None), ENTRIES[1], ENTRIES[2]],
                 [("cn", "trae"), ("intl", "openAI"), ("other", "openAI")])
        self.assertEqual(raw_state(self.db), [])

    def test_injected_orphan_and_wrong_instance_are_ignored_and_cleaned(self):
        for row in [("missing-entry", "cn", 1), ("entry-cn", "missing-instance", 2),
                    ("entry-cn", "intl", 3), ("entry-other", "other", 4)]:
            self.db.execute(INSERT, row)
        self.assertEqual(read_back(self.db), {})
        maintain(self.db, [(eid, iid, None) for eid, iid, _ in ENTRIES])
        self.assertEqual(raw_state(self.db), [])

    def test_snapshot_transaction_rollback_preserves_previous_state(self):
        maintain(self.db)
        self.db.commit()
        before = raw_state(self.db)
        self.db.execute("BEGIN IMMEDIATE")
        maintain(self.db, [])
        self.assertEqual(raw_state(self.db), [])
        self.db.rollback()
        self.assertEqual(raw_state(self.db), before)

    def test_synced_rows_do_not_carry_absence_to_another_device(self):
        maintain(self.db)
        peer = connect()
        try:
            for iid, _ in INSTANCES:
                peer.execute(INSTANCE_INSERT, replacement_values(self.db, INSTANCE_INSERT, "provider_instances", iid))
            for eid, _, _ in ENTRIES:
                peer.execute(ENTRY_INSERT, replacement_values(self.db, ENTRY_INSERT, "provider_model_entries", eid))
            self.assertEqual(synced_rows(peer), synced_rows(self.db))
            self.assertEqual(read_back(peer), {})
            self.assertEqual(raw_state(peer), [])
            self.assertEqual(len(read_back(self.db)), 2)
        finally:
            peer.close()


if __name__ == "__main__":
    print("Offline self-check: real SQLite SQL extracted from ProviderConfigDB.swift + source wiring; no Swift execution.", flush=True)
    unittest.main(verbosity=2)
