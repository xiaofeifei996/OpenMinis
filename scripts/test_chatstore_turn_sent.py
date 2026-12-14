#!/usr/bin/env python3
"""Exercise the merged ChatStore SQL on an in-memory database, without iOS."""
from pathlib import Path
import re
import sqlite3

chat = Path(__file__).resolve().parents[1] / 'src/ios/Agent/Chat'
messages = (chat / 'ChatStore+Messages.swift').read_text()
backup = (chat / 'ChatStore+BackupRestore.swift').read_text()
schema = (chat / 'ChatStore+Schema.swift').read_text()
crud = (chat / 'ChatStore+SessionCRUD.swift').read_text()


def statement(source, prefix):
    matches = [s.strip() for s in re.findall(r'"""(.*?)"""', source, re.S)
               if s.strip().startswith(prefix)]
    assert len(matches) == 1, prefix
    return matches[0]


insert = statement(messages, 'INSERT INTO messages (id,')
load = statement(messages, 'SELECT id, session_id, role, parts_json, created_at, token_usage, reasoning_content,')
restore = statement(backup, 'INSERT OR REPLACE INTO messages')
flags = crud.split('static func partFlagsSQLExpr(_ col: String) -> String {', 1)[1].split('}', 1)[0]
expr = ''.join(line.strip().removeprefix('+ ').strip('"') for line in flags.splitlines())
expr = expr.replace(r'\"', '"').replace(r'\(col)', '?4')
for name in ['partFlagHasText', 'partFlagHasToolUse']:
    value = re.search(r'static let ' + name + r': Int = (\d+)', crud)[1]
    expr = expr.replace('\\(' + name + ')', value)
restore = restore.replace(r'\(Self.partFlagsSQLExpr("?4"))', expr)
for token in ['sqlite3_bind_int(stmt, 18, successfulTurnEnd ? 1 : 0)',
              'sqlite3_bind_null(stmt, 18)', 'index: 19, value: message.sentTime',
              'sqlite3_column_type(stmt, 15)', 'sqlite3_column_int64(stmt, 15)',
              'msg.sentTime = sqlite3_column_text(stmt, 16)']:
    assert token in messages, token
for token in ['sqlite3_bind_int(ins, 15, isSuccessfulTurnEnd ? 1 : 0)',
              'sqlite3_bind_null(ins, 15)', 'bindText(ins, 16, sentTime)']:
    assert token in backup, token

columns = insert.split('(', 1)[1].split(')', 1)[0].split(', ')
assert columns[-2:] == ['successful_turn_end', 'sent_time']
base = ['m', 's', 'assistant', '[{"type":"text","text":"hello"}]', 'now', None,
        1, None, 0, 'now']
identity = ['model', 'name', 'type', 'provider']
for existing in (None, 'successful_turn_end', 'sent_time'):
    db = sqlite3.connect(':memory:')
    db.execute('CREATE TABLE messages (' + ', '.join(columns[:-2]) + ', PRIMARY KEY(id))')
    for key in columns[-2:]:
        kind = re.search(r'addColumnIfMissing\(table: "messages", column: "' + key +
                         r'", definition: "(\w+)"\)', schema)[1]
        if key == existing:
            db.execute(f'ALTER TABLE messages ADD COLUMN {key} {kind}')
    for key, kind in [('successful_turn_end', 'INTEGER'), ('sent_time', 'TEXT')]:
        if key not in [r[1] for r in db.execute('pragma table_info(messages)')]:
            db.execute(f'ALTER TABLE messages ADD COLUMN {key} {kind}')

    def check(end, sent):
        rows = list(db.execute(load, ['s']))
        assert len(rows) == 1 and rows[0][10:14] == tuple(identity), rows
        assert rows[0][15:17] == (end, sent), rows
        assert db.execute('SELECT part_flags FROM messages').fetchone() == (1,)

    def replace(end, sent):
        db.execute(restore, base + identity + [end, sent])

    db.execute(insert, base + [None, 1] + identity + ['echo', 1, 'initial'])
    check(1, 'initial')
    replace(None, None)
    check(1, 'initial')
    replace(0, None)
    check(0, 'initial')
    replace(None, 'new')
    check(0, 'new')
    replace(1, 'replaced')
    check(1, 'replaced')
    db.execute('DELETE FROM messages')
    replace(None, None)
    check(None, None)
    db.close()
    print('PASS: ChatStore append/load + restore, pre-existing field:', existing)
