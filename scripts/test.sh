#!/bin/bash
# Compiles and runs the logic tests (simulated fan – Bluetooth is never touched).
set -euo pipefail
cd "$(dirname "$0")/.."
OBJ="build/test"
mkdir -p "$OBJ"
EXTRA_FLAGS=()
TOOLCHAIN_INCLUDE="$(dirname "$(dirname "$(xcrun --find swiftc)")")/include/swift"
if [[ -f "$TOOLCHAIN_INCLUDE/module.modulemap" && -f "$TOOLCHAIN_INCLUDE/bridging.modulemap" ]] \
   && grep -q "SwiftBridging" "$TOOLCHAIN_INCLUDE/module.modulemap"; then
    : > "$OBJ/empty.modulemap"
    cat > "$OBJ/vfs.yaml" <<YAML
{"version":0,"case-sensitive":"false","roots":[{"name":"$TOOLCHAIN_INCLUDE","type":"directory","contents":[{"name":"module.modulemap","type":"file","external-contents":"$PWD/$OBJ/empty.modulemap"}]}]}
YAML
    EXTRA_FLAGS+=(-vfsoverlay "$OBJ/vfs.yaml")
fi
xcrun swiftc -swift-version 5 ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} -module-name CF1ProfilesTests \
    Sources/CF1Profiles/FanProtocol.swift Sources/CF1Profiles/FanSession.swift Sources/CF1Profiles/Profiles.swift \
    Sources/CF1Profiles/SwitchController.swift Sources/CF1Profiles/StrapWatcher.swift Sources/CF1Profiles/Localization.swift Tests/main.swift -o "$OBJ/tests"
"$OBJ/tests"
