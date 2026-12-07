#!/usr/bin/env bash
# Push a branch or tag using GitHub App auth.
# Usage:
#   github-push                                  # push current branch, repo from origin URL
#   github-push <branch-or-tag>                  # push named ref, repo from origin URL
#   github-push <branch-or-tag> <org/repo>       # explicit repo
#   github-push --force --expect <sha> <ref> [org/repo]
#                                   # force-with-lease push of a branch; --force
#                                   # and --expect may appear in any order
#
# --force pushes <ref> as `--force-with-lease=<fullref>:<sha>`: the caller
# states the remote SHA the ref is expected to have (--expect; a full 40- or
# 64-hex object SHA). The script never looks up the current remote SHA of the
# pushed ref itself — no self-probe lease — so a bare force-push is
# impossible. --force is refused for the remote's default branch (learned from
# `git ls-remote --symref origin HEAD`, the only remote query --force makes:
# origin must exist and be the target repository) and for tags (a refs/tags/…
# ref, or a bare name that is a local tag).
#
# This script NEVER modifies git remote configuration. It pushes to an
# explicit URL built from the target repo, leaving `origin` (and every other
# remote) exactly as found. The token reaches git per command, through a
# credential helper that reads it from the environment of that one git
# process: it is in no URL, in no process's arguments and in no file.
# Verification after a push: `git ls-remote https://github.com/<org>/<repo>.git
# <ref>` — always against the URL, never against a local remote.
#
# If push fails with a permissions/installation error, the token was likely
# generated for the wrong GitHub App installation. Do NOT keep retrying —
# run `github-app-token --list` to see installations, then re-run with the
# explicit <org/repo> argument.
set -e

die() { echo "Error: $*" >&2; exit 1; }

hint() {
  echo "" >&2
  echo "If this is an installation/permissions problem, the GitHub App token was" >&2
  echo "probably generated for the wrong installation. Do NOT guess repeatedly:" >&2
  echo "  1. Run:  github-app-token --list" >&2
  echo "  2. Identify the correct org/account for this repo" >&2
  echo "  3. Re-run: github-push ${BRANCH} <org>/<repo>" >&2
}

FORCE=0
EXPECT=
REF=
REPO_ARG=

# Deliberate scope of --force (the issue-#5 classification, recorded here so
# the tool states its own intent):
#   - Force-push IS implemented, and only as force-with-lease: the caller must
#     supply the expected remote SHA (--expect). The script never reads the
#     current remote SHA of the pushed ref; its only remote query is
#     `git ls-remote --symref origin HEAD`, to learn the default branch.
#   - --force is refused for the default branch and for tags.
#   - Ref deletion and history rewrite are deliberately NOT implemented —
#     ask the owner first if a task seems to need them.
while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --expect)
      [ $# -ge 2 ] || die "--expect needs a value (a full remote SHA). Usage: github-push --force --expect <sha> <ref> [org/repo]"
      EXPECT=$2; shift 2 ;;
    -*)
      die "Unknown option: $1. Usage: github-push [--force --expect <sha>] <branch-or-tag> [org/repo]" ;;
    *)
      if [ -z "$REF" ]; then REF=$1
      elif [ -z "$REPO_ARG" ]; then REPO_ARG=$1
      else die "Too many arguments. Usage: github-push [--force --expect <sha>] <branch-or-tag> [org/repo]"
      fi
      shift ;;
  esac
done

if [ -n "$EXPECT" ] && [ "$FORCE" != 1 ]; then
  die "--expect is only meaningful together with --force"
fi

if [ -z "$REF" ]; then
  REF=$(git branch --show-current 2>/dev/null || echo main)
fi
BRANCH=$REF

if [ "$FORCE" = 1 ]; then
  [ -n "$EXPECT" ] || die "--force requires --expect <sha>: bare force-pushes are refused. Pass the remote SHA you last saw for the ref (git ls-remote origin <ref>). Usage: github-push --force --expect <sha> <ref> [org/repo]"
  if ! echo "$EXPECT" | grep -Eq '^[0-9a-fA-F]{40}$|^[0-9a-fA-F]{64}$'; then
    die "--expect wants a full object SHA (40 or 64 hex characters), got: '$EXPECT'"
  fi
  case "$REF" in
    refs/tags/*) die "--force refuses tags (ref '$REF' is a tag): only branch refs may be force-pushed" ;;
  esac
  if git rev-parse -q --verify "refs/tags/$REF" >/dev/null 2>&1; then
    die "--force refuses tags (ref '$REF' is a tag): only branch refs may be force-pushed"
  fi
  case "$REF" in
    refs/heads/*) FULLREF=$REF ;;
    *) FULLREF="refs/heads/$REF" ;;
  esac
  SYMREF_OUT=$(git ls-remote --symref origin HEAD 2>/dev/null) || die "--force could not learn the default branch (git ls-remote --symref origin HEAD failed) — refusing"
  DEFAULT_REF=$(printf '%s\n' "$SYMREF_OUT" | awk '$1 == "ref:" { print $2; exit }')
  [ -n "$DEFAULT_REF" ] || die "--force could not learn the default branch from git ls-remote --symref origin HEAD — refusing"
  [ "$FULLREF" != "$DEFAULT_REF" ] || die "--force refuses $FULLREF: it is the remote's default branch"
fi

EXPLICIT_REPO="${REPO_ARG:-${GITHUB_REPO:-}}"

if [ -n "$EXPLICIT_REPO" ]; then
  REPO="$EXPLICIT_REPO"
  echo "Using explicit repo: $REPO"
else
  REMOTE_URL=$(git remote get-url origin 2>/dev/null) || true
  [ -n "$REMOTE_URL" ] || die "No git remote 'origin' and no explicit <org/repo> given. Usage: github-push <branch> <org/repo>"
  REPO=$(echo "$REMOTE_URL" | sed -E 's|https://(x-access-token:[^@]+@)?github.com/||; s|git@github.com:||; s|\.git$||')
  [ -n "$REPO" ] || die "Could not parse repo from remote URL: $REMOTE_URL — pass it explicitly: github-push $BRANCH <org/repo>"
  echo "Using origin: $REPO"
fi

REPO_OWNER=$(echo "$REPO" | cut -d'/' -f1)

if ! TOKEN=$(github-app-token "" "$REPO_OWNER"); then
  echo "Error: Could not generate GitHub App token for owner '$REPO_OWNER'" >&2
  hint
  exit 1
fi
[ -n "$TOKEN" ] && [ "$TOKEN" != "null" ] || { echo "Error: empty token returned" >&2; hint; exit 1; }

PUSH_URL="https://github.com/${REPO}.git"
# The empty helper clears the configured list, so the token minted above is the
# one this push uses; the next is a shell function git runs with `get`.
PUSH_HELPER='!f() { [ "$1" = get ] && printf "username=x-access-token\npassword=%s\n" "$GITHUB_PUSH_TOKEN"; }; f'
LEASE_OPT=
if [ "$FORCE" = 1 ]; then
  LEASE_OPT="--force-with-lease=${FULLREF}:${EXPECT}"
fi
set +e
OUT=$(GITHUB_PUSH_TOKEN="$TOKEN" git -c credential.helper= -c "credential.helper=$PUSH_HELPER" push ${LEASE_OPT:+"$LEASE_OPT"} "$PUSH_URL" "$BRANCH" 2>&1)
RC=$?
set -e
# defence in depth: should git ever print the token, it is not shown
echo "$OUT" | sed "s|${TOKEN}|***|g"

if [ $RC -ne 0 ]; then
  if [ -n "$LEASE_OPT" ] && printf '%s\n' "$OUT" | grep -q "stale info"; then
    echo "Error: lease violated for ${FULLREF}: the remote SHA is not the expected ${EXPECT}. The remote moved since you fetched it; fetch it and re-run with the new SHA." >&2
    exit $RC
  fi
  echo "Error: push failed for ${REPO} (ref ${BRANCH})" >&2
  hint
  exit $RC
fi
