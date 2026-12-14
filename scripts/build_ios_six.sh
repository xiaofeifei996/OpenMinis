#!/usr/bin/env bash
# Run from a clean checkout on a Mac. Never uploads a build or uses an account.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -s) != Darwin ]] || ! command -v xcodebuild >/dev/null; then
    echo 'This iOS build requires macOS, full Xcode and an iOS SDK.' >&2
    exit 2
fi
if command -v brew >/dev/null; then
    export PATH="$(brew --prefix lld)/bin:$(brew --prefix llvm)/bin:$PATH"
fi
for tool in git xcodebuild swiftc python3 go meson ninja pkg-config ld.lld; do
    command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 2; }
done
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
swiftc --version
export PYTHONDONTWRITEBYTECODE=1
for suite in six_providers auto_compact_turns auto_compact_count_budget custom_compact_rounds; do
    python3 "scripts/test_${suite}.py" --require-swift
done
if [[ ${1:-} == --test-only ]]; then exit 0; fi
# A Git checkout uses its exact gitlink; an exported ZIP has no gitlinks.
ish=8a61cd5d3a6e226d6a56cfd556123b8658225f69
if [[ -e .git && "$(git ls-files --stage -- deps/ish | cut -f1 | cut -d' ' -f1)" == 160000 ]]; then
    git submodule update --init --recursive -- deps/ish
elif [[ ! -e deps/ish/.git ]]; then
    git clone --no-checkout https://github.com/OpenMinis/ish-arm64.git deps/ish
    git -C deps/ish checkout --detach "$ish"
    git -C deps/ish submodule update --init --recursive
fi
[[ $(git -C deps/ish rev-parse HEAD) == "$ish" ]] || { echo 'Unexpected iSH revision' >&2; exit 2; }
config=src/ios/Configs/ProviderCustomization.xcconfig
if [[ ! -e $config ]]; then cp "$config.example" "$config"; fi
rootfs=(deps/prepare_*_rootfs.sh)
[[ ${#rootfs[@]} == 1 && -f ${rootfs[0]} ]]
for step in deps/build_lame.sh deps/build_ffmpeg.sh deps/build_ish.sh "${rootfs[0]}" deps/build_rclone_ios.sh; do
    bash "$step"
done
mkdir -p build
xcodebuild -project src/ios/Minis.xcodeproj -scheme Minis -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$PWD/build/DerivedData" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
app="$PWD/build/DerivedData/Build/Products/Release-iphoneos/Minis.app"
info="$app/Info.plist"
[[ -s "$info" && -x "$app/Minis" ]]
/usr/bin/lipo "$app/Minis" -verify_arch arm64
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info") == 1.16 ]]
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info") == 25 ]]
# Only package the new build. Proper device signing is left to the owner.
work=$(mktemp -d "$PWD/build/package.XXXXXXXX")
mkdir -p "$work/Payload"
ditto "$app" "$work/Payload/Minis.app"
file=OpenMinis-1.16-25-six-unsigned.ipa
(cd "$work" && /usr/bin/zip -qry "$file" Payload && /usr/bin/unzip -tq "$file")
mv "$work/$file" "build/$file"
(cd build && shasum -a 256 "$file" | tee "$file.sha256")
echo "Unsigned IPA: $PWD/build/$file"
