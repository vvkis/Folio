#!/bin/zsh
set -eu
cd "${0:A:h:h}"
if (( $# == 0 )); then
    ./scripts/build-app.sh
    app="$PWD/dist/Folio.app"
else
    app="${1:A}"
fi
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/Folio" | tr ' ' '-')
name="Folio-$version-macOS-$arch.dmg"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/volume"
ditto --norsrc --noextattr --noacl "$app" "$work/volume/Folio.app"
ln -s /Applications "$work/volume/Applications"
cp -X LICENSE "$work/volume/LICENSE.txt"
codesign --verify --deep --strict "$work/volume/Folio.app"
hdiutil create -volname Folio -fs HFS+ -format UDZO -srcfolder "$work/volume" "$work/$name"
hdiutil verify "$work/$name"
mkdir -p "dist/v$version"
cd "dist/v$version"
mv "$work/$name" .
shasum -a 256 "$name" > "$name.sha256"
cat "$name.sha256"
