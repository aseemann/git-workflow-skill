#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# Build/hooks/pre-commit, the hook .envrc enables through core.hooksPath, runs
# the pre-commit framework, and lets a commit through when that is missing.
# It used to run a stale copy of validate-skill.sh that failed every commit.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$HERE/../Build/hooks/pre-commit"
BASH_BIN="$(command -v bash)"
fail=0
SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

check() { # <description> <expected> <actual>
  local desc="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n       expected: %s\n       actual:   %s\n' "$desc" "$want" "$got"
    fail=1
  fi
}

# A stub pre-commit records its arguments and exits 3.
mkdir "$SCRATCH/stub"
printf '#!%s\nprintf "%%s\\n" "$*" >"%s/args"\nexit 3\n' "$BASH_BIN" "$SCRATCH" >"$SCRATCH/stub/pre-commit"
chmod +x "$SCRATCH/stub/pre-commit"
PATH="$SCRATCH/stub:$PATH" "$BASH_BIN" "$HOOK" >/dev/null 2>&1
check "the hook passes the exit status of pre-commit on" 3 "$?"
check "the hook runs 'pre-commit run' on the staged files" run "$(cat "$SCRATCH/args" 2>/dev/null)"

# Without pre-commit on PATH the commit goes through, with a notice.
mkdir "$SCRATCH/empty"
out=$(PATH="$SCRATCH/empty" "$BASH_BIN" "$HOOK" 2>&1)
check "without pre-commit the hook exits 0" 0 "$?"
check "without pre-commit the hook says the hooks did not run" yes \
  "$([[ "$out" == *"did not run"* ]] && echo yes || echo no)"

if [[ "$fail" == 0 ]]; then echo "all passed"; fi
exit "$fail"
