#!/usr/bin/env bash
# Build only iSH's host-side archive converter. The full emulator is built
# separately for the iPhone: there are no arm64 guest gadgets for Intel Macs.
set -euo pipefail
cd "$(dirname "$0")/../deps/ish"
work="${RUNNER_TEMP:?}/openminis-tools"
mkdir -p "$work" build-native/tools
archive=libarchive-3.8.11
curl -fsSL --retry 3 --max-time 120 "https://www.libarchive.org/downloads/$archive.tar.xz" -o "$work/$archive.tar.xz"
echo "a3dc0872b1b39da34dc18ef1b944f0f11ffd37425d70ae04be679279f1cf43d2  $work/$archive.tar.xz" | shasum -a 256 -c -
tar -xJf "$work/$archive.tar.xz" -C "$work"
cmake -G Ninja -S "$work/$archive" -B "$work/host" \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DENABLE_TEST=OFF \
  -DENABLE_TAR=OFF -DENABLE_CAT=OFF -DENABLE_CPIO=OFF -DENABLE_UNZIP=OFF \
  -DENABLE_OPENSSL=OFF -DENABLE_LIBB2=OFF -DENABLE_ZLIB=ON -DENABLE_WERROR=OFF
cmake --build "$work/host" --target archive
lib="$work/host/libarchive"
# Same C sources and guest ABI as iSH's tools/meson.build; fakefs files
# use the ARM64 guest format. Do not include these host objects in the app.
cc=(xcrun --sdk macosx clang -std=gnu11 -O2 -I. -I"$work/$archive/libarchive"
    -DGUEST_ARM64=1 -DENGINE_ASBESTOS=1 -DLOG_HANDLER_DPRINTF=1)
for unit in fake-db fake-migrate fake-rebuild; do
  "${cc[@]}" -c "fs/$unit.c" -o "build-native/$unit.o"
done
xcrun libtool -static -o build-native/libfakefs.a build-native/fake-*.o
"${cc[@]}" tools/fakefsify.c tools/fakefs.c util/fchdir.c build-native/libfakefs.a \
  "$lib/libarchive.dylib" -Wl,-rpath,"$lib" -lsqlite3 -o build-native/tools/fakefsify
# Exercise the actual converter, including dynamic loading and gzip support.
tar -czf "$work/sample.tar.gz" meson.build
build-native/tools/fakefsify "$work/sample.tar.gz" "$work/sample-fs"
test -s "$work/sample-fs/meta.db"
test -f "$work/sample-fs/data/meson.build"
