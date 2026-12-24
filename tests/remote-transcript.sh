#!/usr/bin/env bash
# Regression test: transferring a session whose transcript already exists on the remote keeps
# the remote's copy. No real host: ssh/scp are stubs that run the "remote" side locally with a
# scratch HOME; claude/tmux are stubs; the project is a scratch git repo (sync mode).
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail() { echo "FAIL: $*"; cat "$t/err" 2>/dev/null; exit 1; }
mkdir -p "$t/bin" "$t/lhome/.claude/projects" "$t/rhome/.local/bin" "$t/w"
cat >"$t/bin/ssh" <<'EOF'
#!/bin/bash
while [[ $# -gt 0 ]]; do case $1 in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done
shift
cd "$FAKE_RHOME" && HOME=$FAKE_RHOME exec /bin/bash -c "$*"
EOF
cat >"$t/bin/scp" <<'EOF'
#!/bin/bash
dst=${3#*:}; eval "dst=$dst"; cp "$2" "$dst"
EOF
printf '#!/bin/bash\necho "0.0.0 (stub)"\n' >"$t/bin/claude"
cp "$t/bin/claude" "$t/rhome/.local/bin/claude"
printf '#!/bin/bash\ncase "$*" in *capture-pane*) echo "esc to interrupt" ;; esac\n' >"$t/rhome/.local/bin/tmux"
chmod +x "$t/bin/"* "$t/rhome/.local/bin/"*
git init -q --bare "$t/w/origin.git"
git clone -q "$t/w/origin.git" "$t/w/proj" 2>/dev/null
cd "$t/w/proj"
echo a >a && git add a && git -c user.email=t@t -c user.name=t commit -qm a
git branch -q -M main && git push -q -u origin main 2>/dev/null
src=$(pwd -P)
sid=11111111-2222-3333-4444-555555555555
slug=$(printf %s "$src" | sed 's#[^A-Za-z0-9]#-#g')
mkdir -p "$t/lhome/.claude/projects/$slug" "$t/rhome/.claude/projects/$slug"
printf '{"cwd":"%s"}\n{"local":1}\n' "$src" >"$t/lhome/.claude/projects/$slug/$sid.jsonl"
printf '{"cwd":"%s"}\n{"remote":1}\n{"remote":2}\n' "$src" >"$t/rhome/.claude/projects/$slug/$sid.jsonl"
echo handoff >"$t/w/TRANSFER.md"
cd /tmp
rt=$t/rhome/.claude/projects/$slug/$sid.jsonl
run() {
  PATH="$t/bin:/usr/bin:/bin:/opt/homebrew/bin" FAKE_RHOME=$t/rhome HOME=$t/lhome CLAUDE_CODE_SESSION_ID= \
    "$here/transfer.sh" -H stubhost -N -s "$sid" "$src" "$t/w/TRANSFER.md" >"$t/out" 2>"$t/err" || fail "transfer.sh exited $?"
  grep -qx 'MODE=sync' "$t/out" || fail "expected sync mode"
  grep -q '"local":1' "$rt" || fail "local transcript not shipped"
}
run
cat "$rt".pre-transfer-* 2>/dev/null | grep -q '"remote":2' || fail "remote transcript turns were overwritten without a copy"
grep -q WARNING "$t/err" || fail "no warning about the kept copy"

# remote copy is an older prefix of the local one (pulled back, then continued here): no copy, no warning
rm -f "$rt".pre-transfer-*
printf '{"local":2}\n' >>"$t/lhome/.claude/projects/$slug/$sid.jsonl"
run
grep -q '"local":2' "$rt" || fail "longer local transcript not shipped"
! ls "$rt".pre-transfer-* >/dev/null 2>&1 || fail "kept a copy that loses nothing"
! grep -q 'WARNING.*jsonl' "$t/err" || fail "warned although nothing was lost"
echo PASS
