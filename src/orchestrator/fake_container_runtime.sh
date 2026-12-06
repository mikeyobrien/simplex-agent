#!/bin/bash
set -euo pipefail
root=$(dirname "$0")/fake-runtime
id=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
mkdir -p "$root"
printf '%s\n' "$1" >> "$root/requests"
if [[ -f "$root/offline" ]]; then exit 125; fi
case "$1" in
  create)
    [[ "$2" == --name && "$3" == simplex-*-dlg_1-1 ]]
    [[ "$4" == --network && "$5" == none && "$6" == --cap-drop && "$7" == ALL ]]
    [[ "$8" == --security-opt && "$9" == no-new-privileges && "${14}" == --pull && "${15}" == never && "${17}" == fake:image ]]
    grep -q 'boundary_prepare_intent' "$root/../state/delegations.jsonl"
    ! grep -q 'boundary_prepared' "$root/../state/delegations.jsonl"
    [[ ! -f "$root/status" ]]
    printf 'created\n' > "$root/status"
    printf '%s\n' "$id"
    ;;
  start)
    [[ "$2" == "$id" && -f "$root/status" ]]
    printf 'running\n' > "$root/status"
    ;;
  stop)
    [[ "$2" == --time && "$3" == 0 && "$4" == "$id" && -f "$root/status" ]]
    printf 'exited\n' > "$root/status"
    ;;
  inspect)
    [[ "$2" == --format && "$3" == '{{.State.Status}}' && "$4" == "$id" && -f "$root/status" ]] || exit 125
    cat "$root/status"
    ;;
  ps)
    if [[ -f "$root/status" ]]; then printf '%s\n' "$id"; fi
    ;;
  rm)
    [[ "$2" == --force && "$3" == "$id" ]]
    rm -f "$root/status"
    ;;
  exec)
    [[ "$2" == --workdir ]]
    cwd="$3"
    shift 3
    if [[ "$1" == --interactive ]]; then shift; fi
    [[ "$1" == "$id" && $(cat "$root/status") == running ]] || exit 125
    shift
    printf '%s %s\n' "$cwd" "$*" >> "$root/execs"
    if [[ "$cwd" == / && "$*" == 'mkdir -- /workspace' ]]; then
      mkdir "$root/workspace"
      exit
    fi
    [[ "$cwd" == /workspace || "$cwd" == /workspace/* ]]
    cd "$root$cwd"
    export FAKE_CONTAINER=inside
    if [[ "$*" == *'hang-for-disconnect'* ]]; then
      printf 'started\n' > "$root/hanging"
      exec sleep 30
    fi
    if [[ -f "$root/corrupt-patch" && "$*" == *'diff --cached --binary'* ]]; then
      printf 'not a Git patch\n'
      exit
    fi
    exec "$@"
    ;;
  *) exit 125 ;;
esac
