#!/bin/sh
# Created by Sébastien DAGUIN
set -eu

project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -module-cache-path "$scratch/modules" \
    "$project_root/fullmoon/Domain/MacModelImport.swift" "$project_root/tests/MacModelImportTests.swift" \
    -o "$scratch/tests"
"$scratch/tests" "$@"
