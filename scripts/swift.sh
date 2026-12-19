#!/bin/sh
# Keep SwiftPM's mutable state and compiler caches inside the repository.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/tmp .build/cache .build/config .build/security
export TMPDIR="$PWD/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
# Swift 6.4 defaults to Swift Build, whose external service may be unavailable in
# restricted runners. Native is also supported by the minimum Swift 6.1 toolchain.
command="${1:-build}"
if [ "$#" -gt 0 ]; then shift; fi
exec swift "$command" --build-system native --disable-sandbox \
    --cache-path "$PWD/.build/cache" --config-path "$PWD/.build/config" \
    --security-path "$PWD/.build/security" "$@"
