#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
configuration="${1:-release}"
identity_file="$PWD/build/signing-identity.txt"
if [[ -n "${DESKTOPHUB_SIGN_IDENTITY:-}" ]]; then
  signing_identity="$DESKTOPHUB_SIGN_IDENTITY"
elif [[ -f "$identity_file" ]]; then
  signing_identity="$(cat "$identity_file")"
else
  signing_identity="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:.*\)"/\1/p' | head -n 1)"
fi
if [[ -z "$signing_identity" ]]; then
  print -u2 'No development signing identity. Set DESKTOPHUB_SIGN_IDENTITY explicitly ("-" uses ad-hoc signing and may invalidate saved permissions after rebuilds).'
  exit 1
fi
# Some environments cannot use sandbox-exec (CI containers, restricted shells),
# which breaks both SwiftPM's manifest sandbox and the macro plugin server the
# SwiftUI property wrappers need. Set DESKTOPHUB_NO_SANDBOX=1 there; the default
# build keeps both sandboxes on.
spm_flags=()
cc_flags=()
if [[ "${DESKTOPHUB_NO_SANDBOX:-}" == "1" ]]; then
  spm_flags=(--disable-sandbox -Xswiftc -disable-sandbox)
  cc_flags=(-disable-sandbox)
fi
if [[ -n "${WISP_SCRATCH_PATH:-}" ]]; then
  spm_flags+=(--scratch-path "$WISP_SCRATCH_PATH")
fi

swift build -c "$configuration" ${spm_flags[@]}
binary_dir="$(swift build -c "$configuration" ${spm_flags[@]} --show-bin-path)"
app_path="${WISP_APP_OUTPUT:-$PWD/build/Wisp.app}"
if pgrep -f "^${app_path}/Contents/MacOS/DesktopHub$" >/dev/null; then
  print -u2 'Wisp 仍在运行。请先退出，再重新构建，以免运行中的签名身份与磁盘程序不一致。'
  exit 1
fi

# Locate Sparkle.framework from SwiftPM build output or binary artifact cache.
sparkle_framework=""
for candidate in \
  "$binary_dir/Sparkle.framework" \
  "${WISP_SCRATCH_PATH:-$PWD/.build}/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" \
  "$PWD/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"; do
  if [[ -d "$candidate" ]]; then
    sparkle_framework="$candidate"
    break
  fi
done
if [[ -z "$sparkle_framework" ]]; then
  print -u2 'Error: Sparkle.framework not found in build artifacts. Run `swift package resolve` first.'
  exit 1
fi

extension_path="$app_path/Contents/PlugIns/DesktopHubFinder.appex"
frameworks_dir="$app_path/Contents/Frameworks"
embedded_sparkle="$frameworks_dir/Sparkle.framework"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources" "$frameworks_dir" "$extension_path/Contents/MacOS"
cp "$binary_dir/DesktopHub" "$app_path/Contents/MacOS/DesktopHub"
cp Resources/Info.plist "$app_path/Contents/Info.plist"

# Optional packaging-time Info.plist overrides (for release automation or isolated update tests).
plist_path="$app_path/Contents/Info.plist"
if [[ -n "${WISP_SHORT_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${WISP_SHORT_VERSION}" "$plist_path"
fi
if [[ -n "${WISP_BUILD_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${WISP_BUILD_VERSION}" "$plist_path"
fi
if [[ -n "${WISP_FEED_URL:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL ${WISP_FEED_URL}" "$plist_path"
fi
if [[ -n "${WISP_PUBLIC_ED_KEY:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey ${WISP_PUBLIC_ED_KEY}" "$plist_path"
fi
if [[ -n "${WISP_UPDATE_CHANNEL_PUBLISHED:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :WispUpdateChannelPublished ${WISP_UPDATE_CHANNEL_PUBLISHED}" "$plist_path"
fi
if [[ -n "${WISP_MANUAL_DOWNLOAD_URL:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :WispManualDownloadURL ${WISP_MANUAL_DOWNLOAD_URL}" "$plist_path"
fi
if [[ "${WISP_ALLOW_LOOPBACK_HTTP_FOR_TESTING:-0}" == "1" ]]; then
  /usr/libexec/PlistBuddy -c "Add :WispAllowLoopbackHTTPForTesting bool true" "$plist_path" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :WispAllowLoopbackHTTPForTesting true" "$plist_path"
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "$plist_path" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$plist_path" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :NSAppTransportSecurity:NSAllowsLocalNetworking true" "$plist_path"
fi
if [[ -n "${WISP_ISOLATED_DATA_DIR:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :WispIsolatedDataDirectory string ${WISP_ISOLATED_DATA_DIR}" "$plist_path" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :WispIsolatedDataDirectory ${WISP_ISOLATED_DATA_DIR}" "$plist_path"
fi

cp -R Resources/en.lproj Resources/zh-Hans.lproj "$app_path/Contents/Resources/"
iconset_dir="${WISP_ICONSET_DIR:-$PWD/build/AppIcon.iconset}"
xcrun swift scripts/make-icon.swift "$iconset_dir"
cp "${iconset_dir:h}/WispTemplate.png" "${iconset_dir:h}/WispTemplate@2x.png" "$app_path/Contents/Resources/"
iconutil -c icns "$iconset_dir" -o "$app_path/Contents/Resources/AppIcon.icns"

# Embed Sparkle.framework preserving symlinks, XPCServices, Autoupdate, and Updater.app.
rm -rf "$embedded_sparkle"
ditto "$sparkle_framework" "$embedded_sparkle"
sparkle_license="${WISP_SCRATCH_PATH:-$PWD/.build}/artifacts/sparkle/Sparkle/LICENSE"
if [[ ! -f "$sparkle_license" ]]; then
  sparkle_license="${WISP_SCRATCH_PATH:-$PWD/.build}/checkouts/Sparkle/LICENSE"
fi
cp "$sparkle_license" "$app_path/Contents/Resources/Sparkle-LICENSE.txt"

# Ensure the main binary resolves @rpath/Sparkle.framework from Contents/Frameworks.
if ! otool -l "$app_path/Contents/MacOS/DesktopHub" | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "$app_path/Contents/MacOS/DesktopHub"
fi

# Verify Sparkle linkage & embedded bundle completeness before signing.
if ! otool -L "$app_path/Contents/MacOS/DesktopHub" | grep -q '@rpath/Sparkle.framework'; then
  print -u2 'Error: DesktopHub binary does not link @rpath/Sparkle.framework.'
  exit 1
fi
for required_component in \
  "$embedded_sparkle/Versions/B/Sparkle" \
  "$embedded_sparkle/Versions/B/Autoupdate" \
  "$embedded_sparkle/Versions/B/Updater.app" \
  "$embedded_sparkle/Versions/B/XPCServices/Installer.xpc" \
  "$embedded_sparkle/Versions/B/XPCServices/Downloader.xpc"; do
  if [[ ! -e "$required_component" ]]; then
    print -u2 "Error: Missing embedded Sparkle component: $required_component"
    exit 1
  fi
done

xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library ${cc_flags[@]} \
  -emit-executable -module-name DesktopHubFinder -framework Cocoa -framework FinderSync \
  -Xlinker -e -Xlinker _NSExtensionMain FinderExtension/FinderExtension.swift \
  Sources/HubCore/FinderFileRequest.swift Sources/HubCore/FileTemplates.swift \
  -o "$extension_path/Contents/MacOS/DesktopHubFinder"
mkdir -p "$extension_path/Contents/Resources"
cp -R FinderExtension/en.lproj FinderExtension/zh-Hans.lproj "$extension_path/Contents/Resources/"
cp FinderExtension/Info.plist "$extension_path/Contents/Info.plist"

# Sign Sparkle 2 components strictly inside-out before signing the app bundle.
sign_extra_flags=()
if [[ "${WISP_HARDENED_RUNTIME:-0}" == "1" ]]; then
  sign_extra_flags+=(--options runtime --timestamp)
fi
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} "$embedded_sparkle/Versions/B/XPCServices/Downloader.xpc"
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} "$embedded_sparkle/Versions/B/XPCServices/Installer.xpc"
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} "$embedded_sparkle/Versions/B/Autoupdate"
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} "$embedded_sparkle/Versions/B/Updater.app"
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} "$embedded_sparkle"
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} --entitlements FinderExtension/entitlements.plist "$extension_path"
codesign --force --sign "$signing_identity" ${sign_extra_flags[@]} "$app_path"
codesign --verify --deep --strict "$app_path"

if [[ -z "${WISP_APP_OUTPUT:-}" ]]; then
  printf '%s\n' "$signing_identity" > "$identity_file"
fi
printf '%s\n' "$app_path"
