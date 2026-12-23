#!/bin/sh
# Run a program that uses the std `ui` module on iOS's own toolkit, UIKit, on
# a Mac, with its screen worked by a script, and take pictures of it.
#   sh dev/ui/ios.sh LIMEN PROGRAM.lmn "STEPS" [ARGS...]
# It is a Mac Catalyst program: UIKit's code as on an iPhone, for which the
# command line tools are enough. The steps are drive_ios.m's; pictures go to
# $UI_SHOT-0.png and on (_build/ui-ios/shot-0.png), of a phone's screen, or
# of an iPad's with UI_WIDE=1. With "" for the steps it is yours to click.
# Nothing here runs on a phone or in a simulator.
set -e
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 3 ] || { sed -n 2,10p "$0" >&2; exit 2; }
[ "$(uname -s)" = Darwin ] || { echo "ios.sh: UIKit is only on a Mac" >&2; exit 1; }
limen=$1 program=$2 UI_SCRIPT=$3
shift 3
out=$here/../../_build/ui-ios
app=$out/Limen.app/Contents
mkdir -p "$app/MacOS"
: "${UI_SHOT:=$out/shot}"
export UI_SCRIPT UI_SHOT
sdk=$(xcrun --sdk macosx --show-sdk-path)
target="-target $(uname -m)-apple-ios17.0-macabi -isysroot $sdk -iframework $sdk/System/iOSSupport/System/Library/Frameworks"
"$limen" build --emit-c "$program" -o "$out/program" > /dev/null
clang $target -g -Wall -Wno-unused-function -fobjc-arc -c "$here/drive_ios.m" -o "$out/drive.o"
clang $target -O1 -fwrapv -ffp-contract=off -fexceptions -w -o "$app/MacOS/Limen" "$out/program.c" "$out/drive.o" -L"$sdk/System/iOSSupport/usr/lib" \
  -framework UIKit -framework Foundation -framework CoreFoundation -framework CoreGraphics -framework CoreText -framework UniformTypeIdentifiers -framework QuartzCore
cat > "$app/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>org.limen-lang.ui-ios</string>
  <key>CFBundleName</key><string>Limen</string>
  <key>CFBundleExecutable</key><string>Limen</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>UIDeviceFamily</key><array><integer>2</integer></array>
  <key>UIApplicationSceneManifest</key><dict>
    <key>UIApplicationSupportsMultipleScenes</key><false/>
    <key>UISceneConfigurations</key><dict/>
  </dict>
</dict></plist>
P
codesign -s - --force "$out/Limen.app" 2> /dev/null
# A program macOS has not seen before makes itself known as it starts, and
# the system may be asked for its screen before that is done: it then says
# "Client is not a UIKit application", and UIKit ends the program.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$out/Limen.app"
# iOS shuts every program in by itself, and there Limen's own sandbox stays out
exec "$app/MacOS/Limen" --no-sandbox --grant ui=window --grant ui=files --grant ui=clipboard "$@"
