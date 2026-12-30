#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p .build
scratch="$(mktemp -d "$PWD/.build/receipt.XXXXXX")"
test "$(/usr/bin/python3 -IBS Components/hook_template.py </dev/null)" = "{}"
echo "PASS unbound hook template is inactive"
cd Components/Verifier
/usr/bin/plutil -lint Info.plist
for group in Proof Poll; do
  xcrun swiftc -swift-version 5 -warnings-as-errors Database.swift Poll.swift "$group"Tests.swift -o "$scratch/$group"
  "$scratch/$group" "$scratch/test.db"
done
xcrun swiftc -swift-version 5 -warnings-as-errors -typecheck Database.swift Poll.swift main.swift
echo "PASS verifier typecheck without Messages access"

