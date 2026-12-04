#!/bin/zsh
# Builds facefit_render (render/main.swift with the app's 3D face sources) into $1 (an .app folder,
# so RealityKit finds a bundle). Prints the binary's path.
set -e
R="${0:A:h:h:h}"
APP="${1:?usage: build_render.sh <dir>}/FacefitRender.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
/usr/libexec/PlistBuddy -c "Clear dict" -c "Add :CFBundleIdentifier string local.aiface.facefitrender" \
  -c "Add :CFBundleExecutable string facefit_render" -c "Add :CFBundlePackageType string APPL" "$APP/Contents/Info.plist" >/dev/null 2>&1 \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string local.aiface.facefitrender" \
       -c "Add :CFBundleExecutable string facefit_render" -c "Add :CFBundlePackageType string APPL" "$APP/Contents/Info.plist" >/dev/null
BIN="$APP/Contents/MacOS/facefit_render"
SRC=("$R"/app/macos/{Face,Face3DLife,Face3DRender,Face3DCharacter,Face3DVRM}.swift "$R/tools/facefit/render/main.swift")
if [[ ! -x "$BIN" ]] || [[ -n "$(find "${SRC[@]}" -newer "$BIN" 2>/dev/null)" ]]; then
  xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos15.0" -framework Cocoa -framework Metal -framework RealityKit \
    -o "$BIN" "${SRC[@]}" >&2
fi
echo "$BIN"
