#!/bin/zsh
set -euo pipefail

cd "${0:A:h}"
version=$(plutil -extract CFBundleShortVersionString raw -o - App/Info.plist)
app_path="dist/Yurain.app"
release_dir="dist/releases"
mkdir -p "$release_dir"

identity="${YURAIN_CODESIGN_IDENTITY:-}"
notary_profile="${YURAIN_NOTARY_PROFILE:-}"

if [[ -n "$identity" || -n "$notary_profile" ]]; then
  # Formal path: both a Developer ID identity and a configured notarytool
  # profile are required. build.sh signs the app and its privileged helper
  # with the same identity before we submit the archive.
  : "${YURAIN_CODESIGN_IDENTITY:?Set YURAIN_CODESIGN_IDENTITY to a Developer ID Application identity}"
  : "${YURAIN_NOTARY_PROFILE:?Set YURAIN_NOTARY_PROFILE to an xcrun notarytool keychain profile}"

  ./build.sh
  upload_archive="$release_dir/Yurain-$version-upload.zip"
  final_archive="$release_dir/Yurain-$version.zip"
  rm -f "$upload_archive" "$final_archive"

  ditto -c -k --keepParent "$app_path" "$upload_archive"
  xcrun notarytool submit "$upload_archive" \
    --keychain-profile "$YURAIN_NOTARY_PROFILE" \
    --wait

  # Staple the ticket to the app, then create the archive users will download.
  xcrun stapler staple "$app_path"
  xcrun stapler validate "$app_path"
  codesign --verify --deep --strict --verbose=2 "$app_path"
  ditto -c -k --keepParent "$app_path" "$final_archive"
  rm -f "$upload_archive"
  echo "Formal release archive: ${PWD}/$final_archive"
else
  # No Developer ID is available: create a usable, ad-hoc package instead of
  # stopping at the signing preflight. macOS may still require users to
  # right-click Open and approve the helper; this package is not notarized.
  echo "Warning: no Developer ID/notary credentials; creating an ad-hoc package for informed users only." >&2
  YURAIN_ALLOW_ADHOC_BUILD=1 \
  YURAIN_ALLOW_INSECURE_ADHOC_HELPER=1 \
  ./build.sh

  final_archive="$release_dir/Yurain-$version-adhoc.zip"
  rm -f "$final_archive"
  ditto -c -k --keepParent "$app_path" "$final_archive"
  codesign --verify --deep --strict --verbose=2 "$app_path"
  echo "Ad-hoc package (not notarized): ${PWD}/$final_archive"
fi
