#!/bin/zsh
set -euo pipefail

cd "${0:A:h}"
app_dir="dist/Yurain.app"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources" "$app_dir/Contents/Library/LaunchDaemons"
build_dir=".build-yurain"
mkdir -p "$build_dir/module-cache"
sign_identity="${YURAIN_CODESIGN_IDENTITY:-}"
allow_adhoc="${YURAIN_ALLOW_ADHOC_BUILD:-0}"
# Keep the pre-1.0.6 local/distribution behavior for ad-hoc packages. The
# helper is intentionally unauthenticated in this mode; formal builds below
# still use the Developer ID XPC requirement.
allow_insecure_adhoc_helper="${YURAIN_ALLOW_INSECURE_ADHOC_HELPER:-1}"
if [[ -z "$sign_identity" ]]; then
  if [[ "$allow_adhoc" != "1" ]]; then
    echo "Error: set YURAIN_CODESIGN_IDENTITY for a signed build, or explicitly set YURAIN_ALLOW_ADHOC_BUILD=1 for local development." >&2
    exit 2
  fi
  sign_identity="-"
fi
if [[ "$sign_identity" == "-" && "$allow_adhoc" != "1" ]]; then
  echo "Error: ad-hoc signing is disabled by default; set YURAIN_ALLOW_ADHOC_BUILD=1 only for local development." >&2
  exit 2
fi
if [[ "$sign_identity" != "-" ]]; then
  if ! security find-identity -v -p codesigning | grep -Fq "$sign_identity"; then
    echo "Error: codesigning identity not found: $sign_identity" >&2
    echo "Available identities:" >&2
    security find-identity -v -p codesigning >&2 || true
    exit 2
  fi
fi
helper_flags=()
if [[ "$sign_identity" == "-" ]]; then
  if [[ "$allow_insecure_adhoc_helper" == "1" ]]; then
    helper_flags=(-D YURAIN_INSECURE_ADHOC_BUILD)
    echo "Warning: ad-hoc build enables an unauthenticated power helper. It may be shared only with informed users; never treat it as a trusted release."
  else
    helper_flags=(-D YURAIN_ADHOC_BUILD)
    echo "Warning: building with an ad-hoc signature; the power helper is disabled. Do not distribute this build."
  fi
fi

codesign_args=(--force --sign "$sign_identity")
if [[ "$sign_identity" != "-" ]]; then
  # Harden and timestamp both the privileged helper and the app for
  # Developer ID distribution. The same identity signs both binaries so the
  # helper's XPC designated-requirement check accepts the app on another Mac.
  codesign_args=(--force --options runtime --timestamp --sign "$sign_identity")
fi

CLANG_MODULE_CACHE_PATH="$PWD/$build_dir/module-cache" swiftc \
  -swift-version 5 -parse-as-library -O -target arm64-apple-macosx13.0 \
  "${helper_flags[@]}" \
  Sources/PowerHelperProtocol.swift Helper/PowerHelper.swift \
  -framework Foundation -framework Security \
  -o "$app_dir/Contents/MacOS/com.twind.Yurain.PowerHelper"
cp Helper/com.twind.Yurain.PowerHelper.plist "$app_dir/Contents/Library/LaunchDaemons/"
codesign "${codesign_args[@]}" --identifier com.twind.Yurain.PowerHelper \
  "$app_dir/Contents/MacOS/com.twind.Yurain.PowerHelper"

clang -fobjc-arc -fblocks -O2 -mmacosx-version-min=13.0 -I Sources \
  -c Sources/HardwareBridge.m -o "$build_dir/HardwareBridge.o"
CLANG_MODULE_CACHE_PATH="$PWD/$build_dir/module-cache" swiftc \
  -swift-version 5 -parse-as-library -O -target arm64-apple-macosx13.0 \
  "${helper_flags[@]}" \
  -import-objc-header Sources/BridgingHeader.h \
  Sources/PowerHelperProtocol.swift Sources/PowerHelperClient.swift Sources/UpdateChecker.swift Sources/YurainApp.swift "$build_dir/HardwareBridge.o" \
  -framework AppKit -framework SwiftUI -framework Foundation -framework IOKit \
  -framework ServiceManagement -framework UserNotifications \
  -o "$app_dir/Contents/MacOS/Yurain"
cp App/Info.plist "$app_dir/Contents/Info.plist"
if test -f Resources/AppIcon.icns; then cp Resources/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"; fi
codesign "${codesign_args[@]}" "$app_dir"
codesign --verify --deep --strict --verbose=2 "$app_dir"

if [[ "$sign_identity" != "-" ]]; then
  app_team=$(codesign -dv --verbose=4 "$app_dir" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')
  helper_team=$(codesign -dv --verbose=4 "$app_dir/Contents/MacOS/com.twind.Yurain.PowerHelper" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')
  if [[ -z "$app_team" || "$app_team" == "not set" || "$app_team" != "$helper_team" ]]; then
    echo "Error: app and power helper are not signed by the same Team ID." >&2
    exit 2
  fi
fi

echo "Built: ${PWD}/$app_dir"
