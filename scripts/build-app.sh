#!/bin/zsh
set -eu
cd "${0:A:h:h}"
swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
app="$PWD/dist/Folio.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/Folio.iconset
install -m 755 "$bin_dir/Folio" "$app/Contents/MacOS/Folio"
cp scripts/Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
xcrun swift scripts/Icon.swift .build/Folio.iconset
iconutil -c icns .build/Folio.iconset -o "$app/Contents/Resources/Folio.icns"
strip -S -x "$app/Contents/MacOS/Folio"
codesign --force --sign - --identifier app.folio.browser "$app"
codesign --verify --strict "$app"
echo "$app"
