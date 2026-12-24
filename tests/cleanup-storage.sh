#!/usr/bin/env bash
# Regression test for cleanup-local.sh storage cleanup: runs it in a scratch HOME with a session
# id no process carries, so it only touches the scratch project.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
sid=00000000-test-$$-$RANDOM
mkdir -p "$t/home/.claude/projects"

# 1. project root is itself a venv (python -m venv .), not a git repo
p="$t/rootvenv"; mkdir -p "$p/.venv" "$p/web/node_modules/x"
echo keep >"$p/notes.txt"; echo 'home = /usr/bin' >"$p/pyvenv.cfg"; echo 'home = /usr/bin' >"$p/.venv/pyvenv.cfg"
HOME="$t/home" "$here/cleanup-local.sh" -s "$sid" "$p" >/dev/null 2>"$t/log1"
[[ -f $p/notes.txt ]] || { cat "$t/log1"; fail "project dir with a root pyvenv.cfg was deleted"; }
[[ ! -e $p/.venv && ! -e $p/web/node_modules ]] || fail "regenerable dirs under it were kept"

# 2. untracked nested git checkout whose root has pyvenv.cfg
p="$t/outer"; mkdir -p "$p/tool/.git" "$p/env"
git -C "$p" init -q; echo x >"$p/a"; git -C "$p" add a; git -C "$p" -c user.email=t@t -c user.name=t commit -qm a
echo 'home = /usr/bin' >"$p/tool/pyvenv.cfg"; echo work >"$p/tool/work.py"; echo 'home = /usr/bin' >"$p/env/pyvenv.cfg"
HOME="$t/home" "$here/cleanup-local.sh" -s "$sid" "$p" >/dev/null 2>"$t/log2"
[[ -f $p/tool/work.py ]] || { cat "$t/log2"; fail "nested checkout with a root pyvenv.cfg was deleted"; }
[[ ! -e $p/env ]] || fail "plain venv was kept"

# 3. subdir made with `python -m venv .` next to the user's own files, no .git anywhere
p="$t/sub"; mkdir -p "$p/tool/bin" "$p/tool/node_modules/x"
echo 'home = /usr/bin' >"$p/tool/pyvenv.cfg"; echo work >"$p/tool/work.py"
HOME="$t/home" "$here/cleanup-local.sh" -s "$sid" "$p" >/dev/null 2>"$t/log3"
[[ -f $p/tool/work.py ]] || { cat "$t/log3"; fail "user files beside a pyvenv.cfg were deleted"; }
[[ ! -e $p/tool/node_modules ]] || fail "regenerable dir inside a kept dir was kept"

# 4. a real venv is still recognised
p="$t/real"; mkdir -p "$p"; python3 -m venv "$p/myenv"
HOME="$t/home" "$here/cleanup-local.sh" -s "$sid" "$p" >/dev/null 2>"$t/log4"
[[ ! -e $p/myenv ]] || { cat "$t/log4"; fail "a real venv was kept"; }
echo PASS
