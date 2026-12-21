#!/usr/bin/env bash
# Package an existing unsigned Release; never invoke xcodebuild or signing tools.
set -eu
scripts_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
exec python3 "$scripts_dir/package_release.py" "$@"
