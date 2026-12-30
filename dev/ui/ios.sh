#!/bin/sh
# Run a program that uses the std `ui` module on iOS's own toolkit, UIKit, on
# a Mac, with its screen worked by a script, and take pictures of it.
#   sh dev/ui/ios.sh LIMEN PROGRAM.lmn "STEPS" [ARGS...]
# It is a Mac Catalyst program: UIKit's code as on an iPhone, for which the
# command line tools are enough. The steps are drive_ios.m's; pictures go to
# $UI_SHOT-0.png and on (_build/ui-ios/shot-0.png), of a phone's screen, or
# of an iPad's with UI_WIDE=1. With "" for the steps it is yours to click.
# With UI_ON=simulator it is an app `limen build --target ios-simulator`
# makes, with the script's hand in it, in the simulator that is open (or the
# one UI_DEVICE names), which takes Xcode. Its files are in the app's own
# directory: `xcrun simctl get_app_container booted org.limen-lang.app.Limen
# data` says where, with the id of its limen.toml for one that has it there.
set -e
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 3 ] || { sed -n 2,14p "$0" >&2; exit 2; }
[ "$(uname -s)" = Darwin ] || { echo "ios.sh: UIKit is only on a Mac" >&2; exit 1; }
limen=$1 program=$2 UI_SCRIPT=$3
shift 3
out=$here/../../_build/ui-ios
: "${UI_SHOT:=$out/shot}"
export UI_SCRIPT UI_SHOT
if [ "$UI_ON" = simulator ]; then
  out=$out-simulator device=${UI_DEVICE:-booted}
  mkdir -p "$out"
  "$limen" build --target ios-simulator "$program" -o "$out/Limen.app" --grant ui=window --grant ui=files --grant ui=clipboard "$@" > /dev/null
  # what the program's limen.toml calls it
  id=$(plutil -extract CFBundleIdentifier raw "$out/Limen.app/Info.plist")
  exe=$(plutil -extract CFBundleExecutable raw "$out/Limen.app/Info.plist")
  "$limen" build --target ios-simulator --emit-c "$program" -o "$out/program" > /dev/null
  cc="xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator"
  $cc -g -Wall -Wno-unused-function -fobjc-arc -c "$here/drive_ios.m" -o "$out/drive.o"
  $cc -O1 -fwrapv -ffp-contract=off -fexceptions -w -o "$out/Limen.app/$exe" "$out/program.c" "$out/drive.o" \
    -framework UIKit -framework Foundation -framework CoreFoundation -framework CoreGraphics -framework CoreText -framework UniformTypeIdentifiers -framework AudioToolbox -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework QuartzCore -framework ImageIO
  codesign -s - --force "$out/Limen.app" 2> /dev/null
  xcrun simctl install "$device" "$out/Limen.app"
  # simctl hands on what is named so
  for v in UI_SCRIPT UI_SHOT UI_PICK UI_WIDE; do
    eval "[ -z \"\${$v+x}\" ] || export SIMCTL_CHILD_$v=\"\$$v\""
  done
  exec xcrun simctl launch --console --terminate-running-process "$device" "$id"
fi
app=$out/Limen.app/Contents
mkdir -p "$app/MacOS"
sdk=$(xcrun --sdk macosx --show-sdk-path)
target="-target $(uname -m)-apple-ios17.0-macabi -isysroot $sdk -iframework $sdk/System/iOSSupport/System/Library/Frameworks"
"$limen" build --emit-c "$program" -o "$out/program" > /dev/null
clang $target -g -Wall -Wno-unused-function -fobjc-arc -c "$here/drive_ios.m" -o "$out/drive.o"
clang $target -O1 -fwrapv -ffp-contract=off -fexceptions -w -o "$app/MacOS/Limen" "$out/program.c" "$out/drive.o" -L"$sdk/System/iOSSupport/usr/lib" \
  -framework UIKit -framework Foundation -framework CoreFoundation -framework CoreGraphics -framework CoreText -framework UniformTypeIdentifiers -framework AudioToolbox -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework QuartzCore -framework ImageIO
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
# (so that the Mac's own services know the app before it starts)
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$out/Limen.app"
said=$out/said
# iOS shuts every program in by itself, and there Limen's own sandbox stays out
run() {
  status=0
  "$app/MacOS/Limen" --no-sandbox --grant ui=window --grant ui=files --grant ui=clipboard "$@" 2> "$said" &
  # (it ends with this script, as when a test gives up on it)
  trap "kill $! 2> /dev/null; exit 1" HUP INT TERM ALRM
  wait $! || status=$?
}
# At the first start of an app from a new place macOS now and then takes the
# process for no app at all ("Client is not a UIKit application" in its log),
# gives it no screen, and UIKit ends it. No step of the script has run then,
# and the next start works: start it once more, for that failure alone.
run "$@"
if [ $status != 0 ] && grep -q _mainSceneIdentifier "$said"; then
  echo "ios.sh: macOS gave the app no screen at its first start; starting it again" >&2
  run "$@"
fi
cat "$said" >&2
exit $status
