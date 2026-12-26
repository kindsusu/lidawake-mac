#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/tests
for feature in Policy Usage Work Notice; do
  swiftc -swift-version 5 -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    "Sources/$feature.swift" "Tests/$feature"Tests.swift -o "build/tests/$feature"
  "build/tests/$feature"
done
