#!/usr/bin/env bash
# signing-preflight.sh — does `git commit -S` actually produce a signature here?
#
# Answers the one question a commit-heavy run needs answered up front, and
# answers it from the commit object rather than from local verification:
#
#   git log --show-signature / %G?  →  "can THIS MACHINE verify the signature"
#   gpgsig header in the object     →  "did git WRITE a signature"
#
# Those differ. With gpg.format=ssh and no gpg.ssh.allowedSignersFile, git
# 2.54.0 reports `%G? = N` and `No signature` for a perfectly signed commit —
# indistinguishable from unsigned, and it exits 0 while printing the error, so
# a driver reading $? sees success. Whether the *host* accepts the key is a
# third question again, answered only by the GitHub commits API.
#
# The probe never touches the working tree, the index or the current branch:
# it commits on a throwaway branch through a temporary index and removes both.
#
# Usage: signing-preflight.sh [--config-only] [--check-commit <rev>]
#                             [--check-range <base> <tip> | --check-push <remote>]
#                             [--repo <dir>] [--quiet]
#
#   (default)         probe: prove that `git commit -S` signs, here, now
#   --config-only     report the signing config without creating a commit
#   --check-commit    report whether an existing commit carries a signature
#
#   --check-range     require a signature header and one author sign-off on
#                     every commit in base..tip, without changing the checkout
#   --check-push      apply that check to branch updates on pre-push stdin
#
# Exit codes:
#   0  READY / signed
#   1  NOT READY / missing DCO / unsigned — no signature, or the commit aborted with hooks
#                     already ruled out by the --no-verify retry
#   2  INCONCLUSIVE — --config-only cannot answer from the config alone
#   3  USAGE        — not a git repository / bad arguments / incomplete history

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH

set -uo pipefail

# --version answers "which copy am I running" without diffing installations.
# Two installations can declare the SAME number while shipping different
# scripts (netresearch/git-workflow-skill#209 measured exactly that, and the
# missing flag read as a missing feature for a dozen merges). So the resolved
# path is printed beside the version: the number says what the copy claims to
# be, the path says which file actually answered.
#
# The version is read from the SKILL.md NEXT TO the script, never from a
# checkout elsewhere -- a cached copy must report the number it was packaged
# with, or the answer is worse than none. \042 and \047 are the quote
# characters by octal code, so this awk program contains no quote of its own
# to terminate the single-quoted string it lives in.
skill_version() {
    local here skill v
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    skill="$here/../SKILL.md"
    v="unknown"
    if [ -f "$skill" ]; then
        v="$(awk '/^[ \t]*version:/ {
                 s = $0
                 sub(/^[ \t]*version:[ \t]*/, "", s)
                 gsub(/[\042\047]/, "", s)
                 gsub(/[ \t\r]+$/, "", s)
                 if (s != "") { print s; exit }
             }' "$skill" 2>/dev/null)" || v=""
        [ -n "$v" ] || v="unknown"
    fi
    printf '%s %s\n' "$(basename "${BASH_SOURCE[0]}")" "$v"
    printf 'path: %s/%s\n' "$here" "$(basename "${BASH_SOURCE[0]}")"
}

CONFIG_ONLY=0
QUIET=0
REPO_DIR="."
CHECK_REV=""
RANGE_BASE=""
RANGE_TIP=""
PUSH_REMOTE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --config-only)  CONFIG_ONLY=1 ;;
        --check-commit) shift; CHECK_REV="${1:-}" ;;
        --check-range)
            [[ -n "${2:-}" && -n "${3:-}" ]] || exit 3
            RANGE_BASE="$2"; RANGE_TIP="$3"; shift 2 ;;
        --check-push)
            [[ -n "${2:-}" ]] || exit 3
            PUSH_REMOTE="$2"; shift ;;
        --quiet)        QUIET=1 ;;
        --repo)         shift; REPO_DIR="${1:-}" ;;
        --version) skill_version; exit 0 ;;
        -h|--help)      awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        *)              echo "unknown argument: $1" >&2; exit 3 ;;
    esac
    shift
done

say() { [ "$QUIET" -eq 1 ] || printf '%s\n' "$*"; }

cd "$REPO_DIR" 2>/dev/null || { echo "no such directory: $REPO_DIR" >&2; exit 3; }
git rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repository: $REPO_DIR" >&2; exit 3; }

# --- the check itself -------------------------------------------------------
# Both backends write the signature as a commit *header*: `gpgsig` (SHA-1
# repositories) or `gpgsig-sha256` (SHA-256), carrying `-----BEGIN SSH
# SIGNATURE-----` or `-----BEGIN PGP SIGNATURE-----`. No local config gates it.
#
# Cut the object at the first blank line before matching: over the whole
# object, `^gpgsig` also matches a message *body* line that starts with
# `gpgsig`, which reports an unsigned commit as signed.
commit_carries_signature() {
    local oid="$1"
    git cat-file commit "$oid" 2>/dev/null | sed -n '1,/^$/p' | grep -E '^gpgsig(-sha256)? ' >/dev/null
}

# Git passes a location when the push names a URL. Never supply that
# string as a ref pattern. Only a unique configured push URL can identify
# which tracking refs to exclude. Otherwise inspect all remaining history.
tracking_remote() {
    local destination="$1" names name urls match=""
    names=$(git remote) || return 3
    if grep -Fx -- "$destination" <<<"$names" >/dev/null; then
        printf '%s\n' "$destination"
        return 0
    fi
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        urls=$(git remote get-url --push --all -- "$name") || return 3
        grep -Fx -- "$destination" <<<"$urls" >/dev/null || continue
        [[ -z "$match" ]] || return 0
        match="$name"
    done <<<"$names"
    printf '%s\n' "$match"
}

# Resolve the endpoints before walking them. A failed walk must never look
# like an empty push. Read raw authors so mailmap cannot rewrite the DCO.
check_outgoing() {
    local base="$1" tip="$2" commits oid author trailers shallow failed=0
    shallow=$(git rev-parse --is-shallow-repository) || return 3
    if [[ "$shallow" != false ]]; then
        say "Incomplete history. Restore full history with git fetch --unshallow before retrying."
        return 3
    fi
    tip=$(git rev-parse --verify --end-of-options "${tip}^{commit}") || return 3
    local -a revisions=("$tip")
    if [[ -z "$PUSH_REMOTE" || ! "$base" =~ ^0+$ ]]; then
        base=$(git rev-parse --verify --end-of-options "${base}^{commit}") || return 3
        revisions+=("^$base")
    fi
    if [[ -n "$tracking" ]]; then
        # A rebase can introduce upstream commits on an existing branch.
        revisions+=(--not --remotes="$tracking")
    fi
    commits=$(git rev-list "${revisions[@]}") || return 3
    [[ -n "$commits" ]] || return 0
    while IFS= read -r oid; do
        if ! commit_carries_signature "$oid"; then
            say "unsigned: $oid has no signature header"
            failed=1
        fi
        author=$(git log -1 --no-show-signature --format='%an <%ae>' "$oid") || return 3
        trailers=$(git log -1 --no-show-signature --format='%(trailers:key=Signed-off-by,valueonly)' "$oid") || return 3
        if [[ $(grep -Fxc -- "$author" <<<"$trailers") != 1 ]]; then
            say "DCO: $oid needs exactly one Signed-off-by matching its author"
            failed=1
        fi
    done <<<"$commits"
    return "$failed"
}

# Inspect original objects even if replacements alter the parents or signature.
tracking=""
if [[ -n "$RANGE_BASE" || -n "$PUSH_REMOTE" ]]; then
    export GIT_NO_REPLACE_OBJECTS=1
fi
if [[ -n "$RANGE_BASE" ]]; then
    check_outgoing "$RANGE_BASE" "$RANGE_TIP"
    exit $?
fi
if [[ -n "$PUSH_REMOTE" ]]; then
    tracking=$(tracking_remote "$PUSH_REMOTE") || exit 3
    while read -r _local_ref local_oid remote_ref remote_oid; do
        [[ "$remote_ref" == refs/heads/* && ! "$local_oid" =~ ^0+$ ]] || continue
        check_outgoing "$remote_oid" "$local_oid" || exit $?
    done
    exit 0
fi

if [ -n "$CHECK_REV" ]; then
    git rev-parse --verify --quiet "${CHECK_REV}^{commit}" >/dev/null \
        || { echo "no such commit: $CHECK_REV" >&2; exit 3; }
    if commit_carries_signature "$CHECK_REV"; then
        say "signed: $CHECK_REV carries a signature header"
        exit 0
    fi
    say "unsigned: $CHECK_REV carries no signature header"
    exit 1
fi

# --- configuration ----------------------------------------------------------
gpgsign=$(git config --get commit.gpgsign || echo "")
gpgformat=$(git config --get gpg.format || echo "openpgp")
signingkey=$(git config --get user.signingkey || echo "")

say "config: commit.gpgsign=${gpgsign:-<unset>} gpg.format=$gpgformat user.signingkey=${signingkey:-<unset>}"

if [ "$gpgformat" = "ssh" ] && command -v ssh-add >/dev/null 2>&1; then
    if ! ssh-add -l >/dev/null 2>&1; then
        # Not fatal: user.signingkey may name a private key file, which signs
        # without an agent. Worth reporting, since a dropped agent key is the
        # most common cause of a mid-run signing failure.
        say "note: ssh-agent holds no identities — signing works only if user.signingkey names a private key file"
    fi
fi

if [ "$CONFIG_ONLY" -eq 1 ]; then
    if [ -z "$signingkey" ] && [ "$gpgformat" = "ssh" ]; then
        say "INCONCLUSIVE — gpg.format=ssh without user.signingkey; config cannot tell whether signing works"
        exit 2
    fi
    say "config present — run without --config-only to prove signing actually works"
    exit 0
fi

# --- probe ------------------------------------------------------------------
PROBE_BRANCH="tmp/sign-probe-$$"
ORIG_REF=$(git symbolic-ref -q --short HEAD || git rev-parse --verify HEAD 2>/dev/null || echo "")
TMP_INDEX=$(mktemp)
STDERR_LOG=$(mktemp)

# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() {
    # Restore first, then drop the branch: a branch cannot be deleted while
    # it is checked out.
    if [ -n "$ORIG_REF" ]; then
        git checkout -q "$ORIG_REF" -- 2>/dev/null || git checkout -q "$ORIG_REF" 2>/dev/null || true
    fi
    git branch -q -D "$PROBE_BRANCH" 2>/dev/null || true
    rm -f "$TMP_INDEX" "$STDERR_LOG"
}
trap cleanup EXIT

# A temporary index seeded from HEAD keeps the real index untouched — without
# it, `commit --allow-empty` sweeps whatever the user had staged into the
# throwaway commit and unstages it when the branch is deleted.
export GIT_INDEX_FILE="$TMP_INDEX"
if git rev-parse --verify HEAD >/dev/null 2>&1; then
    git read-tree HEAD || { echo "could not seed temporary index" >&2; exit 3; }
fi

git checkout -q -b "$PROBE_BRANCH" 2>/dev/null || { echo "could not create probe branch" >&2; exit 3; }

# Conventional message: a commit-msg hook rejecting `probe` aborts the commit
# and is indistinguishable from a signing failure at the exit code.
probe_commit() { git commit -S --allow-empty "$@" -m "chore: signing probe" >/dev/null 2>"$STDERR_LOG"; }

HOOK_BLOCKED=0
if ! probe_commit; then
    # Retry with hooks off. If it now commits, the first failure was a hook,
    # not signing — a distinction the plain probe cannot make. --no-verify is
    # confined to this throwaway commit, which is deleted moments later.
    if probe_commit --no-verify; then
        HOOK_BLOCKED=1
        say "note: a hook rejected the probe commit; retried with --no-verify to isolate signing"
    else
        # --no-verify skips pre-commit and commit-msg, so hooks are ruled out
        # by the retry: what remains is signing, or the repository itself.
        say "NOT READY — git commit -S aborted with hooks disabled:"
        say "$(sed 's/^/  /' "$STDERR_LOG")"
        exit 1
    fi
fi

if commit_carries_signature HEAD; then
    say "SIGNING READY — the probe commit carries a signature header"
    [ "$HOOK_BLOCKED" -eq 1 ] && say "  (hooks reject a plain probe here; real commits must satisfy them)"
    exit 0
fi

say "NOT READY — the probe commit was created without a signature"
say "  commit.gpgsign is ${gpgsign:-unset}; pass -S explicitly or set commit.gpgsign=true"
exit 1
