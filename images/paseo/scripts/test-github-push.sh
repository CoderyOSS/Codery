#!/usr/bin/env bash
# test-github-push.sh — github-push gives git its token per command: never in
# the URL, never in a process's arguments, never in the configuration.
#
# It runs github-push.sh in a scratch repository against stand-ins for git and
# github-app-token, so it needs no network and no credential. Each check prints
# one line; the exit status is 1 when one failed.
#
#   bash images/paseo/scripts/test-github-push.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
tool="$here/github-push.sh"
real_git=$(command -v git)

t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
export TEST_DIR="$t" REAL_GIT="$real_git" FAKE='fake-installation-token-0123456789'

# The scratch repository, with a plain origin.
git init -q "$t/repo"
git -C "$t/repo" commit -q --allow-empty -m init
git -C "$t/repo" remote add origin https://github.com/example/play.git
config_before=$(md5sum <"$t/repo/.git/config")

# The stand-ins, first on PATH. github-app-token answers with a known token and
# logs its arguments. git logs every call; a push is answered from the test's
# instructions — it records its environment, may kill the tool, may fail, may
# report a lease violation — ls-remote is answered with the default branch
# (main, unless the test pins it in ls-remote-out) — and every other call goes
# to the real git.
mkdir -p "$t/bin"
cat >"$t/bin/github-app-token" <<'EOF'
#!/usr/bin/env bash
printf 'token %s\n' "$*" >>"$TEST_DIR/calls"
printf '%s\n' "$FAKE"
EOF
cat >"$t/bin/git" <<'EOF'
#!/usr/bin/env bash
{
  printf 'call'
  for a in "$@"; do printf '\t%s' "$a"; done
  printf '\n'
} >>"$TEST_DIR/git-calls"
case " $* " in
  *" ls-remote "*)
    if [ -f "$TEST_DIR/ls-remote-out" ]; then cat "$TEST_DIR/ls-remote-out"; else printf 'ref: refs/heads/main\tHEAD\n'; fi
    exit 0 ;;
  *" push "*)
    env -0 >"$TEST_DIR/push-env"
    prev=
    for a in "$@"; do
      if [ "$prev" = push ] && [ "${a#--}" = "$a" ]; then target=$a; fi
      prev=$a
    done
    if [ -f "$TEST_DIR/push-kills" ]; then kill -9 "$PPID"; sleep 5; fi
    printf 'To %s\n' "$target"
    if [ -f "$TEST_DIR/push-lease-fails" ]; then
      printf '! [rejected]        %s -> %s (stale info)\n' "$target" "$target" >&2
      printf 'error: failed to push some refs to %s\n' "$target" >&2
      exit 1
    fi
    if [ -f "$TEST_DIR/push-fails" ]; then
      printf 'fatal: could not read Username for %s: terminal prompts disabled\n' "$target" >&2
      exit 128
    fi
    printf ' * [new branch]      main -> main\n'
    exit 0 ;;
  *) exec "$REAL_GIT" "$@" ;;
esac
EOF
chmod +x "$t/bin/github-app-token" "$t/bin/git"

fails=0
check() {  # check <name> <command…>: passes when the command succeeds
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
}
no_token_in_file() { ! grep -q -F "$FAKE" "$1"; }
token_in_push_env() { tr '\0' '\n' <"$t/push-env" | grep -q -x "GITHUB_PUSH_TOKEN=$FAKE"; }
helper_in_args() {
  awk -F'\t' '{ reset = reset || $0 ~ /\tcredential\.helper=\t|\tcredential\.helper=$/
                helper = helper || ($0 ~ /\tcredential\.helper=/ && $0 ~ /GITHUB_PUSH_TOKEN/) }
              END { exit (reset && helper) ? 0 : 1 }' "$t/git-calls"
}
no_remote_rewrite() {
  awk -F'\t' '{ for (i = 2; i <= NF; i++) if ($i == "set-url") found = 1 } END { exit found ? 1 : 0 }' "$t/git-calls"
}
no_token_under_git() { ! grep -r -q -F "$FAKE" "$t/repo/.git"; }
push_target() {
  awk -F'\t' '$1 == "call" { p = 0
    for (i = 2; i <= NF; i++) {
      if (p && $i !~ /^--/) { print $i; exit }
      if ($i == "push") p = 1
    } }' "$t/git-calls"
}
absent_in_file() { ! grep -q -F -- "$1" "$2"; }
no_call_field() {  # no_call_field <field>: no logged git call runs <field>
  # (no log at all counts: git never ran)
  [ -e "$t/git-calls" ] || return 0
  awk -F'\t' -v f="$1" '{ for (i = 2; i <= NF; i++) if ($i == f) found = 1 }
                        END { exit found ? 1 : 0 }' "$t/git-calls"
}
run_tool() {  # run_tool <output file> <args…>: runs the tool in the scratch repository
  local out=$1; shift
  rm -f "$t/git-calls" "$t/calls" "$t/push-env"
  (cd "$t/repo" && PATH="$t/bin:$PATH" bash "$tool" "$@") >"$out" 2>&1
}

echo "--- a push of the current repository's branch"
run_tool "$t/out" main; rc=$?
check "the tool exits 0" [ "$rc" = 0 ]
check "it pushes to the plain URL" [ "$(push_target)" = https://github.com/example/play.git ]
check "no argument of any git call holds the token" no_token_in_file "$t/git-calls"
check "the push's environment carries the token" token_in_push_env
check "a credential helper reads it for that command alone" helper_in_args
check "the configuration is untouched" [ "$(md5sum <"$t/repo/.git/config")" = "$config_before" ]
check "no git call rewrites a remote" no_remote_rewrite
check "the token was minted for the origin's owner" grep -q -E '^token +example$' "$t/calls"
check "the output names no token" no_token_in_file "$t/out"

echo "--- a tag to an explicit repository"
run_tool "$t/out" v1.0.0 other/play; rc=$?
check "the tool exits 0" [ "$rc" = 0 ]
check "it pushes to that repository's URL" [ "$(push_target)" = https://github.com/other/play.git ]
check "no argument of any git call holds the token" no_token_in_file "$t/git-calls"
check "the token was minted for that repository's owner" grep -q -E '^token +other$' "$t/calls"
check "the configuration is untouched" [ "$(md5sum <"$t/repo/.git/config")" = "$config_before" ]

echo "--- a push that fails"
touch "$t/push-fails"
run_tool "$t/out" main; rc=$?
check "the tool exits with git's status" [ "$rc" = 128 ]
check "the output names no token" no_token_in_file "$t/out"
rm -f "$t/push-fails"

echo "--- a tool killed while its push runs"
touch "$t/push-kills"
run_tool "$t/out" main 2>/dev/null; rc=$?
check "the tool was killed" [ "$rc" = 137 ]
check "the configuration is untouched" [ "$(md5sum <"$t/repo/.git/config")" = "$config_before" ]
check "nothing under .git holds the token" no_token_under_git
rm -f "$t/push-kills"

sha=1111111111111111111111111111111111111111

echo "--- a forced push with a caller-supplied expected SHA"
run_tool "$t/out" --force --expect "$sha" feature; rc=$?
check "the tool exits 0" [ "$rc" = 0 ]
check "it pushes with the caller's SHA as the lease" grep -q -F -- "--force-with-lease=refs/heads/feature:$sha" "$t/git-calls"
check "it pushes to the plain URL" [ "$(push_target)" = https://github.com/example/play.git ]
check "no argument of any git call holds the token" no_token_in_file "$t/git-calls"
check "the push's environment carries the token" token_in_push_env

echo "--- the force flags may appear in any order"
run_tool "$t/out" feature --force --expect "$sha"; rc=$?
check "the tool exits 0 (flags after the ref)" [ "$rc" = 0 ]
check "the lease is still passed (flags after the ref)" grep -q -F -- "--force-with-lease=refs/heads/feature:$sha" "$t/git-calls"
run_tool "$t/out" --expect "$sha" --force feature; rc=$?
check "the tool exits 0 (--expect before --force)" [ "$rc" = 0 ]
check "the lease is still passed (--expect before --force)" grep -q -F -- "--force-with-lease=refs/heads/feature:$sha" "$t/git-calls"
run_tool "$t/out" --force --expect "$sha" feature other/play; rc=$?
check "the tool exits 0 (with an explicit repository)" [ "$rc" = 0 ]
check "it pushes to that repository's URL" [ "$(push_target)" = https://github.com/other/play.git ]
check "the lease is still passed (explicit repository)" grep -q -F -- "--force-with-lease=refs/heads/feature:$sha" "$t/git-calls"
check "no argument of any git call holds the token" no_token_in_file "$t/git-calls"

echo "--- a lease violation is reported as such"
touch "$t/push-lease-fails"
run_tool "$t/out" --force --expect "$sha" feature; rc=$?
check "the tool exits with git's status" [ "$rc" = 1 ]
check "the output names the lease violation" grep -q "lease violated" "$t/out"
check "the output quotes the expected SHA" grep -q -F "$sha" "$t/out"
check "the output gives no installation hint" absent_in_file "installation/permissions" "$t/out"
rm -f "$t/push-lease-fails"

echo "--- --force without an expected SHA is refused"
run_tool "$t/out" --force feature; rc=$?
check "the tool exits non-zero" [ "$rc" != 0 ]
check "the refusal asks for --expect" grep -q "requires --expect" "$t/out"
check "no git call happened" [ ! -e "$t/git-calls" ]
check "no token was minted" [ ! -e "$t/calls" ]

echo "--- an --expect value that is not a full SHA is refused"
run_tool "$t/out" --force --expect abc123 feature; rc=$?
check "the tool exits non-zero" [ "$rc" != 0 ]
check "the refusal asks for a full object SHA" grep -q "full object SHA" "$t/out"
check "no git call happened" [ ! -e "$t/git-calls" ]

echo "--- --expect without --force is refused"
run_tool "$t/out" --expect "$sha" feature; rc=$?
check "the tool exits non-zero" [ "$rc" != 0 ]
check "the refusal names --force" grep -q "only meaningful together with --force" "$t/out"
check "no git call happened" [ ! -e "$t/git-calls" ]

echo "--- --force to the remote's default branch is refused"
run_tool "$t/out" --force --expect "$sha" main; rc=$?
check "the tool exits non-zero" [ "$rc" != 0 ]
check "the refusal names the default branch" grep -q "default branch" "$t/out"
check "the default-branch query was made" grep -q -F -- "ls-remote" "$t/git-calls"
check "nothing was pushed" no_call_field push

echo "--- --force to a branch that is not the default is allowed"
printf 'ref: refs/heads/develop\tHEAD\n' >"$t/ls-remote-out"
run_tool "$t/out" --force --expect "$sha" main; rc=$?
check "the tool exits 0" [ "$rc" = 0 ]
check "the lease is passed" grep -q -F -- "--force-with-lease=refs/heads/main:$sha" "$t/git-calls"
rm -f "$t/ls-remote-out"

echo "--- --force to a tag is refused"
git -C "$t/repo" tag v2.0.0
run_tool "$t/out" --force --expect "$sha" v2.0.0; rc=$?
check "the tool exits non-zero (a bare tag name)" [ "$rc" != 0 ]
check "the refusal names tags (a bare tag name)" grep -q "refuses tags" "$t/out"
check "nothing was pushed (a bare tag name)" no_call_field push
check "no default-branch query was made (a bare tag name)" no_call_field ls-remote
run_tool "$t/out" --force --expect "$sha" refs/tags/v2.0.0; rc=$?
check "the tool exits non-zero (refs/tags/ form)" [ "$rc" != 0 ]
check "the refusal names tags (refs/tags/ form)" grep -q "refuses tags" "$t/out"
check "no git call happened (refs/tags/ form)" [ ! -e "$t/git-calls" ]

echo "--- legacy invocations are unchanged"
run_tool "$t/out" main; rc=$?
check "the tool exits 0" [ "$rc" = 0 ]
check "a plain push adds no lease option" absent_in_file "--force-with-lease" "$t/git-calls"
check "a plain push queries no remote refs" no_call_field ls-remote
check "it pushes to the plain URL" [ "$(push_target)" = https://github.com/example/play.git ]
run_tool "$t/out" main other/play; rc=$?
check "the tool exits 0 (branch to an explicit repository)" [ "$rc" = 0 ]
check "it pushes to that repository's URL" [ "$(push_target)" = https://github.com/other/play.git ]
run_tool "$t/out" v9.9 other/play; rc=$?
check "the tool exits 0 (a tag by the old form)" [ "$rc" = 0 ]
check "a tag by the old form adds no lease option" absent_in_file "--force-with-lease" "$t/git-calls"

echo "$fails failing"
[ "$fails" -eq 0 ]
