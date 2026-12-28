#!/usr/bin/env bash
# Runs tests built on one Mac on another, older one.
#
#   script/portable_tests.sh pack <archive>            after `swift build --build-tests`
#   script/portable_tests.sh run <archive> [options]   options as for `swift test`
#
# The older Mac cannot build them: its newest Xcode is older than the one ASTRA
# is built with. It also has an older test library, so the archive carries the
# library and the launcher of the Xcode that built the tests. Both Macs need
# the checkout at the same path: tests find their files by it.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  echo "usage: $0 pack <archive> | run <archive> [swift test options]" >&2
  exit 64
}

(($# >= 2)) || usage
action="$1"
archive="$2"
shift 2
KIT=".build/portable-tests"

case "$action" in
pack)
  products="$(swift build --show-bin-path)"
  products="${products#"$ROOT_DIR"/}"
  developer="$(xcode-select -p)"
  platform="$developer/Platforms/MacOSX.platform/Developer"
  rm -rf "$KIT"
  mkdir -p "$KIT/Frameworks" "$KIT/lib"
  cp -R "$platform"/Library/Frameworks/*.framework "$KIT/Frameworks/"
  cp -R "$platform"/Library/PrivateFrameworks/XCTest*.framework "$KIT/Frameworks/"
  cp "$platform"/usr/lib/*.dylib "$KIT/lib/"
  cp "$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper" "$KIT/"
  printf '%s\n' "$products" > "$KIT/products"
  # What runs or is read at run time; not what only the compiler reads.
  contents=("$KIT")
  [[ -L .build/debug ]] && contents+=(".build/debug")
  while IFS= read -r item; do
    contents+=("$item")
  done < <(find "$products" -mindepth 1 -maxdepth 1 \
    \( -name '*.xctest' -o -name '*.bundle' -o -name '*.framework' -o -name '*.dylib' -o -type f -perm -u+x ! -name '*.*' \))
  tar -czf "$archive" "${contents[@]}"
  ;;
run)
  tar -xzf "$archive"
  products="$ROOT_DIR/$(cat "$KIT/products")"
  status=0
  found=0
  for bundle in "$products"/*.xctest; do
    [[ -d "$bundle" ]] || continue
    found=1
    binary="$bundle/Contents/MacOS/$(basename "$bundle" .xctest)"
    # The variables are set by `env`, inside the harness: macOS removes them
    # when it starts a system program such as the harness's own Python.
    result=0
    python3 script/permission_repair_test_harness.py /usr/bin/env \
      DYLD_FRAMEWORK_PATH="$ROOT_DIR/$KIT/Frameworks" DYLD_LIBRARY_PATH="$ROOT_DIR/$KIT/lib" \
      "$ROOT_DIR/$KIT/swiftpm-testing-helper" --test-bundle-path "$binary" "$@" "$binary" \
      --testing-library swift-testing || result=$?
    # 69: no test of this bundle matches the options.
    ((result == 0 || result == 69)) || status=1
  done
  ((found)) || { echo "The archive holds no test bundle." >&2; exit 1; }
  exit "$status"
  ;;
*) usage ;;
esac
