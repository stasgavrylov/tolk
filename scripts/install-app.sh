#!/bin/bash
set -euo pipefail
source_app=${1:?source app required}
target=${2:?destination app required}
parent=$(dirname "$target")
stage=$(mktemp -d "$parent/.tolk-install.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

# Stage on the destination filesystem. A copy or signature failure leaves the current app alone.
ditto "$source_app" "$stage/Tolk.app"
codesign --verify --deep --strict "$stage/Tolk.app"
swift "$(dirname "$0")/replace-app.swift" "$stage/Tolk.app" "$target"
