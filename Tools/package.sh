#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
version="$(plutil -extract CFBundleShortVersionString raw Tools/Info.plist)"
build="$(plutil -extract CFBundleVersion raw Tools/Info.plist)"
name="Mini Chat $version"
archive="Mini-Chat-$version-build-$build.zip"

swift build -c release --product MiniChat
bin_dir="$(swift build -c release --show-bin-path)"
staging="$(mktemp -d "${TMPDIR:-/tmp}/minichat-package.XXXXXX")"
trap '/bin/rm -rf -- "$staging"' EXIT

release="$staging/$name"
app="$release/$name.app"
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS" "$release/Source" "$root/dist"
install -m 755 "$bin_dir/MiniChat" "$app/Contents/MacOS/MiniChat"
install -m 644 Tools/Info.plist "$app/Contents/Info.plist"
ditto --norsrc "$bin_dir/swift-nio_NIOPosix.bundle" "$resources/swift-nio_NIOPosix.bundle"

swift Tools/BuildIcon.swift "$staging/icon.png"
iconset="$staging/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    large=$((size * 2))
    sips -z "$size" "$size" "$staging/icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$large" "$large" "$staging/icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$resources/AppIcon.icns"

ditto --norsrc Sources "$release/Source/Sources"
ditto --norsrc Tools "$release/Source/Tools"
ditto --norsrc ThirdParty "$release/ThirdParty"
ditto --norsrc ThirdParty "$release/Source/ThirdParty"
install -m 644 .gitignore "$release/Source/.gitignore"
install -m 644 Package.swift "$release/Source/Package.swift"
install -m 644 Package.resolved "$release/Source/Package.resolved"
install -m 644 README.md "$release/README.md"
install -m 644 README.md "$release/Source/README.md"

for component in App MiniChatPhone.xcodeproj Sources Tests ThirdParty; do
    if [[ -d "iOS/$component" ]]; then
        mkdir -p "$release/Source/iOS/$component"
        rsync -r --exclude='.DS_Store' --exclude='xcuserdata' --exclude='*.xcuserstate' \
            "iOS/$component/" "$release/Source/iOS/$component/"
    fi
done
for file in Package.swift Package.resolved Phone.xcconfig README.md; do
    if [[ -f "iOS/$file" ]]; then install -m 644 "iOS/$file" "$release/Source/iOS/$file"; fi
done

xattr -rc "$app"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --norsrc --keepParent "$release" "$staging/$archive"
unzip -tq "$staging/$archive"
install -m 644 "$staging/$archive" "$root/dist/$archive"
printf '%s\n' "$root/dist/$archive"
