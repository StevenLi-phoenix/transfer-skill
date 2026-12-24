#!/usr/bin/env bash
# cleanup-local.sh — free what a transferred session leaves on this machine: its processes
# (memory), its temp files, and regenerable storage in the project. Run it only after the
# remote session is confirmed working; a failed transfer keeps everything local as the fallback.
# The project working tree and the session transcript stay (fallback + PULLBACK target).
#
# usage: cleanup-local.sh [-n] [-k] [-s session_id] [-p path]... <src_dir>
#   -n       dry run: list what would be stopped or removed, change nothing
#   -k       keep the regenerable dirs in src_dir (.venv, node_modules, caches)
#   -s id    session whose processes and temp dir to clean (default: $CLAUDE_CODE_SESSION_ID)
#   -p path  extra temp file/dir this session created (repeatable). Under /tmp, /private/tmp or
#            $TMPDIR it is deleted for good; anywhere else it goes to the Trash.
#
# What counts as this session's
#   processes: every process of this user whose exec-time environment carries
#     CLAUDE_CODE_SESSION_ID=<id>, i.e. everything started through the session's Bash tool and
#     its descendants, also after they were detached (nohup/setsid, reparented to launchd):
#     background tasks, runners, ssh tunnels, tmux servers, dev servers, caffeinate, VMs.
#     claude itself and its MCP servers don't carry the variable. This script, its ancestors
#     and its children are skipped. Lima/colima VMs are shut down with colima/limactl first;
#     the rest gets SIGTERM, then SIGKILL after 15 s.
#   temp: the per-session dir /private/tmp/claude-<uid>/<slug>/<id> (scratchpad, task outputs)
#     plus every -p path. The session dir is removed by a detached waiter once the claude
#     process has exited, so the rest of the turn (the /suicide call) still has it.
#   storage: regenerable dirs inside src_dir that contain no git-tracked files: Python venvs
#     (found by pyvenv.cfg, any name), node_modules, __pycache__, lint/test caches, .next,
#     DerivedData. A pyvenv.cfg dir that also holds other files is kept.
# Summary on stdout: PROCS= RSS_MB= TMP_MB= STORAGE_MB= (DRY=1 on a dry run); details on stderr.
set -euo pipefail

DRY=0
KEEP=0
SID=${CLAUDE_CODE_SESSION_ID:-}
EXTRA=()
log() { printf '[cleanup %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
usage() { sed -n '7,13p' "$0" >&2; exit 2; }

while getopts "nks:p:" o; do
  case $o in
    n) DRY=1 ;;
    k) KEEP=1 ;;
    s) SID=$OPTARG ;;
    p) EXTRA+=("$OPTARG") ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -eq 1 ]] || usage
[[ -n $SID ]] || die "no session id (run inside Claude Code or pass -s)"
[[ $SID =~ ^[A-Za-z0-9-]+$ ]] || die "bad session id: $SID"
SRC=$(cd "$1" && pwd -P)
[[ $SRC != "$HOME" && $SRC != / ]] || die "refusing to treat $SRC as a project dir"
UID_=$(id -u)
kb_of() { du -sk "$@" 2>/dev/null | awk '{s+=$1} END {print s+0}'; }

# --- processes --------------------------------------------------------------------------------
parent_of() { ps -o ppid= -p "$1" 2>/dev/null | tr -d ' ' || true; }
is_claude() {
  local comm cmd
  comm=$(ps -o comm= -p "$1" 2>/dev/null) || return 1
  cmd=$(ps -o command= -p "$1" 2>/dev/null) || return 1
  [[ ${comm##*/} == claude || $comm == */claude/versions/* || $cmd == *@anthropic-ai/claude-code/cli.js* ]]
}
# Skip this script's ancestors and everything under the shell that runs this tool call
# (the ancestor whose parent is claude; else our parent): siblings in the calling pipeline too.
SKIP=" $$ "
CLAUDE_PID=""
CALLER=$PPID
prev=$$
p=$$
while :; do
  p=$(parent_of "$p")
  [[ -n $p && $p -gt 1 ]] || break
  SKIP+="$p "
  if [[ -z $CLAUDE_PID ]] && is_claude "$p"; then CLAUDE_PID=$p CALLER=$prev; fi
  prev=$p
done
in_this_call() { # $1 pid: true if it runs under the calling shell
  local q=$1
  while [[ -n $q && $q -gt 1 ]]; do
    [[ $q == "$CALLER" ]] && return 0
    q=$(parent_of "$q")
  done
  return 1
}

PIDS=()
VMS=()
RSS_KB=0
while read -r pid rss; do
  [[ $SKIP == *" $pid "* ]] && continue
  in_this_call "$pid" && continue
  cmd=$(ps -o command= -p "$pid" 2>/dev/null | cut -c1-160) || continue
  PIDS+=("$pid")
  RSS_KB=$((RSS_KB + rss))
  log "process $pid ($((rss / 1024)) MiB): $cmd"
  if [[ $cmd == *"limactl hostagent"* ]]; then
    inst=$(sed -nE 's#.*/_lima/([^/]+)/ha\.pid.*#\1#p' <<<"$cmd")
    [[ -n $inst ]] && VMS+=("$inst")
  fi
done < <(ps -axwwE -o pid=,rss=,command= | awk -v k="CLAUDE_CODE_SESSION_ID=$SID" \
  'index($0, " " k " ") || substr($0, length($0) - length(k)) == " " k {print $1, $2}')
# a VM's memory sits in the Virtualization/qemu process, which does not inherit the env
for inst in ${VMS[@]+"${VMS[@]}"}; do
  vm_kb=$(ps -axo rss=,command= | awk '/Virtualization.VirtualMachine|qemu-system/ {s+=$1} END {print s+0}')
  log "VM $inst (whole-VM RSS ~$((vm_kb / 1024)) MiB) will be shut down"
  RSS_KB=$((RSS_KB + vm_kb))
done

if ((DRY == 0)); then
  for inst in ${VMS[@]+"${VMS[@]}"}; do
    if [[ $inst == colima ]] && command -v colima >/dev/null; then
      colima stop >&2 || log "colima stop failed; its processes get SIGTERM below"
    elif [[ $inst == colima-* ]] && command -v colima >/dev/null; then
      colima stop -p "${inst#colima-}" >&2 || log "colima stop -p ${inst#colima-} failed"
    elif command -v limactl >/dev/null; then
      limactl stop "$inst" >&2 || log "limactl stop $inst failed"
    fi
  done
  alive() { local a=() x; for x in "$@"; do kill -0 "$x" 2>/dev/null && a+=("$x"); done; echo ${a[@]+"${a[@]}"}; }
  left=$(alive ${PIDS[@]+"${PIDS[@]}"})
  if [[ -n $left ]]; then
    kill -TERM $left 2>/dev/null || true
    for _ in $(seq 1 15); do
      left=$(alive $left)
      [[ -z $left ]] && break
      sleep 1
    done
    if [[ -n $left ]]; then
      log "SIGKILL after 15 s: $left"
      kill -KILL $left 2>/dev/null || true
      sleep 1
      left=$(alive $left)
    fi
  fi
  if [[ -n $left ]]; then log "WARNING: still alive: $left"; fi
fi

# --- temp files -----------------------------------------------------------------------------
SLUG_DIR=$(dirname "$(find "$HOME/.claude/projects" -maxdepth 2 -name "$SID.jsonl" -print 2>/dev/null | head -1)")
SESSION_TMP="/private/tmp/claude-$UID_/$(basename "$SLUG_DIR")/$SID"
TMP_KB=0
if [[ -d $SESSION_TMP && $SLUG_DIR != . ]]; then
  TMP_KB=$(kb_of "$SESSION_TMP")
  log "session tmp $SESSION_TMP ($((TMP_KB / 1024)) MiB): removed after claude (pid ${CLAUDE_PID:-none}) exits"
  if ((DRY == 0)); then
    if [[ -n $CLAUDE_PID ]]; then
      # detached waiter: up to 30 min for claude to exit, then delete the literal path.
      # Started without the session id so a later cleanup run doesn't count it as a leftover.
      env -u CLAUDE_CODE_SESSION_ID nohup /bin/bash -c 'for _ in $(seq 1 900); do kill -0 "$1" 2>/dev/null || break; sleep 2; done
        kill -0 "$1" 2>/dev/null || rm -rf -- "$2"' _ "$CLAUDE_PID" "$SESSION_TMP" >/dev/null 2>&1 &
      disown || true
    else
      rm -rf -- "$SESSION_TMP"
    fi
  fi
fi
TMPROOT=$(cd "${TMPDIR:-/tmp}" && pwd -P)
for x in ${EXTRA[@]+"${EXTRA[@]}"}; do
  [[ -e $x ]] || { log "skip -p $x: missing"; continue; }
  ap=$(cd "$(dirname "$x")" && pwd -P)/$(basename "$x")
  [[ $ap == "$SRC" || $SRC == "$ap"/* || $ap == "$HOME" || $ap == / ]] && { log "skip -p $ap: contains the project or home"; continue; }
  kb=$(kb_of "$ap")
  TMP_KB=$((TMP_KB + kb))
  if [[ $ap == /private/tmp/* || $ap == "$TMPROOT"/* ]]; then
    log "temp $ap ($((kb / 1024)) MiB): delete"
    ((DRY)) || rm -rf -- "$ap"
  else
    log "temp $ap ($((kb / 1024)) MiB): to Trash (outside the temp dirs)"
    ((DRY)) || /usr/bin/trash "$ap"
  fi
done

# --- regenerable storage in the project -------------------------------------------------------
# Python venvs are found by pyvenv.cfg (any name: .venv, venv, .venv-foo, env); the rest by name.
STORAGE_KB=0
if ((KEEP == 0)); then
  IS_GIT=0
  git -C "$SRC" rev-parse --git-dir >/dev/null 2>&1 && IS_GIT=1
  PYC=()
  # `python -m venv .` puts pyvenv.cfg next to the user's own files, so the marker alone does not
  # make a dir disposable: delete it only when everything at its top level belongs to a venv.
  only_venv() {
    local d x
    while IFS= read -r d; do
      x=$(find "$d" -mindepth 1 -maxdepth 1 | sed 's#.*/##' \
        | grep -vxE 'pyvenv\.cfg|bin|lib|lib64|include|share|etc|man|Scripts|Lib|Include|\.gitignore|\.lock|CACHEDIR\.TAG|\.DS_Store' | head -1 || true)
      if [[ $d == "$SRC" || -n $x ]]; then log "keep $d: has pyvenv.cfg but is not just a venv${x:+ (holds $x)}"; continue; fi
      printf '%s\n' "$d"
    done
  }
  while IFS= read -r d; do
    # __pycache__ is never worth a per-dir git/du call: batched below
    if [[ $(basename "$d") == __pycache__ ]]; then PYC+=("$d"); continue; fi
    if ((IS_GIT)) && [[ -n $(git -C "$SRC" ls-files -- "$d" 2>/dev/null | head -1) ]]; then
      log "keep $d: holds tracked files"
      continue
    fi
    kb=$(kb_of "$d")
    STORAGE_KB=$((STORAGE_KB + kb))
    log "regenerable $d ($((kb / 1024)) MiB): delete"
    ((DRY)) || rm -rf -- "$d"
  done < <({
    find "$SRC" -maxdepth 5 -name .git -prune -o -name pyvenv.cfg -type f -print 2>/dev/null | sed 's#/pyvenv.cfg$##' | only_venv
    find "$SRC" -name .git -prune -o -type d \( -name node_modules -o -name __pycache__ -o -name .pytest_cache \
      -o -name .mypy_cache -o -name .ruff_cache -o -name .next -o -name DerivedData \) -prune -print 2>/dev/null
  } | sort -u | awk 'NR == 1 || index($0, last "/") != 1 {print; last = $0}')
  if ((${#PYC[@]})); then
    kb=$(printf '%s\0' "${PYC[@]}" | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {print s+0}')
    STORAGE_KB=$((STORAGE_KB + kb))
    log "regenerable __pycache__ x${#PYC[@]} ($((kb / 1024)) MiB): delete"
    ((DRY)) || printf '%s\0' "${PYC[@]}" | xargs -0 rm -rf --
  fi
fi

if ((DRY)); then echo "DRY=1"; fi
echo "PROCS=${#PIDS[@]}"
echo "RSS_MB=$((RSS_KB / 1024))"
echo "TMP_MB=$((TMP_KB / 1024))"
echo "STORAGE_MB=$((STORAGE_KB / 1024))"
