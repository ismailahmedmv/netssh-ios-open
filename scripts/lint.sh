#!/bin/bash
# SwiftLint on the app and test code, with the rules in .swiftlint.yml.
#   scripts/lint.sh          errors fail, warnings are listed
#   scripts/lint.sh --quiet  print only the summary line and any errors
# Safe to run anywhere: it only reads files. It needs no Xcode or simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
SWIFTLINT=$(scripts/tools.sh swiftlint)
OUT=$("$SWIFTLINT" lint --quiet 2>&1 | grep -v "SourceKit access is prohibited" || true)
ERRORS=$(printf '%s\n' "$OUT" | grep -c ': error: ' || true)
WARNINGS=$(printf '%s\n' "$OUT" | grep -c ': warning: ' || true)
if [ "${1:-}" = --quiet ]; then printf '%s\n' "$OUT" | grep ': error: ' || true; else [ -z "$OUT" ] || printf '%s\n' "$OUT"; fi
echo "== SwiftLint: $ERRORS errors, $WARNINGS warnings"
[ "$ERRORS" = 0 ]
