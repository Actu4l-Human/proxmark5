#!/bin/bash
set -euo pipefail

if (( $# > 1 )); then
    printf 'Usage: bash %s [output-directory]\n' "$0" >&2
    exit 2
fi
package_dir=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
output_dir=${1:-"$package_dir/.build"}
mkdir -p -- "$output_dir"
output_dir=$(cd -- "$output_dir" && pwd -P)
app="$output_dir/PM5 Desktop.app"
if [[ -e "$app" || -L "$app" ]]; then
    printf 'Bundle already exists: %s. Choose another output directory.\n' "$app" >&2
    exit 1
fi

swift build --package-path "$package_dir" --configuration release --product PM5Desktop >&2
bin_dir=$(swift build --package-path "$package_dir" --configuration release --show-bin-path)
staging=$(mktemp -d "$output_dir/.PM5Desktop.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
mkdir -p "$staging/Contents/MacOS" "$staging/Contents/Resources"
install -m 755 "$bin_dir/PM5Desktop" "$staging/Contents/MacOS/PM5Desktop"
install -m 644 "$package_dir/scripts/Info.plist" "$staging/Contents/Info.plist"
install -m 644 "$package_dir/scripts/AppIcon.icns" "$staging/Contents/Resources/AppIcon.icns"
version_file="$package_dir/../PM5-Companion/version.json"
marketing=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["marketing"])' "$version_file")
build=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build"])' "$version_file")
/usr/bin/plutil -replace CFBundleShortVersionString -string "$marketing" "$staging/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$staging/Contents/Info.plist"
/usr/bin/ditto "$bin_dir/PM5Desktop_PM5DesktopCore.bundle" "$staging/Contents/Resources/PM5Desktop_PM5DesktopCore.bundle"
# The linker signs only the executable. Seal the whole bundle ad hoc, for use on this Mac.
/usr/bin/codesign --force --sign - "$staging"
/usr/bin/codesign --verify --deep --strict "$staging"
# Claim the final name exclusively; never replace a pre-existing bundle.
mkdir -- "$app"
if ! mv -- "$staging/Contents" "$app/Contents"; then
    rmdir -- "$app"
    exit 1
fi
printf '%s\n' "$app"
