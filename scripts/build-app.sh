#!/bin/zsh

set -euo pipefail

script_dir=${0:A:h}
package_dir=${script_dir:h}
build_dir="$package_dir/.build"
app_dir="$package_dir/dist/Better Meeting.app"
iconset_dir="$build_dir/BetterMeeting.iconset"
signing_identity=${BETTER_MEETING_SIGNING_IDENTITY:--}

if [[ -z ${DEVELOPER_DIR:-} && -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

export CLANG_MODULE_CACHE_PATH="$build_dir/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$build_dir/module-cache"

# Size flags go on the command line so they reach every package, including the large speech libraries.
swift build \
    --package-path "$package_dir" \
    --scratch-path "$build_dir" \
    --cache-path "$build_dir/cache" \
    --config-path "$build_dir/config" \
    --security-path "$build_dir/security" \
    -c release \
    -Xswiftc -Osize \
    --experimental-lto-mode=full \
    -Xswiftc -Xfrontend -Xswiftc -internalize-at-link \
    --product BetterMeeting

rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$package_dir/App/Info.plist" "$app_dir/Contents/Info.plist"
cp "$build_dir/release/BetterMeeting" "$app_dir/Contents/MacOS/BetterMeeting"
# Strip the bundled copy only (sign after); .build/release keeps the unstripped binary and its dSYM.
strip -x "$app_dir/Contents/MacOS/BetterMeeting"

sparkle_dir="$build_dir/artifacts/sparkle/Sparkle"
sparkle_framework="$app_dir/Contents/Frameworks/Sparkle.framework"
ditto "$sparkle_dir/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$sparkle_framework"
# shortcut: this app is not sandboxed; restore Sparkle's XPC services if sandboxing is added.
rm -rf "$sparkle_framework/Versions/B/XPCServices" "$sparkle_framework/XPCServices"
for binary in "$sparkle_framework/Versions/B/Sparkle" "$sparkle_framework/Versions/B/Autoupdate" \
    "$sparkle_framework/Versions/B/Updater.app/Contents/MacOS/Updater"; do
    lipo "$binary" -thin arm64 -output "$binary.arm64" && mv "$binary.arm64" "$binary"
done
for extra in Headers PrivateHeaders Modules; do
    rm -rf "$sparkle_framework/Versions/B/$extra" "$sparkle_framework/$extra"
done
for component in "$sparkle_framework/Versions/B/Autoupdate" "$sparkle_framework/Versions/B/Updater.app" "$sparkle_framework"; do
    codesign --force --options 0 --sign "$signing_identity" "$component"
done
cp "$sparkle_dir/LICENSE" "$app_dir/Contents/Resources/Sparkle-LICENSE.txt"

cp "$build_dir/checkouts/FluidAudio/LICENSE" "$app_dir/Contents/Resources/FluidAudio-LICENSE.txt"
for license in "$build_dir"/checkouts/FluidAudio/ThirdPartyLicenses/*.md; do
    cp "$license" "$app_dir/Contents/Resources/"
done

rm -rf "$iconset_dir"
mkdir -p "$iconset_dir"
for icon_size in 16 32 128 256 512; do
    sips -z "$icon_size" "$icon_size" "$package_dir/Assets/AppIconMaster.png" --out "$iconset_dir/icon_${icon_size}x${icon_size}.png" >/dev/null
    retina_size=$((icon_size * 2))
    sips -z "$retina_size" "$retina_size" "$package_dir/Assets/AppIconMaster.png" --out "$iconset_dir/icon_${icon_size}x${icon_size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset_dir" -o "$app_dir/Contents/Resources/BetterMeeting.icns"
# iconutil re-encodes PNGs, so recompress each PNG chunk inside the .icns losslessly (same pixels, ~0.5 MB less).
if command -v oxipng >/dev/null; then
    python3 - "$app_dir/Contents/Resources/BetterMeeting.icns" "$build_dir/icns-chunks" <<'PY'
import os, shutil, struct, subprocess, sys
icns, work = sys.argv[1], sys.argv[2]
shutil.rmtree(work, ignore_errors=True)
os.makedirs(work)
data = open(icns, "rb").read()
chunks, offset = [], 8
while offset < len(data):
    kind, length = struct.unpack(">4sI", data[offset:offset + 8])
    chunks.append([kind, data[offset + 8:offset + length]])
    offset += length
pngs = []
for index, chunk in enumerate(chunks):
    if chunk[1].startswith(b"\x89PNG"):
        path = os.path.join(work, f"{index}.png")
        open(path, "wb").write(chunk[1])
        pngs.append((index, path))
subprocess.run(["oxipng", "-q", "-o", "max", "--strip", "safe", *[p for _, p in pngs]], check=True)
for index, path in pngs:
    chunks[index][1] = open(path, "rb").read()
body = b"".join(struct.pack(">4sI", kind, len(payload) + 8) + payload for kind, payload in chunks)
open(icns, "wb").write(b"icns" + struct.pack(">I", len(body) + 8) + body)
shutil.rmtree(work)
PY
else
    echo "Warning: oxipng is not installed; the app icon is not recompressed (~0.5 MB larger)." >&2
fi

sips -z 18 18 "$package_dir/Assets/MenuBarIconTemplate.png" \
    --out "$app_dir/Contents/Resources/MenuBarIconTemplate.png" >/dev/null
sips -z 36 36 "$package_dir/Assets/MenuBarIconTemplate.png" \
    --out "$app_dir/Contents/Resources/MenuBarIconTemplate@2x.png" >/dev/null
cp "$package_dir/LICENSE" "$app_dir/Contents/Resources/LICENSE.txt"
cp "$package_dir/NOTICE" "$app_dir/Contents/Resources/NOTICE.txt"
cp "$package_dir/ThirdPartyNotices.md" "$app_dir/Contents/Resources/ThirdPartyNotices.md"
cp "$build_dir/checkouts/argmax-oss-swift/LICENSE" "$app_dir/Contents/Resources/Argmax-LICENSE.txt"
cp "$build_dir/checkouts/argmax-oss-swift/NOTICES" "$app_dir/Contents/Resources/Argmax-NOTICES.txt"

codesign --force --sign "$signing_identity" "$app_dir"

if [[ "$signing_identity" == "-" ]]; then
    echo "Warning: ad-hoc signing changes the app identity after every rebuild; Screen Recording access must then be granted again." >&2
fi

echo "$app_dir"
