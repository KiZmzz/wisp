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
swift build -c "$configuration" ${spm_flags[@]}
binary_dir="$(swift build -c "$configuration" ${spm_flags[@]} --show-bin-path)"
app_path="$PWD/build/Wisp.app"
if pgrep -f "^${app_path}/Contents/MacOS/DesktopHub$" >/dev/null; then
  print -u2 'Wisp 仍在运行。请先退出，再重新构建，以免运行中的签名身份与磁盘程序不一致。'
  exit 1
fi
extension_path="$app_path/Contents/PlugIns/DesktopHubFinder.appex"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources" "$extension_path/Contents/MacOS"
cp "$binary_dir/DesktopHub" "$app_path/Contents/MacOS/DesktopHub"
cp Resources/Info.plist "$app_path/Contents/Info.plist"
cp -R Resources/en.lproj Resources/zh-Hans.lproj "$app_path/Contents/Resources/"
xcrun swift scripts/make-icon.swift "$PWD/build/AppIcon.iconset"
cp build/WispTemplate.png build/WispTemplate@2x.png "$app_path/Contents/Resources/"
iconutil -c icns "$PWD/build/AppIcon.iconset" -o "$app_path/Contents/Resources/AppIcon.icns"
xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library ${cc_flags[@]} \
  -emit-executable -module-name DesktopHubFinder -framework Cocoa -framework FinderSync \
  -Xlinker -e -Xlinker _NSExtensionMain FinderExtension/FinderExtension.swift \
  Sources/HubCore/FinderFileRequest.swift Sources/HubCore/FileTemplates.swift \
  -o "$extension_path/Contents/MacOS/DesktopHubFinder"
mkdir -p "$extension_path/Contents/Resources"
cp -R FinderExtension/en.lproj FinderExtension/zh-Hans.lproj "$extension_path/Contents/Resources/"
cp FinderExtension/Info.plist "$extension_path/Contents/Info.plist"
codesign --force --sign "$signing_identity" --entitlements FinderExtension/entitlements.plist "$extension_path"
codesign --force --sign "$signing_identity" "$app_path"
codesign --verify --deep --strict "$app_path"
printf '%s\n' "$signing_identity" > "$identity_file"
printf '%s\n' "$app_path"
