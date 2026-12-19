#!/bin/sh
# Build and assemble a local macOS menu-bar app without installing or starting it.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != Darwin ]; then
    printf '%s\n' 'MCP Wrapper Menu can only be packaged on macOS.' >&2
    exit 1
fi
case "${1:-release}" in
    debug|release) configuration="${1:-release}" ;;
    *) printf '%s\n' 'Usage: sh scripts/package-menu.sh [debug|release]' >&2; exit 2 ;;
esac
scripts/swift.sh build -c "$configuration" >&2
bin="$(scripts/swift.sh build -c "$configuration" --show-bin-path)"
mkdir -p .build/menu-bundles
stage="$(mktemp -d "$PWD/.build/menu-bundles/$configuration.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/MCP Wrapper.app"
mkdir -p "$app/Contents/MacOS"
install -m 644 Support/MenuInfo.plist "$app/Contents/Info.plist"
install -m 755 "$bin/mcp-wrapper-menu" "$app/Contents/MacOS/mcp-wrapper-menu"
install -m 755 "$bin/mcp-http-wrapper" "$app/Contents/MacOS/mcp-http-wrapper"
/usr/bin/plutil -lint "$app/Contents/Info.plist" >&2
/usr/bin/codesign --force --sign - "$app/Contents/MacOS/mcp-http-wrapper"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
trap - EXIT
printf '%s\n' "$app"
