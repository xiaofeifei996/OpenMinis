#!/usr/bin/env python3
"""Static guard: the TrollStore signing entitlements must actually carry JIT."""
from __future__ import annotations

import plistlib
import re
import sys
import textwrap
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/ios116-six.yml"

REQUIRED = {
    "com.apple.security.cs.allow-jit": True,
    "get-task-allow": True,
    "application-identifier": "com.openminis.app",
}
# These change process trust / container semantics and made the app die at exec on iOS 16.4.1.
FORBIDDEN = ("platform-application", "dynamic-codesigning",
             "com.apple.security.cs.allow-unsigned-executable-memory")


def main() -> int:
    text = WORKFLOW.read_text()
    blocks = re.findall(r"<<'PLIST'\n(.*?)\n\s*PLIST\n", text, re.S)
    assert len(blocks) == 1, f"expected one entitlements heredoc, found {len(blocks)}"
    entitlements = plistlib.loads(textwrap.dedent(blocks[0]).encode())

    for key, expected in REQUIRED.items():
        assert entitlements.get(key) == expected, f"{key}={entitlements.get(key)!r}, expected {expected!r}"
    assert entitlements["com.apple.security.application-groups"] == ["group.com.openminis.app"]
    for key in FORBIDDEN:
        assert key not in entitlements, f"forbidden entitlement present: {key}"

    # Every appex and the app itself must be signed with that plist, never bare ad-hoc.
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith('codesign --force --sign - "$EXTENSION"') or stripped.startswith('codesign --force --sign - "$APP_PATH"'):
            assert '--entitlements "$ENTITLEMENTS"' in stripped, stripped
        assert '--sign - --preserve-metadata' not in stripped, stripped

    # The build must prove the entitlements survived signing, not merely echo the input.
    assert 'JIT ENTITLEMENTS OK' in text
    assert "'-d', '--entitlements', ':-'" in text
    assert "rglob('*.appex')" in text

    print("JIT entitlements: only com.apple.security.cs.allow-jit added; no platform-application, "
          "no dynamic-codesigning, no unsigned-executable-memory")
    print("PASS JIT-entitlement static check")
    return 0


if __name__ == "__main__":
    sys.exit(main())