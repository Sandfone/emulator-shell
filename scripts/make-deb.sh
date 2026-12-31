#!/bin/bash
# Builds the installer for Ubuntu, on Ubuntu: dist/EmulatorShell-<version>-<arch>.deb. Swift's libraries are linked
# into the program, so the computer it is installed on needs no Swift; GTK and GStreamer come from the system, and apt
# brings them along. Needs: sudo apt install swiftlang libgtk-4-dev libadwaita-1-dev dpkg-dev
# scripts/linux/icons are scripts/make-icon.swift's picture, drawn on a Mac, with less margin.
# Usage: scripts/make-deb.sh [version]   (by default 1.0.<number of commits>, as on macOS and Windows)
set -euo pipefail
umask 022

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
version=${1:-1.0.$(git rev-list --count HEAD)}
arch=$(dpkg --print-architecture)
id=com.emulatorshell.EmulatorShell
work="$root/.build/deb"
stage="$work/stage"
deb="$root/dist/EmulatorShell-$version-$arch.deb"

# Package.resolved has versions that need Swift 6.2; Ubuntu's Swift is older and has a list of its own.
resolved() {
    if [ -f "$work/Package.resolved" ]; then mv "$work/Package.resolved" Package.resolved; else rm -f Package.resolved; fi
}
mkdir -p "$work" "$root/dist"
if swift --version 2>/dev/null | grep -qE 'Swift version 6\.[01]\b'; then
    if [ -f Package.resolved ]; then cp -p Package.resolved "$work/Package.resolved"; fi
    trap resolved EXIT
    cp scripts/linux/Package.resolved Package.resolved
fi

build=(-c release --product EmulatorShell --static-swift-stdlib)
swift build "${build[@]}"
binary="$(swift build "${build[@]}" --show-bin-path)/EmulatorShell"

rm -rf "$stage"
lib="$stage/usr/lib/emulator-shell"
install -d "$lib" "$stage/usr/bin" "$stage/DEBIAN"
install -m 755 "$binary" "$lib/EmulatorShell"
strip --strip-unneeded "$lib/EmulatorShell"
# The device side of mirroring, which the app looks for beside itself.
install -m 644 vendor/scrcpy/scrcpy-server "$lib/scrcpy-server"
# A script and not a link: the settings and this computer's identity are kept under the name the program is run by.
printf '#!/bin/sh\nexec /usr/lib/emulator-shell/EmulatorShell "$@"\n' > "$stage/usr/bin/emulator-shell"
chmod 755 "$stage/usr/bin/emulator-shell"
install -D -m 644 "scripts/linux/$id.desktop" "$stage/usr/share/applications/$id.desktop"
for icon in scripts/linux/icons/*.png; do
    size=$(basename "$icon" .png)
    install -D -m 644 "$icon" "$stage/usr/share/icons/hicolor/${size}x$size/apps/$id.png"
done
install -D -m 644 scripts/linux/copyright "$stage/usr/share/doc/emulator-shell/copyright"
# Opens nothing by itself: it gives the port a name for `sudo ufw allow EmulatorShell`.
install -D -m 644 scripts/linux/emulator-shell.ufw "$stage/etc/ufw/applications.d/emulator-shell"
echo /etc/ufw/applications.d/emulator-shell > "$stage/DEBIAN/conffiles"

# The libraries the program is linked with, and the packages they are in.
mkdir -p "$work/debian"
printf 'Source: emulator-shell\n\nPackage: emulator-shell\nArchitecture: any\n' > "$work/debian/control"
libraries=$(cd "$work" && dpkg-shlibdeps -O "stage/usr/lib/emulator-shell/EmulatorShell" | sed -n 's/^shlibs:Depends=//p')
cat > "$stage/DEBIAN/control" <<CONTROL
Package: emulator-shell
Version: $version
Architecture: $arch
Maintainer: Emulator Shell <noreply@example.com>
Section: devel
Priority: optional
Installed-Size: $(du -k -s --exclude=DEBIAN "$stage" | cut -f1)
Depends: $libraries, libgstreamer-plugins-base1.0-0, gstreamer1.0-plugins-base, gstreamer1.0-plugins-good, gstreamer1.0-plugins-bad, gstreamer1.0-libav, curl, unzip
Recommends: avahi-daemon, gstreamer1.0-plugins-ugly
Description: Android emulators and phones, on this and other computers
 Runs the Android SDK's emulators in windows of their own, and those of other
 computers with Emulator Shell on the network: finds them, pairs with them,
 creates, starts and stops their emulators, and connects adb to them. Shows
 and controls Android phones over USB and Wi-Fi.
 .
 The Android SDK is not included; it is looked for in ANDROID_HOME and
 ~/Android/Sdk, and can be installed from the app.
CONTROL
rm -f "$deb"
dpkg-deb --root-owner-group --build "$stage" "$deb" > /dev/null
echo "Built $deb ($(du -h "$deb" | cut -f1))"
