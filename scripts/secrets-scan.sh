#!/bin/bash
# gitleaks: stop keys, passwords and tokens from getting into the code. Rules: .gitleaks.toml.
#   scripts/secrets-scan.sh           scan the files as they are now (working tree)
#   scripts/secrets-scan.sh --staged  scan only what is staged (the pre-commit hook uses this)
#   scripts/secrets-scan.sh --history scan every commit on every branch (do this before each release)
#   scripts/secrets-scan.sh --ci      scan this branch's commits and its files, and print only how many were found (GitHub)
# It never prints the secret itself (--redact). If it finds one: don't commit it. If it was already pushed,
# rotate (replace) the secret first; deleting it from git doesn't help once it's on GitHub.
set -euo pipefail
cd "$(dirname "$0")/.."
GITLEAKS=$(scripts/tools.sh gitleaks)
# Only .gitleaks.toml can let something through: not a "gitleaks:allow" comment in the code, and not a .gitleaksignore file.
[ ! -e .gitleaksignore ] || { echo "FAILED: remove .gitleaksignore. Exceptions belong in .gitleaks.toml." >&2; exit 1; }
ARGS=(--config .gitleaks.toml --redact --no-banner --exit-code 1 --ignore-gitleaks-allow)
[ "${1:-}" = --ci ] || ARGS+=(--verbose)
case "${1:-}" in
  --staged)  "$GITLEAKS" git --staged "${ARGS[@]}" . ;;
  --history) "$GITLEAKS" git --log-opts="--all" "${ARGS[@]}" . ;;
  --ci)      "$GITLEAKS" git --log-opts="HEAD" "${ARGS[@]}" . && "$GITLEAKS" dir "${ARGS[@]}" --max-target-megabytes 5 . ;;
  *)         "$GITLEAKS" dir "${ARGS[@]}" --max-target-megabytes 5 . ;;
esac && echo "== gitleaks: no secrets found"
