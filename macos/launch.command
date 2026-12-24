#!/bin/zsh
set -eu
cd "${0:A:h}"
if [[ -f Info.plist ]]; then
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
    app="ShmupMAME ${version}.app"
    [[ -d "$app" ]] || app="../build/macos/$app"
else
    apps=(ShmupMAME*.app(N/))
    if (( ${#apps} != 1 )); then
        echo "Place launch.command next to one ShmupMAME app." >&2
        exit 1
    fi
    app="$apps[1]"
fi
exec "$app/Contents/MacOS/ShmupMAME" "$@"
