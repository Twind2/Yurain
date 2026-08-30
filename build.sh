#!/bin/zsh
set -euo pipefail

cd "${0:A:h}"
app_dir="dist/Yurain.app"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources" "$app_dir/Contents/Library/LaunchDaemons"
build_dir=".build-yurain"
mkdir -p "$build_dir/module-cache"
sign_identity="${YURAIN_CODESIGN_IDENTITY:--}"
helper_flags=()
if [[ "$sign_identity" == "-" ]]; then
  helper_flags=(-D YURAIN_ADHOC_BUILD)
  echo "Warning: building with an ad-hoc signature; XPC caller validation is disabled for local development."
fi

CLANG_MODULE_CACHE_PATH="$PWD/$build_dir/module-cache" swiftc \
  -swift-version 5 -parse-as-library -O -target arm64-apple-macosx13.0 \
  "${helper_flags[@]}" \
  Sources/PowerHelperProtocol.swift Helper/PowerHelper.swift \
  -framework Foundation -framework Security \
  -o "$app_dir/Contents/MacOS/com.twind.Yurain.PowerHelper"
cp Helper/com.twind.Yurain.PowerHelper.plist "$app_dir/Contents/Library/LaunchDaemons/"
codesign --force --sign "$sign_identity" --identifier com.twind.Yurain.PowerHelper \
  "$app_dir/Contents/MacOS/com.twind.Yurain.PowerHelper"

clang -fobjc-arc -fblocks -O2 -mmacosx-version-min=13.0 -I Sources \
  -c Sources/HardwareBridge.m -o "$build_dir/HardwareBridge.o"
CLANG_MODULE_CACHE_PATH="$PWD/$build_dir/module-cache" swiftc \
  -swift-version 5 -parse-as-library -O -target arm64-apple-macosx13.0 \
  -import-objc-header Sources/BridgingHeader.h \
  Sources/PowerHelperProtocol.swift Sources/PowerHelperClient.swift Sources/YurainApp.swift "$build_dir/HardwareBridge.o" \
  -framework AppKit -framework SwiftUI -framework Foundation -framework IOKit \
  -framework ServiceManagement -framework UserNotifications \
  -o "$app_dir/Contents/MacOS/Yurain"
cp App/Info.plist "$app_dir/Contents/Info.plist"
if test -f Resources/AppIcon.icns; then cp Resources/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"; fi
codesign --force --sign "$sign_identity" "$app_dir"

echo "Built: ${PWD}/$app_dir"
