#!/bin/bash
# runner-groups.sh
#
# The runner groups of runner.conf. setup-runner-linux.sh sources this file; do
# not run it. The GROUP lines have the format of macos-runner-box. One
# difference: a group with no name can stand beside named groups, so a host
# can get a new group while its present runners keep their names.
#
#   - The group with no name: directory actions-runner-<n>, runner name <prefix><n>.
#   - A group G: directory actions-runner-G-<n>, runner name <prefix>G-<n>.
#   The runner "id" is the suffix of the directory: "3" or "gate-3".

# The functions set global variables for the caller.
# shellcheck disable=SC2034

trim() {
  local v=$1
  v=${v#"${v%%[![:space:]]*}"}
  printf '%s' "${v%"${v##*[![:space:]]}"}"
}

# read_group_lines <file>: sets GROUP_LINES to the values of the GROUP lines.
# The setup sources runner.conf, and a sourced file keeps only the last GROUP,
# so this reads the lines as data. A GROUP in another form (export GROUP=...)
# sets GROUP_ERROR and returns 1: a group that is not seen loses its runners.
read_group_lines() {
  local line value re_other='(^|[^A-Za-z0-9_])GROUP(\[[^]]*\])?\+?='
  GROUP_LINES=() GROUP_ERROR=''
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(trim "$line")
    case "$line" in \#*) continue ;; esac
    line=$(trim "${line%%[[:space:]]#*}")
    case "$line" in
      GROUP=*) ;;
      *)
        if [[ $line =~ $re_other ]]; then GROUP_ERROR="$line (start the line with GROUP=)"; return 1; fi
        continue ;;
    esac
    value=${line#GROUP=}
    value=${value#[\"\']}
    GROUP_LINES+=("${value%[\"\']}")
  done <"$1"
}

# merge_labels <list> <list>: one list without duplicates. GitHub ignores the case.
merge_labels() {
  local out='' seen=, label low
  local -a parts=()
  IFS=, read -ra parts <<<"$1,$2"
  for label in ${parts[@]+"${parts[@]}"}; do
    label=$(trim "$label")
    [ -n "$label" ] || continue
    low=$(tr '[:upper:]' '[:lower:]' <<<"$label")
    case "$seen" in *",$low,"*) continue ;; esac
    seen+="$low,"
    out+="${out:+,}$label"
  done
  printf '%s' "$out"
}

# build_wanted: reads GROUP_LINES (<name>:<count>:<labels>) and LABELS. Sets
# WANTED_IDS to the id of each runner that the groups want, and WANTED_LABELS
# to its labels. For a bad line, sets GROUP_ERROR and returns 1.
build_wanted() {
  local line name count labels rest names=' ' n
  local re_name='^[a-z][a-z0-9-]*$' re_count='^[1-9][0-9]{0,3}$'
  local re_labels='^[A-Za-z0-9_][A-Za-z0-9._-]*([[:space:]]*,[[:space:]]*[A-Za-z0-9_][A-Za-z0-9._-]*)*$'
  WANTED_IDS=() WANTED_LABELS=() GROUP_ERROR=''
  for line in ${GROUP_LINES[@]+"${GROUP_LINES[@]}"}; do
    case "$line" in
      *:*:*) ;;
      *) GROUP_ERROR="GROUP=$line (use GROUP=<name>:<count>:<labels>)"; return 1 ;;
    esac
    name=$(trim "${line%%:*}")
    rest=${line#*:}
    count=$(trim "${rest%%:*}")
    labels=$(trim "${rest#*:}")
    if [ "$labels" = - ]; then labels=''; fi
    if [ -n "$name" ] && ! [[ $name =~ $re_name ]]; then GROUP_ERROR="GROUP=$line (bad group name)"; return 1; fi
    case "$names" in *" ${name:--} "*) GROUP_ERROR="GROUP=$line (the name is used twice)"; return 1 ;; esac
    names+="${name:--} "
    if ! [[ $count =~ $re_count ]]; then GROUP_ERROR="GROUP=$line (bad count)"; return 1; fi
    if [ -n "$labels" ] && ! [[ $labels =~ $re_labels ]]; then GROUP_ERROR="GROUP=$line (bad labels)"; return 1; fi
    # shellcheck disable=SC2153  # runner.conf sets LABELS.
    labels=$(merge_labels "$LABELS" "$labels")
    for ((n = 1; n <= count; n++)); do
      WANTED_IDS+=("${name:+$name-}$n")
      WANTED_LABELS+=("$labels")
    done
  done
  [ "${#WANTED_IDS[@]}" -gt 0 ] || { GROUP_ERROR='no GROUP line'; return 1; }
}

is_wanted() {
  local id
  for id in "${WANTED_IDS[@]}"; do
    if [ "$id" = "$1" ]; then return 0; fi
  done
  return 1
}

# is_runner_id <suffix of a directory>
is_runner_id() {
  local re='^([a-z][a-z0-9-]*-)?[1-9][0-9]{0,8}$'
  [[ $1 =~ $re ]]
}

# The setup writes the id of a runner of a named group into this file in its
# folder. A runner with no such file is from somebody else.
MARKER=.runner-box-id

# plan_runners <runner home>: compares the runner folders with WANTED_IDS, and
# changes nothing. Sets EXTRAS to the ids of the runners to remove. If the
# setup must not go on, sets PLAN_ERROR and returns 1.
plan_runners() {
  local home=$1 dir id kept=0 highest=0
  EXTRAS=() PLAN_ERROR=''
  for id in "${WANTED_IDS[@]}"; do
    dir=$home/actions-runner-$id
    if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then continue; fi
    if [ ! -d "$dir" ]; then PLAN_ERROR="$dir is not a folder. Move it away."; return 1; fi
    if [[ $id == *[!0-9]* ]]; then
      if [ -L "$dir" ]; then PLAN_ERROR="$dir is a symlink. Move it away, or use another group name."; return 1; fi
      if [ "$(cat "$dir/$MARKER" 2>/dev/null)" = "$id" ]; then continue; fi
    elif [ -e "$dir/config.sh" ]; then
      if [ -f "$dir/.runner" ]; then kept=1; fi
      continue
    fi
    if [ -n "$(ls -A "$dir")" ]; then
      PLAN_ERROR="$dir is not from this script. Move it away, or use another group name."
      return 1
    fi
  done
  for dir in "$home"/actions-runner-*; do
    id=${dir##*/actions-runner-}
    if [ ! -d "$dir" ] || [ -L "$dir" ] || ! is_runner_id "$id"; then continue; fi
    if [[ $id == *[!0-9]* ]]; then
      if [ "$(cat "$dir/$MARKER" 2>/dev/null)" != "$id" ]; then continue; fi
    else
      if [ ! -e "$dir/config.sh" ]; then continue; fi
      if [ -f "$dir/.runner" ] && [ "$id" -gt "$highest" ]; then highest=$id; fi
    fi
    is_wanted "$id" || EXTRAS+=("$id")
  done
  if [ "$highest" -gt 0 ] && [ "$kept" = 0 ] && [ "${REMOVE_UNNAMED:-}" != yes ]; then
    PLAN_ERROR="runner.conf keeps none of the runners with no group. To keep them all, use GROUP=:$highest:<labels>. To remove them, run with REMOVE_UNNAMED=yes."
    return 1
  fi
}

# is_ours <id>: a runner that this setup manages, or is about to.
is_ours() {
  is_runner_id "$1" || return 1
  [[ $1 != *[!0-9]* ]] || is_wanted "$1"
}
