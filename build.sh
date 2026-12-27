#!/bin/bash
# Usage: ./build.sh          build dist/Earshot.app
#        ./build.sh test     run the unit tests
#        ./build.sh install  build, then copy the app to /Applications
# Calls swiftc directly, so it needs only the Command Line Tools (xcode-select --install), not Xcode.
set -euo pipefail
cd "$(dirname "$0")"
root=$PWD; out=$root/.build; mkdir -p "$out"
dev=$(xcode-select -p)
flags=(-swift-version 5 -target arm64-apple-macos26.0 -module-cache-path "$out/cache" -I "$out" -L "$out")

# Some Command Line Tools installs contain two copies of the SwiftBridging module map, which breaks every build
# ("redefinition of module 'SwiftBridging'"). Hide the stale copy from this build; nothing in /Library is changed.
inc=$dev/usr/include/swift
if [[ -f $inc/module.modulemap && -f $inc/bridging.modulemap ]]; then
  : > "$out/empty.modulemap"
  echo "{\"version\":0,\"case-sensitive\":\"false\",\"roots\":[{\"name\":\"$inc/module.modulemap\",\"type\":\"file\",\"external-contents\":\"$out/empty.modulemap\"}]}" > "$out/overlay.yaml"
  flags+=(-vfsoverlay "$out/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$out/overlay.yaml")
fi

core() { swiftc "${flags[@]}" "$@" -parse-as-library -static -emit-library -emit-module -module-name EarshotCore \
  -emit-module-path "$out/EarshotCore.swiftmodule" -o "$out/libEarshotCore.a" Sources/EarshotCore/*.swift; }

if [[ ${1:-} == test ]]; then
  fw=$dev/Library/Developer/Frameworks
  core -enable-testing
  echo 'import Testing
@main struct Runner { static func main() async { await Testing.__swiftPMEntryPoint() as Never } }' > "$out/runner.swift"
  swiftc "${flags[@]}" -parse-as-library -module-name EarshotCoreTests -F "$fw" -Xfrontend -disable-cross-import-overlays \
    -plugin-path "$dev/usr/lib/swift/host/plugins/testing" -Xlinker -rpath -Xlinker "$fw" \
    -Xlinker -rpath -Xlinker "$dev/Library/Developer/usr/lib" \
    Tests/EarshotCoreTests/*.swift "$out/runner.swift" -lEarshotCore -o "$out/tests"
  exec "$out/tests"
fi

opt=${EARSHOT_OPT:--O}
core "$opt"
app=$root/dist/Earshot.app
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc "${flags[@]}" "$opt" -module-name Earshot Sources/Earshot/*.swift -lEarshotCore -o "$app/Contents/MacOS/Earshot"
cp Support/Info.plist "$app/Contents/Info.plist"
[[ -f Support/AppIcon.icns ]] && cp Support/AppIcon.icns "$app/Contents/Resources/"
codesign --force --sign "${EARSHOT_SIGN_ID:--}" "$app"
echo "Built $app"

if [[ ${1:-} == install ]]; then
  rm -rf /Applications/Earshot.app
  cp -R "$app" /Applications/
  echo "Installed /Applications/Earshot.app"
fi
