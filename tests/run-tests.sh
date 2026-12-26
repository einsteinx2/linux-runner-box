#!/bin/bash
# Tests of the runner groups and of the runner list of the watchdog. They call
# no GitHub API and need no Linux host.
# Usage: tests/run-tests.sh
# shellcheck disable=SC2034  # The sourced functions read LABELS and GROUP_LINES.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/linux-runner-box-tests.XXXXXX")
trap 'rm -rf -- "${TMP:?}"' EXIT
# shellcheck source=runner-groups.sh
source "$ROOT/runner-groups.sh"

fails=0
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; return; fi
  echo "FAIL $1"; echo "  expected: $3"; echo "  actual:   $2"; fails=$((fails + 1))
}
groups() { GROUP_LINES=("$@"); build_wanted; }

cat >"$TMP/conf" <<'CONF'
# GROUP=old:1:old
LABELS=self-hosted,Linux,X64
GROUP=:2:build        # the present runners
  GROUP="light:2:light, Linux"
GROUP=plain:1:
CONF
read_group_lines "$TMP/conf"
LABELS=self-hosted,Linux,X64
build_wanted; check 'the groups of a file are good' "$?" 0
check 'the runners of the groups' "${WANTED_IDS[*]}" '1 2 light-1 light-2 plain-1'
check 'the labels of each runner' "${WANTED_LABELS[*]}" \
  'self-hosted,Linux,X64,build self-hosted,Linux,X64,build self-hosted,Linux,X64,light self-hosted,Linux,X64,light self-hosted,Linux,X64'
is_wanted light-2; check 'a runner of a group is wanted' "$?" 0
is_wanted 3; check 'a runner above the count is not wanted' "$?" 1

for bad in 'light:2' 'Light:2:x' 'light:0:x' 'light:two:x' 'light::x' 'light:2:a b' 'light:2:-x'; do
  groups "$bad"; check "refuses GROUP=$bad" "$?" 1
done
groups a:1:x a:2:y; check 'refuses a name that is used twice' "$?" 1
groups :1:x :2:y; check 'refuses two groups with no name' "$?" 1

for id in 1 20 light-1 a-b-12; do is_runner_id "$id"; check "$id is a runner id" "$?" 0; done
for id in 0 01 light light- -1 Light-1 'light-1.bak' ''; do is_runner_id "$id"; check "'$id' is no runner id" "$?" 1; done

printf 'export GROUP=:2:build\nGROUP=light:1:light\n' >"$TMP/conf"
read_group_lines "$TMP/conf"; check 'refuses a GROUP line that only bash would see' "$? $GROUP_ERROR" '1 export GROUP=:2:build (start the line with GROUP=)'

printf 'GROUP=:1:build\nGROUP[1]=light:1:x\n' >"$TMP/conf"
read_group_lines "$TMP/conf"; check 'refuses an array element' "$?" 1

# plan <GROUP lines...>: the plan for the folders of $home.
plan() {
  groups "$@"
  if plan_runners "$home"; then echo "remove: ${EXTRAS[*]-}"; else echo "refused: $PLAN_ERROR"; fi
}
folder() { mkdir -p "$home/actions-runner-$1"; touch "$home/actions-runner-$1/config.sh" "$home/actions-runner-$1/.runner"; }
made() { folder "$1"; echo "$1" >"$home/actions-runner-$1/$MARKER"; }
home=$TMP/plan
folder 1; folder 3; made light-1
check 'a new group keeps the present runners' "$(plan :3:build light:1:x gate:1:gate)" 'remove: '
check 'the order of the groups changes nothing' "$(plan gate:1:gate light:1:x :3:build)" 'remove: '
check 'a lower count removes the runners above it' "$(plan :1:build light:1:x)" 'remove: 3'
check 'a dropped group loses its runners' "$(plan :3:build)" 'remove: light-1'
none='refused: runner.conf keeps none of the runners with no group. To keep them all, use GROUP=:3:<labels>. To remove them, run with REMOVE_UNNAMED=yes.'
check 'only named groups must not remove the present runners' "$(plan light:1:x)" "$none"
check 'REMOVE_UNNAMED=yes removes them' "$(REMOVE_UNNAMED=yes plan light:1:x)" 'remove: 1 3'
rm -r "$home/actions-runner-1"
check 'a count that keeps no runner is refused too' "$(plan :1:build)" "$none"
folder 1

ln -s "$home/actions-runner-1" "$home/actions-runner-9"
ln -s "$home/actions-runner-light-1" "$home/actions-runner-old-1"
folder other-1; mkdir "$home/actions-runner-7"; touch "$home/actions-runner-7/notes"
made moved-1; mv "$home/actions-runner-moved-1" "$home/actions-runner-copy-1"
check 'a symlink, a foreign runner, and a folder of files are never removed' "$(plan :3:build light:1:x)" 'remove: '
check 'a symlink is no runner of a group' "$(plan :3:build light:1:x old:1:x)" \
  "refused: $home/actions-runner-old-1 is a symlink. Move it away, or use another group name."
check 'a foreign runner is not adopted' "$(plan :3:build other:1:x)" \
  "refused: $home/actions-runner-other-1 is not from this script. Move it away, or use another group name."
check 'a folder of files is no runner' "$(plan :7:build)" \
  "refused: $home/actions-runner-7 is not from this script. Move it away, or use another group name."
touch "$home/actions-runner-file-1"; ln -s /nonexistent "$home/actions-runner-gone-1"
check 'a file in the way stops before a removal' "$(plan :3:build file:1:x)" "refused: $home/actions-runner-file-1 is not a folder. Move it away."
check 'a broken symlink in the way too' "$(plan :3:build gone:1:x)" "refused: $home/actions-runner-gone-1 is not a folder. Move it away."

# The settings that the setup must refuse before it changes the host.
cp "$ROOT/setup-runner-linux.sh" "$ROOT/runner-groups.sh" "$TMP/"
setup_error() {
  local out status=0
  printf '%s\n' RUNNER_URL=https://github.com/o SCOPE=orgs/o RUNNER_PREFIX=box- LABELS=a "$1" >"$TMP/runner.conf"
  shift
  out=$(bash "$TMP/setup-runner-linux.sh" "$@" 2>&1 >/dev/null) || status=$?
  printf '%s %s' "$status" "${out%%$'\n'*}"
}
check 'refuses RUNNER_COUNT with GROUP lines' "$(setup_error $'RUNNER_COUNT=3\nGROUP=light:1:x')" \
  '1 runner.conf has RUNNER_COUNT and GROUP lines. Replace RUNNER_COUNT with GROUP=:3:<labels>'
check 'refuses a count argument with GROUP lines' "$(setup_error GROUP=light:1:x 4)" \
  '1 runner.conf has GROUP lines: change the counts there, not with an argument'
check 'names a bad GROUP line' "$(setup_error GROUP=light:x:y)" '1 runner.conf has a bad value: GROUP=light:x:y (bad count)'

# The checks of the setup before its first change. uname has no known answer, so
# the setup always stops there at the latest, also on a real Debian host.
mkdir -p "$TMP/early"
printf '#!/bin/bash\nexec "$@"\n' >"$TMP/early/sudo"
printf '#!/bin/bash\necho "u:x:1:1::%s:/bin/bash"\n' "$TMP/setup" >"$TMP/early/getent"
printf '#!/bin/bash\necho none\n' >"$TMP/early/uname"
chmod +x "$TMP/early/"*
home=$TMP/setup
agent() { folder "$1"; echo "{ \"agentName\": \"$2\" }" >"$home/actions-runner-$1/.runner"; }
early() { PATH="$TMP/early:$PATH" setup_error "$1"; }
agent 1 box-1; agent mine-1 another
case "$(early $'GROUP=:1:x\nGROUP=light:1:x')" in
  # The next check of the setup reads /etc/os-release, which macOS does not have.
  '1 Debian 13 required'|'1 Unsupported architecture: none'|'1 '*grep:*/etc/os-release*) last=yes ;;
  *) last=no ;;
esac
check 'the setup accepts a new group beside a foreign runner' "$last" yes
check 'the setup stops for a runner that must stay' "$(early GROUP=light:1:x)" \
  '1 runner.conf keeps none of the runners with no group. To keep them all, use GROUP=:1:<labels>. To remove them, run with REMOVE_UNNAMED=yes.'
agent 1 old-1
check 'the setup stops for a runner with another prefix' "$(early GROUP=:1:x)" \
  "1 $home/actions-runner-1/.runner has the runner name \"old-1\", not \"box-1\". Set RUNNER_PREFIX in runner.conf to the prefix of the present names."

# The watchdog with stand-ins for the commands of the host. box-1 is online with
# an old strike; box-2 and box-light-1 are offline.
mkdir -p "$TMP/bin" "$TMP/state"
for id in 1 2 light-1; do
  mkdir -p "$TMP/home/actions-runner-$id"
  echo "unit-$id" >"$TMP/home/actions-runner-$id/.service"
done
echo token >"$TMP/state/token"
printf '#!/bin/bash\nexit 0\n' | tee "$TMP/bin/flock" "$TMP/bin/logger" "$TMP/bin/timeout" >/dev/null
printf '#!/bin/bash\necho "$*" >>"%s/restarts"\n' "$TMP" >"$TMP/bin/systemctl"
cat >"$TMP/bin/curl" <<'CURL'
#!/bin/bash
echo '{"runners":[{"name":"box-1","status":"online","busy":false},{"name":"box-2","status":"offline","busy":false},{"name":"box-light-1","status":"offline","busy":false}]}'
echo 200
CURL
chmod +x "$TMP/bin/"*
sed -e "s|^STATE_DIR=.*|STATE_DIR=$TMP/state|" -e "s|/etc/github-runners.conf|$TMP/watchdog.conf|" "$ROOT/runner-watchdog.sh" >"$TMP/watchdog.sh"
# watch <settings line>: two passes; prints the restarts and the strikes after each.
watch() {
  rm -f "$TMP/state/"*.strikes "$TMP/restarts"
  echo 1 >"$TMP/state/box-1.strikes"
  printf 'SCOPE=orgs/o\nRUNNER_PREFIX=box-\n%s\nRUNNER_HOME=%q\n' "$1" "$TMP/home" >"$TMP/watchdog.conf"
  for _ in 1 2; do
    PATH="$TMP/bin:$PATH" bash "$TMP/watchdog.sh" || echo "exit $?"
    touch "$TMP/restarts"
    echo "[$(paste -sd, "$TMP/restarts")] $(cd "$TMP/state" && find . -name '*.strikes' | sort | paste -sd' ' -)"
  done
}
check 'the watchdog restarts each offline runner at its second strike' "$(watch "RUNNER_IDS='1 2 light-1'")" \
  $'[] ./box-2.strikes ./box-light-1.strikes\n[restart unit-2,restart unit-light-1] '
check 'the watchdog reads the settings of an older setup' "$(watch RUNNER_COUNT=2)" $'[] ./box-2.strikes\n[restart unit-2] '

if [ "$fails" -gt 0 ]; then echo "$fails failed"; exit 1; fi
echo 'All tests passed.'
