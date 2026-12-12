#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: pr-merge.sh stops at the first read that shows a draft.
#
# pr-status.sh answers wait for a draft while a check runs (#228). pr-merge.sh
# --wait took that wait at its word, sat out every check of
# lufox-digital/retro-skill#331 and lufox-digital/typo3-docs-skill#213 on
# 2026-12-12, and only then reported "ready: draft". Case 1 is that call, with
# the gate answers it printed. A draft now ends the call at once, before any
# comment is posted, and a pull request that turns back into a draft while the
# call waits ends it at that read.
#
# Runs pr-merge.sh against a stubbed `gh`, a stubbed pr-status.sh and a stubbed
# `sleep` that only logs, so it needs no network and does not wait.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-merge.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
SCRIPT="$STUB_DIR/pr-merge.sh"
cp "$REAL" "$SCRIPT"

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" want="$2" got="$3"
    if [[ "$want" = "$got" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$want', got '$got'"
        fail=1
    fi
}
says() { # says <name> <pattern> <haystack>
    local name="$1" pattern="$2" haystack="$3"
    case "$haystack" in
        *"$pattern"*) echo "  ok   $name" ;;
        *)            echo "  FAIL $name: output does not contain '$pattern'"; fail=1 ;;
    esac
}
says_not() { # says_not <name> <pattern> <haystack>
    local name="$1" pattern="$2" haystack="$3"
    case "$haystack" in
        *"$pattern"*) echo "  FAIL $name: output wrongly contains '$pattern'"; fail=1 ;;
        *)            echo "  ok   $name" ;;
    esac
}
EXIT='exit code'

# pr-status.sh stub. The n-th --json call answers status.<n>.json if it exists,
# else status.json; status.<n>.fail makes the n-th read fail. Calls without
# --json (the one-shot gate print) go to status.log.
cat > "$STUB_DIR/pr-status.sh" <<STATUS
#!/usr/bin/env bash
case " \$* " in
  *" --json "*) ;;
  *) printf '%s\n' "\$*" >> "$STUB_DIR/status.log"; echo "NEXT: stub"; exit 0 ;;
esac
echo x >> "$STUB_DIR/json.log"
n=\$(wc -l < "$STUB_DIR/json.log" | tr -d ' ')
if [ -f "$STUB_DIR/status.\$n.fail" ]; then echo "pr-status: GraphQL error" >&2; exit 1; fi
if [ -f "$STUB_DIR/status.\$n.json" ]; then cat "$STUB_DIR/status.\$n.json"; exit 0; fi
cat "$STUB_DIR/status.json"
STATUS
chmod +x "$STUB_DIR/pr-status.sh"

# gh stub: every call is logged; pr merge succeeds; pr list finds nothing
# stacked; api graphql answers graphql.<n>.json or graphql.json, or fails.
cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$STUB_DIR/calls.log"
case "\$1 \$2" in
  "pr merge") echo "Merging pull request #745"; exit 0 ;;
  "pr list") exit 0 ;;
  "pr comment") exit 0 ;;
  "api user") echo "me"; exit 0 ;;
esac
n=\$(grep -c '^api graphql\$' "$STUB_DIR/calls.log")
if [ -f "$STUB_DIR/graphql.\$n.json" ]; then cat "$STUB_DIR/graphql.\$n.json"; exit 0; fi
if [ -f "$STUB_DIR/graphql.json" ]; then cat "$STUB_DIR/graphql.json"; exit 0; fi
echo "gh: could not reach api.github.com" >&2
exit 1
STUB
chmod +x "$STUB_DIR/gh"

cat > "$STUB_DIR/sleep" <<SLEEP
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$STUB_DIR/sleep.log"
SLEEP
chmod +x "$STUB_DIR/sleep"

reset() {
    rm -f "$STUB_DIR"/status*.json "$STUB_DIR"/status.*.fail "$STUB_DIR"/graphql*.json \
          "$STUB_DIR/status.log" "$STUB_DIR/json.log" "$STUB_DIR/sleep.log"
    : > "$STUB_DIR/calls.log"
}

# st <file> <action> <why> [queue_active] [queue_entry-json|null] [state] [extra-json]
# head and base are left out on purpose: empty trailing fields must not shift
# the queue fields read before them.
st() {
    local file="$1" action="$2" why="$3" queue="${4:-false}" entry="${5:-null}" state="${6:-OPEN}" extra='"x": 0'
    [[ -z "${7:-}" ]] || extra="$7"
    cat > "$STUB_DIR/$file" <<JSON
{
  "repo": "o/r", "number": 745, "state": "$state",
  "queue_active": $queue, "queue_entry": $entry,
  "merge_methods": ["merge", "rebase"], "cross_repository": false,
  "author": "me", "headOid": "499b3ea8deadbeef", $extra,
  "next": {"action": "$action", "why": "$why", "method": "--merge"}
}
JSON
}
#   pr <file> <state> <isInMergeQueue>
pr() {
    local file="$1" state="$2" inq="$3"
    cat > "$STUB_DIR/$file" <<JSON
{"data":{"repository":{"pullRequest":{"state":"$state","isInMergeQueue":$inq,"autoMergeRequest":null}}}}
JSON
}

run() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 745 "$@" 2>"$STUB_DIR/err"; }
gate_reads() { if [[ -f "$STUB_DIR/json.log" ]]; then wc -l < "$STUB_DIR/json.log" | tr -d ' '; else echo 0; fi; }
sleeps() { if [[ -f "$STUB_DIR/sleep.log" ]]; then tr '\n' ' ' < "$STUB_DIR/sleep.log" | sed 's/ $//'; fi; }
merges() { grep -c '^pr merge$' "$STUB_DIR/calls.log"; }
calls() { tr '\n' ' ' < "$STUB_DIR/calls.log" | sed 's/ $//'; }

DWHY='draft — 14 check(s) still running'
CWHY='14 check(s) still running'

# The call of 2026-12-12 on lufox-digital/retro-skill#331.
echo "case 1: draft with checks running + --wait --self-reviewed — exit 1 at the first read"
reset
st status.json wait "$DWHY" false null OPEN '"draft": true'
out=$(run --self-reviewed --wait --interval 120 --max-wait 4500); rc=$?
err=$(cat "$STUB_DIR/err")
check "$EXIT" "1" "$rc"
check "one gate read" "1" "$(gate_reads)"
check "no sleep" "" "$(sleeps)"
check "no gh calls (no comment, no merge)" "" "$(calls)"
says  "names the draft and the command" "not merging o/r#745 — it is a draft. Mark it ready (gh pr ready 745 --repo o/r)" "$err"
says_not "does not wait" "waiting on" "$err"

echo "case 2: settled draft without --wait — same message"
reset
st status.json ready 'draft — nothing running, mark ready when the work is done' false null OPEN '"draft": true'
run >/dev/null; rc=$?
check "$EXIT" "1" "$rc"
says  "names the draft" "it is a draft" "$(cat "$STUB_DIR/err")"

echo "case 3: turns back into a draft while waiting — exit 1 at that read"
reset
st status.1.json wait "$CWHY" false null OPEN '"draft": false'
st status.json wait "$DWHY" false null OPEN '"draft": true'
run --wait >/dev/null; rc=$?
err=$(cat "$STUB_DIR/err")
check "$EXIT" "1" "$rc"
check "two gate reads" "2" "$(gate_reads)"
check "one sleep" "20" "$(sleeps)"
check "never merged" "0" "$(merges)"
says  "names the draft" "not merging o/r#745 — it is a draft" "$err"

echo "case 4: not a draft — the wait goes on and the merge follows"
reset
st status.1.json wait "$CWHY" false null OPEN '"draft": false'
st status.json merge clean false null OPEN '"draft": false, "head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "$EXIT" "0" "$rc"
says  "reports merged" "745 merged (--merge)" "$out"
check "merged once" "1" "$(merges)"
says_not "no draft message" "it is a draft" "$(cat "$STUB_DIR/err")"

# CodeRabbit on #534: the readback after the attestation is a gate read too.
echo "case 6: --self-reviewed, the readback after the attestation shows a draft — exit 1 there"
reset
cat > "$STUB_DIR/status.1.json" <<'JSON'
{
  "repo": "o/r", "number": 745, "state": "OPEN", "draft": false,
  "queue_active": false, "queue_entry": null,
  "merge_methods": ["merge"], "cross_repository": false,
  "author": "me", "author_is_bot": false, "headOid": "499b3ea8deadbeef", "self_review_on_head": false,
  "next": {"action": "request-review", "reason": "review-required", "why": "no review on the current head", "method": "--merge"}
}
JSON
st status.json wait "$DWHY" false null OPEN '"draft": true'
run --self-reviewed --wait >/dev/null; rc=$?
err=$(cat "$STUB_DIR/err")
check "$EXIT" "1" "$rc"
check "two gate reads" "2" "$(gate_reads)"
check "no sleep" "" "$(sleeps)"
check "never merged" "0" "$(merges)"
says  "the attestation was posted" "posted Self-review attestation" "$err"
says  "names the draft" "not merging o/r#745 — it is a draft" "$err"

echo "case 5: pr-status.sh without the draft field — read as not a draft"
reset
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json MERGED false
run >/dev/null; rc=$?
check "$EXIT" "0" "$rc"
check "merged once" "1" "$(merges)"

exit "$fail"
