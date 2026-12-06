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
# instructions — it records its environment, may kill the tool, may fail — and
# every other call goes to the real git.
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
  *" push "*)
    env -0 >"$TEST_DIR/push-env"
    prev=
    for a in "$@"; do [ "$prev" = push ] && target=$a; prev=$a; done
    if [ -f "$TEST_DIR/push-kills" ]; then kill -9 "$PPID"; sleep 5; fi
    printf 'To %s\n' "$target"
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
push_target() { awk -F'\t' '$1 == "call" { for (i = 2; i < NF; i++) if ($i == "push") { print $(i + 1); exit } }' "$t/git-calls"; }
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

echo "$fails failing"
[ "$fails" -eq 0 ]
