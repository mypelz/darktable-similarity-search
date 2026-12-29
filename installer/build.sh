#!/bin/sh
# Builds dist/darktable-similarity-search-VERSION.pkg
# Usage: installer/build.sh VERSION
# Signs if the keychain holds "Developer ID Application" and "Developer ID Installer" certificates.
# Notarizes if NOTARY_PROFILE names a profile stored with: xcrun notarytool store-credentials
set -e
cd "$(dirname "$0")/.."
VERSION=${1:?version missing, for example 0.1.0}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
identity() { security find-identity -v | sed -n "s/.*\"\($1: .*\)\"/\1/p" | head -1; }
APP=$(identity "Developer ID Application"); INST=$(identity "Developer ID Installer")

mkdir -p "$T/root" "$T/resources" dist
for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos14.0 similarity_search.swift -o "$T/$arch"
done
lipo -create "$T/arm64" "$T/x86_64" -output "$T/root/similarity_search"
if [ -n "$APP" ]; then codesign --force --options runtime --timestamp --sign "$APP" "$T/root/similarity_search"
else codesign --force --sign - "$T/root/similarity_search"; fi
cp -X similarity_search.lua similarity_search.swift README.md LICENSE "$T/root/"
cp installer/resources/* LICENSE "$T/resources/"

pkgbuild --quiet --root "$T/root" --scripts installer/scripts --identifier io.github.darktable-similarity-search \
  --version "$VERSION" --install-location "/.config/darktable/lua/similarity-search" "$T/component.pkg"
PKG=dist/darktable-similarity-search-$VERSION.pkg
if [ -n "$INST" ]; then set -- --sign "$INST" --timestamp; else set --; fi
productbuild --quiet --distribution installer/distribution.xml --package-path "$T" --resources "$T/resources" "$@" "$PKG"

if [ -n "$APP" ] && [ -n "$INST" ] && [ -n "$NOTARY_PROFILE" ]; then
  xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$PKG"
else
  echo "NOT ready for download: signed app: ${APP:-no}, signed installer: ${INST:-no}, notarized: no"
fi
echo "$PKG"
