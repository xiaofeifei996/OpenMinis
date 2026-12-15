#!/usr/bin/env bash
# Use only the tools needed for the device build. Rebuilding all of LLVM
# via Homebrew takes longer than the whole CI job on macOS Intel.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?}" "${GITHUB_PATH:?}" "${GITHUB_ENV:?}"
work="$RUNNER_TEMP/openminis-tools"
mkdir -p "$work/bin"
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
go version
ninja --version
cmake --version
python3 -m venv "$work/env"
pip="$work/env/bin/pip"
"$pip" install --only-binary=:all: --no-deps --require-hashes -r /dev/stdin <<'EOF'
meson==1.12.1 --hash=sha256:930bc7542cbd9f57009e182fd014eba48cf1a0180a7b9006d2d32d8f168d8b02
EOF
echo "$work/env/bin" >> "$GITHUB_PATH"
"$work/env/bin/meson" --version

# Only iSH needs a Linux ELF linker. Keep the tool selection scoped to
# that step; frameworks and app code must still use Xcode's tools.
llvm="$(brew --prefix llvm@20)/bin"
if [[ ! -x "$llvm/clang" ]]; then llvm="$(dirname "$(xcrun -f clang)")"; fi
export PATH="$work/bin:$llvm:$PATH"
echo "ISH_TOOL_PATH=$work/bin:$llvm" >> "$GITHUB_ENV"
clang --version
probe() {
  local vdso=deps/ish/vdso/arm64
  clang -target aarch64-linux-gnu -fuse-ld=lld -nostdlib -shared -fPIC -ffreestanding \
    "$vdso/vdso.S" "$vdso/vdso.c" "-Wl,-T,$vdso/vdso.lds" -Wl,--hash-style,sysv -o "$work/probe.elf" &&
    python3 -c 'import sys; b=open(sys.argv[1],"rb").read(20); sys.exit(not (b[:6]==b"\x7fELF\x02\x01" and b[16:20]==b"\x03\x00\xb7\x00"))' "$work/probe.elf"
}
if ! command -v ld.lld || ! probe; then
  if command -v rustc >/dev/null; then
    rustbin="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | while read -r k v; do if [[ $k == host: ]]; then echo "$v"; fi; done)/bin"
    if [[ -x "$rustbin/rust-lld" ]]; then
      printf '#!/bin/bash\nexec "%s/rust-lld" -flavor gnu "$@"\n' "$rustbin" > "$work/bin/ld.lld"
      chmod +x "$work/bin/ld.lld"
    fi
  fi
  if ! command -v ld.lld || ! probe; then
    # Standalone prebuilt LLVM linker included in the Intel macOS wheel.
    "$pip" install --only-binary=:all: --no-deps --require-hashes -r /dev/stdin <<'EOF'
ziglang==0.14.1 --hash=sha256:7b880229c41e822c0388318de89dffe034a146ce44a7342b7e74b167329a67b9
EOF
    printf '#!/bin/bash\nexec "%s/env/bin/python" -m ziglang ld.lld "$@"\n' "$work" > "$work/bin/ld.lld"
    chmod +x "$work/bin/ld.lld"
    probe
  fi
fi
ld.lld --version
