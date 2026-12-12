#!/usr/bin/env bash
# Quality gates: shellcheck over all shell files, then the tests.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v shellcheck >/dev/null || { echo "✘ check.sh: shellcheck missing (sudo apt install shellcheck)" >&2; exit 2; }
mapfile -t files < <(git ls-files '*.sh')
shellcheck -S warning "${files[@]}"
echo "✔ PASS  shell  ${#files[@]} file(s)"
tests/run-tests.sh
echo "✔ PASS  tests"
