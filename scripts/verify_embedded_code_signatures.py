#!/usr/bin/env python3
"""Verify the embedded code signature of every Mach-O in an app bundle.

Why this exists: Xcode's Release-only "Strip Third-Party VAD Framework Symbols"
phase rewrites framework binaries after they were signed, and the workflow builds
with CODE_SIGNING_ALLOWED=NO, so nothing re-signs them. `codesign --verify --deep`
did not report the resulting damage on the 0aacfd3 build, so we check the
CodeDirectory page hashes directly: any page whose SHA-256 no longer matches, or a
codeLimit beyond the file size, fails the build.

A binary with no code signature at all is a warning, not a failure: Debug builds
legitimately ship unsigned *.debug.dylib and __preview.dylib helper binaries. The
defect class this gate exists for is a signature that no longer matches its own
contents.

Usage: verify_embedded_code_signatures.py <app-bundle>
Exit:  0 no stale or mismatched signature, 1 otherwise (unsigned binaries only warn).
"""
import hashlib
import struct
import sys
from pathlib import Path

MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM = 0xCEFAEDFE
MH_CIGAM_64 = 0xCFFAEDFE
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSSLOT_CODEDIRECTORY = 0
HASH_SHA256 = 2


class Bad(Exception):
    pass


class Unsigned(Exception):
    """No LC_CODE_SIGNATURE at all; reported as a warning by default."""


def read_macho(path):
    data = path.read_bytes()
    if len(data) < 32:
        raise Bad('file too small')
    magic = struct.unpack('<I', data[:4])[0]
    if magic in (MH_CIGAM, MH_CIGAM_64):
        raise Bad('big-endian Mach-O is not supported by this checker')
    if magic not in (MH_MAGIC, MH_MAGIC_64):
        raise Bad('not a Mach-O')
    wide = magic == MH_MAGIC_64
    ncmds = struct.unpack('<I', data[16:20])[0]
    offset = 32
    signature = None
    cmd_size_min = 8
    for _ in range(ncmds):
        if offset + cmd_size_min > len(data):
            raise Bad('truncated load commands')
        cmd, size = struct.unpack('<II', data[offset:offset + 8])
        if size < 8:
            raise Bad('invalid load command size')
        if cmd == LC_CODE_SIGNATURE:
            signature = struct.unpack('<II', data[offset + 8:offset + 16])
        offset += size
    return data, signature


def check(path):
    data, signature = read_macho(path)
    if signature is None:
        raise Unsigned('no LC_CODE_SIGNATURE')
    offset, size = signature
    if offset + size > len(data):
        raise Bad('code signature blob runs past end of file')
    blob = data[offset:offset + size]
    magic, length, count = struct.unpack('>III', blob[:12])
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        raise Bad('unexpected signature superblob magic %#x' % magic)
    if length > size:
        raise Bad('signature superblob length exceeds LC_CODE_SIGNATURE size')
    cursor = 12
    directory = None
    for _ in range(count):
        slot, slot_offset = struct.unpack('>II', blob[cursor:cursor + 8])
        cursor += 8
        if slot == CSSLOT_CODEDIRECTORY:
            directory = blob[slot_offset:]
    if directory is None:
        raise Bad('no CodeDirectory slot')
    if struct.unpack('>I', directory[:4])[0] != 0xFADE0C02:
        raise Bad('unexpected CodeDirectory magic')
    (_, cd_length, _, flags, hash_offset, _, _, n_code, code_limit) = struct.unpack(
        '>IIIIIIIII', directory[:36])
    hash_size, hash_type, _, log_page = struct.unpack('>BBBB', directory[36:40])
    if hash_type != HASH_SHA256 or hash_size != 32:
        raise Bad('unsupported hash type %d/%d' % (hash_type, hash_size))
    page = 1 << log_page if log_page else 0
    if page <= 0:
        raise Bad('invalid page size')
    if code_limit > len(data):
        raise Bad('codeLimit %d exceeds file size %d (stale signature)' % (code_limit, len(data)))
    if hash_offset + n_code * hash_size > cd_length:
        raise Bad('CodeDirectory hash table out of bounds')
    bad = []
    for index in range(n_code):
        start = index * page
        chunk = data[start:min(start + page, code_limit)]
        want = directory[hash_offset + index * hash_size:hash_offset + (index + 1) * hash_size]
        if hashlib.sha256(chunk).digest() != want:
            bad.append(index)
            if len(bad) >= 5:
                break
    if bad:
        raise Bad('%d of %d pages do not match the signature (first: %s)'
                  % (len(bad), n_code, bad))
    return n_code, flags


def main(argv):
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[-2], file=sys.stderr)
        return 2
    root = Path(argv[1])
    if not root.is_dir():
        print('Not an app bundle: %s' % root, file=sys.stderr)
        return 2
    failures = 0
    warnings = 0
    checked = 0
    for path in sorted(root.rglob('*')):
        if not path.is_file() or path.is_symlink():
            continue
        try:
            with path.open('rb') as handle:
                head = handle.read(4)
        except OSError as error:
            print('READ ERROR %s: %s' % (path.relative_to(root), error), file=sys.stderr)
            failures += 1
            continue
        if len(head) < 4 or struct.unpack('<I', head)[0] not in (
                MH_MAGIC, MH_MAGIC_64, MH_CIGAM, MH_CIGAM_64):
            continue
        checked += 1
        try:
            pages, flags = check(path)
        except Unsigned:
            warnings += 1
            print('WARN %s: unsigned Mach-O' % path.relative_to(root))
        except Bad as error:
            print('FAIL %s: %s' % (path.relative_to(root), error), file=sys.stderr)
            failures += 1
        except Exception as error:  # noqa: BLE001 - never let a parser bug pass silently
            print('FAIL %s: unreadable (%s)' % (path.relative_to(root), error), file=sys.stderr)
            failures += 1
        else:
            print('PASS %s: %d pages, flags %d' % (path.relative_to(root), pages, flags))
    if checked == 0:
        print('No Mach-O binaries found under %s' % root, file=sys.stderr)
        return 1
    print('Checked %d Mach-O binaries, %d failed, %d unsigned'
          % (checked, failures, warnings))
    return 0 if failures == 0 else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
