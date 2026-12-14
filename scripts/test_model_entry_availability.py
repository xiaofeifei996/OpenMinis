#!/usr/bin/env python3
"""Offline ModelEntry regression. Run with --require-runtime on Swift CI."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess

root = Path(__file__).resolve().parents[1]
ios = root / 'src/ios'
parser = argparse.ArgumentParser(description=__doc__)
mode = parser.add_mutually_exclusive_group()
mode.add_argument('--static-only', action='store_true')
mode.add_argument('--require-runtime', action='store_true')
args = parser.parse_args()
source = (ios / 'Providers/ModelEntry.swift').read_text().split('\nextension ModelEntry {')[0]
for fragment in ('var absentSince: Date?', 'absentSince: Date? = nil',
                 'var isUnavailableFromProvider: Bool { absentSince != nil }',
                 'decodeIfPresent(Date.self, forKey: .absentSince)',
                 'encodeIfPresent(absentSince, forKey: .absentSince)',
                 'lhs.absentSince == rhs.absentSince', 'hasher.combine(absentSince)'):
    if fragment not in source:
        raise SystemExit('Missing ModelEntry contract: ' + fragment)
print('PASS ModelEntry source checks', flush=True)
swift = shutil.which('swift')
if args.static_only or not swift:
    if args.require_runtime:
        raise SystemExit('Swift required but not found')
    print('SKIP Swift runtime')
    raise SystemExit(0)

support = (root / 'scripts/trae-store-tests/Support.swift').read_text().split('enum ProviderType {')[0]
fixture = ios / 'MinisTests/Fixtures/b01x_ios_full_provider_config.json'
row = next(e for e in json.loads(fixture.read_text())['modelEntries'] if 'absentSince' in e)
# Required only by the test double's synthesized Decodable.
row['model'].setdefault('limitsReportedByEndpoint', False)
program = support + source + '\nlet data = Data(#"' + json.dumps(row) + '"#.utf8)\n' + r'''
let decoder = JSONDecoder(), encoder = JSONEncoder()
decoder.dateDecodingStrategy = .iso8601
encoder.dateEncodingStrategy = .iso8601
let old = try decoder.decode(ModelEntry.self, from: data)
precondition(old.isUnavailableFromProvider && !old.isUserModified)
let saved = try decoder.decode(ModelEntry.self, from: encoder.encode(old))
precondition(saved == old)
let listed = ModelEntry(uuid: old.uuid, providerInstanceId: old.providerInstanceId, model: old.baseModel)
var db = ModelEntry(uuid: old.uuid, providerInstanceId: old.providerInstanceId,
                    model: old.baseModel, userModifiedAt: nil, absentSince: old.absentSince)
precondition(db == old && db.id == listed.id && Set([listed, db, old]).count == 2)
db.absentSince = nil
precondition(db == listed && !listed.isUnavailableFromProvider)
let clean = try encoder.encode(listed)
let object = try JSONSerialization.jsonObject(with: clean) as! [String: Any]
precondition(object["absentSince"] == nil && object["isUnavailableFromProvider"] == nil)
let restored = try decoder.decode(ModelEntry.self, from: clean)
precondition(restored == listed && restored.absentSince == nil)
print("PASS ModelEntry availability and Codable")
'''
subprocess.run([swift, '-'], input=program, text=True, check=True, timeout=120)
