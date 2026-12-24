---
name: transfer
description: Use when user invokes /transfer (or says "offload this to mini", "move this task to the mac mini", "continue this on mini"). Aborts the current task locally, moves it to the Mac mini — by default by copying the project to the same absolute path plus this session's transcript and resuming the SAME conversation there (`claude --resume`), falling back to a fresh session seeded with a handoff prompt — inside tmux, wrapped in caffeinate, in auto permission mode, then frees this machine (the session's processes, temp files and regenerable storage) once the remote works. Invoking /transfer is the user's explicit authorization to copy the project and session transcript to the remote host and launch Claude there.
---

# Transfer — move the current task to another machine

Stop working here and continue the task on the Mac mini (`ssh mini`). By default the **same conversation** continues there: the project goes to the same absolute path, this session's transcript goes along, and the remote runs `claude --resume <session-id>`. The full history, memory and session id all travel, and the remote attaches to the **same** Remote Control entry (same `cse_…` id) — see step 6. The heavy lifting is `transfer.sh` next to this file. Your job is to stop cleanly, write the handoff, run the script, and report.

## Arguments

```
/transfer                    # move the task to mini (resume mode when possible), auto permission mode
/transfer <hint>             # extra focus/instructions for the remote session
/transfer --host <h>         # another ssh host (needs claude + tmux there)
/transfer --mode <m>         # remote --permission-mode (auto|acceptEdits|bypassPermissions|manual|plan)
/transfer --model <m>        # (-M) remote --model, e.g. opus / sonnet / fable or a full id (default: remote's own)
/transfer --effort <lvl>     # (-E) remote --effort: low|medium|high|xhigh|max (default: remote's own)
/transfer --inherit          # (-I) use THIS session's model and effort (-M local -E local); use it when the user says "inherit/继承本地的 model 和 effort"
/transfer --branch <b>       # (-B) sync mode: branch the remote checkout is fast-forwarded to (default: local current branch)
/transfer --copy             # (-C) fresh remote session from the handoff instead of resuming
/transfer --no-config        # (-N) skip the ~/.claude config sync
/transfer --config-only      # (-K) only sync ~/.claude on both machines, launch nothing
/transfer --force            # allow payload > 2 GiB
```

## Modes (the script picks; `MODE=` in its output says which)

| | resume (default) | sync (path exists remotely as a git checkout) | copy (fallback, or `-C`) |
|---|---|---|---|
| Remote path | same absolute path as here, created fresh | same absolute path, the remote's **own** checkout | `~/transfer/<name>-<ts>/` |
| Code | rsync of the working tree (incl. `.git`, uncommitted, untracked) | **no rsync**: tracked remote changes go to `wip/transfer-<ts>`, then `<branch>` is fast-forwarded to `origin/<branch>`; remote untracked files stay | rsync |
| Conversation | **same session**: `<id>.jsonl` + `<id>/` (subagents, tool-results) copied to the same `~/.claude/projects/<slug>/`, then `claude --resume <id>` | same as resume | new session; first prompt is the full handoff |
| Memory | travels with the config repo (below); without it, only files missing on the remote are copied | same as resume | copied to the new slug (best effort) |
| First prompt | short preamble telling it that it moved and to read `.transfer/TRANSFER.md` | same, plus the synced branch and any wip branch | the handoff itself |
| Needs | session cwd is the source dir or inside it (no symlinks); the path does **not** exist on the remote yet and can be created | same session-cwd rule; remote `origin` is the same repo (ssh/https forms match); `origin/<branch>` exists; the fast-forward is clean | nothing |

Resume and sync need the identical path because Claude Code finds sessions by the project slug derived from the cwd, and the transcript is full of absolute paths that must stay valid. The script never rsyncs into an existing remote directory. When the path exists and is a checkout of the same repo, it uses sync mode; otherwise it falls back to copy mode and prints the reason in `REASON=`. Don't delete a remote directory yourself.

**Sync mode ships only what is pushed.** Local uncommitted changes (`LOCAL_DIRTY=1`) and unpushed commits (`LOCAL_AHEAD>0`) stay here. If they matter, commit and push them (only when the user allowed pushing), or use `-C`. If the remote branch has diverged or untracked files block the fast-forward, the script stops before launching anything; report the error rather than forcing it.

The remote copy stays where it is so the user can keep working there. Locally, once the remote works, step 6 frees what this session holds on this machine with `cleanup-local.sh`: its processes (memory), its temp files, and regenerable storage in the project. The project's own files and the transcript stay as the fallback and the PULLBACK target.

## Config sync (CLAUDE.md, settings + hooks, rules, skills, memory)

`~/.claude` on each machine is a checkout of the private repo `StevenLi-phoenix/claude-config`. Its `.gitignore` is an allowlist: `CLAUDE.md`, `settings.json` (hooks included), `rules/`, `reference/`, `scripts/`, `skills/` (minus claude.ai-managed `synced/`), `mods/`, `agents/`, `commands/` and `projects/*/memory/`. Sessions, history, caches, plugin installs, backups and anything credential-like (`credentials/`, `.env`, `*.key`, `*.pem`, `secrets*`) stay out. Skills and mods that are their own git repos are listed in `~/.claude/.repos` and cloned or fast-forwarded separately.

Before the transcript is copied, the script runs `~/.claude/scripts/claude-config-sync.sh` here and then on the remote: commit local changes, scan them for secret-looking strings (known false positives in `~/.claude/.secretscan-allow`), `pull --rebase`, push, update the nested repos. A secret hit or a rebase conflict stops the transfer before anything launches: show the user the message and resolve it with them. Installed plugins are not synced (Claude Code manages `~/.claude/plugins`); the script reports differences, and hook paths from `settings.json` that are missing on the remote. `-K` runs just this sync; `-N` skips it.

Don't use rsync `--update` on macOS: the bundled openrsync ignores it and overwrites newer files.

## Sequence

### 1. Abort locally
- Make **no further progress** on the task. Don't finish "just one more step".
- Stop background work **this session started on this machine**: Monitor watchers, local `ssh ... tail -F` follows, background Bash, its own agents (TaskStop; it is a deferred tool, load it with ToolSearch first; kill only PIDs you launched, after checking the command line). Never touch other sessions' processes.
- **Services that run on another host and are the task's subject stay up** (a game server, a training job, a systemd unit on a GPU box). They are not "local background work": stopping them would undo the task. Record each in the handoff (host, unit or container name, how to check it, how to stop it) and say that the monitors you just stopped must be re-armed on the remote.
- **Work running on this machine that the task depends on moves with it; nothing stays behind.** After a successful transfer, step 6 stops every process this session started here, detached ones included (runners, ssh tunnels, VMs and containers, dev servers, caffeinate). The handoff lists each one the task still needs, with the exact command to start it on the remote. The remote must reach every host, port and credential the task uses; when it can't, the transfer would leave the task dead, so tell the user and don't ship.
- Do not commit, stash or reset locally **as part of the transfer**, and clean nothing before the remote works. The rsync ships the working tree as it is, and until step 6 the local copy is the fallback. (Committing finished work earlier in the session is normal.)

### 2. Pick the source dir
The project root the task is in: `git rev-parse --show-toplevel` from the cwd, else the cwd. If that's `$HOME` or `/`, stop and ask which directory to ship.

**Check the session cwd before choosing.** Resume and sync need the session's *starting* directory (the first `cwd` in the transcript, not the "Primary working directory" that environment updates show later) to be the source dir or inside it. If the task lives in a subdirectory or clone of the start directory (typical for sessions started in `/tmp/<x>` that then clone a repo), shipping the project root can only give copy mode and the conversation is lost. Decide on purpose: either ship the session cwd itself (resume keeps the history; the path must not exist on the remote), or accept copy mode and say so in the report. The dry run prints this as `REASON=`.

### 3. Probe
```bash
~/.claude/skills/transfer/transfer.sh -n [-H host] [-M model] [-E effort | -I] [-m mode] [-B branch] [-C] <src_dir>
```
Probe with the final flags: the `src=... model=... effort=...` log line shows what will launch (`-I` resolves to concrete values there; check them). A dry run that sends nothing. It prints `MODE=resume|sync|copy`, `REASON=` (when it falls back), the sizes, and the remote dest. The session id defaults to `$CLAUDE_CODE_SESSION_ID`, which the Bash tool environment provides. Pass `-s <id>` only to move a different session. It also previews the local cleanup (`cleanup-local.sh -n`): the processes, temp files and regenerable dirs step 6 will free. Every listed process the task still needs goes into the handoff with its restart command on the remote.

### 4. Write the handoff
Write `<scratchpad>/TRANSFER.md` (scratchpad dir from the system prompt; else `/tmp`). Never put secret values in it (`.env` files ship via rsync without being read).

- **Resume/sync mode:** the remote session already has the whole conversation, so keep it short. Cover only what the history can't tell it:

  ```
  # Transfer: <brief title>

  ## Moved
  From <local host>:<path> at <date/time> to <remote host>, same path, same session.

  ## What differs on the remote
  <runtime versions that differ, missing deps (node_modules/.venv were not copied → recreate), network/quotas, anything machine-specific you noticed during the probe>

  ## Still running elsewhere / monitors to re-arm
  <services on other hosts (host, unit/container, check and stop commands); the watchers stopped here and the local processes the cleanup stops (runners, tunnels, VMs), each with the exact command to start it on the remote>

  ## Next steps
  <prioritized, concrete; where the conversation left off>

  ## Rules there
  - Don't run /transfer again from the remote.
  - Don't push, deploy or touch other machines unless the conversation already asked for it. Commit on a branch when done; the user pulls it back.

  ## User's extra instructions
  <the /transfer <hint>, if any>
  ```

- **Copy mode:** the remote session has **zero** history, so this file is its whole world. Use the full structure: Origin, Goal (quote the user's request, and every later user message that changed it), Done so far, Current state (incl. the last error verbatim), What is running where (hosts, units, ports, how to check/stop, expiry timers such as an auto-suspend deferral), Monitors to re-arm (exact commands), Tried and failed, Open decisions (what the user was asked and has not answered), Next steps, Remote environment notes (versions, PATH, which hosts it can reach and how), User's extra instructions. State which copy is the source of truth for the code and how changes get deployed. Be specific: absolute paths, exact commands, decisions and their reasons. Durable facts from this project's memory (`~/.claude/projects/<slug>/memory/`) are copied to the new path's project dir on a best-effort basis, but restate the important ones.

### 5. Ship and launch
```bash
~/.claude/skills/transfer/transfer.sh [-H host] [-m mode] [-M model] [-E effort | -I] [-B branch] [-C] [-f] <src_dir> <scratchpad>/TRANSFER.md
```
The script:
- probes the remote (read-only), picks the mode, and checks the payload size (2 GiB guard) and remote disk (payload + 5 GiB)
- `rsync -a` the project, excluding regenerable dirs (.venv, venv, node_modules, __pycache__, lint/test caches, .next, DerivedData, .DS_Store). `.git` and uncommitted/untracked work go along
- puts TRANSFER.md, PROMPT.md, run.sh, id, mode, session and the ship-time git HEAD (`base`) in `<dest>/.transfer/`, and adds `.transfer/` to `.git/info/exclude`
- copies the session last, so it holds the most context: `<id>.jsonl`, `<id>/`, `memory/` (with `--update`, so newer remote memory files are never overwritten), plus the per-session tmp dir (scratchpad, task outputs) when the remote uid matches
- starts tmux session `transfer-<name>-<ts>` on its own tmux server (`tmux -L <SESSION>`, so every remote tmux command for it needs `-L <SESSION>`) running `caffeinate -ims claude [--resume <id>] --permission-mode <mode> "<PROMPT.md>"`. The shell stays open after claude exits
- answers the folder-trust dialog (and the bypass warning only when mode is bypassPermissions), then waits until claude is up and its first request has not failed with a login error
- prints `HOST= MODE= [REASON=] DEST= SESSION= [SESSION_ID=] BYTES= STATE= ATTACH= CLEANUP= [PULLBACK=]` on stdout

`STATE`:
- `running`: good.
- `needs-login`: test auth over ssh first (`claude -p "reply ok"`). If that works, the pane's process just started before the login: `/exit` it and relaunch `<DEST>/.transfer/run.sh` in a fresh pane. If it fails too, tell the user to run `claude` once on the remote and `/login`, then relaunch. Either way this session stays alive and nothing is reported as done.
- `exited` or `unknown`: capture the pane (`tmux -L <SESSION> capture-pane -p -S -100 -t <SESSION>`), diagnose, fix, and relaunch. Don't report success.

### 6. Report and stop
Brief, in the user's language:
- the mode (and `REASON` if it fell back), the remote dir, the tmux session, and `STATE`
- attach: the `ATTACH` line (detach with `Ctrl-b d`). In resume mode the user can also follow through Remote Control, but the RC list shows **one** entry (same title, same `cse_…` id) that both machines' processes are bridged to, and the local one keeps answering it. The local session ends itself at the end of this step, so the RC entry is driven by the remote only. Verify with `jq '.replBridgePlaceholders' ~/.claude.json` on both ends (same cse id, different pids). On the remote, `/rc` in the autocomplete reads "Disconnect Remote Control" when it is already connected, so don't press Enter there.
- getting work back: `git fetch <host>:<DEST> <branch>:<branch>` once the remote commits. In resume mode, the `PULLBACK` line brings the remote transcript and memory back, so the conversation can later be resumed here.
- what the cleanup freed (below): processes stopped and MiB of memory, temp and storage, from its summary line
- the local working tree keeps its files; only regenerable dirs are gone. **This session stops here**: both machines now hold the same session id, so going on locally would fork it.

**Free this machine before the report.** Only when `STATE=running` and the pane check below passes, run the `CLEANUP` line. Add `-p <path>` for every temp file or dir this session created outside the project (clones and downloads in `/tmp`, build outputs, extracted archives); under the temp dirs they are deleted, elsewhere they go to the Trash. Add `-k` only when the user keeps working in the local tree and needs its installed deps. The script stops every process carrying this session's id (VMs through colima/limactl first, then SIGTERM, SIGKILL after 15 s), deletes the per-session tmp dir once claude has exited, and deletes the project's regenerable dirs (dirs that are only a venv, node_modules, `__pycache__`, caches) unless they hold tracked files. It prints `PROCS= RSS_MB= TMP_MB= STORAGE_MB=`; a `WARNING: still alive` line means something survived SIGKILL: name it in the report.

**Then end this session with `/suicide now`** (Skill `suicide`, args `now`; step 1 and the cleanup already stopped the background work, and `now` skips `/end`'s local commits, which a transfer must not make). Do it only when `STATE=running` and the pane shows the remote actually working on the prompt: capture it once more (`tmux -L <SESSION> capture-pane -p -t <SESSION> -S -15`) and make sure there is no `Login expired` or `Not logged in`. The report above is the recap. Add `- Exit: /suicide now → this session's claude process`, and make the kill script the last tool call of the turn. When the remote is not working, keep this session alive as the fallback, report what failed, and don't call `/suicide`.

## When this session stays alive after a transfer
Normally step 6 ends this session. It stays when the remote failed, or when the user resumed it here afterwards. Then the user may keep typing here. Don't do the task here; relay it, so two sessions never edit the same code.
- Put the remote session's instruction in a file and paste it into its tmux pane (a one-line `send-keys` mangles long text):
  `scp msg.txt <host>:/tmp/msg.txt && ssh <host> 'export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; T="tmux -L <SESSION>"; $T load-buffer -b relay /tmp/msg.txt && $T paste-buffer -b relay -t <SESSION> && sleep 1 && $T send-keys -t <SESSION> Enter'`
  Quote the user's words, say what you already verified, and what the remote owns now. Check the pane afterwards (`tmux -L <SESSION> capture-pane -p -t <SESSION> -S -15`): a busy session queues the message and reads it after its current step.
- Work that was finished here after the handoff goes over as a patch, not as files: commit it locally, `git format-patch -1 --stdout > x.patch`, `scp` it, and tell the remote to `git am --3way x.patch`.
- Small read-only checks here are fine (probing a service, reading docs, testing a hypothesis in an isolated sandbox). Anything that changes the shared target, or the code the remote is editing, goes through the remote.

## Gotchas
- The last tool call before the copy (the transfer itself) shows as `Interrupted` in the resumed remote session. The preamble tells it this is expected.
- Claude's trust and bypass dialogs list "No, exit" first and can default to it, so a plain Enter exits. The script sends Down+Enter once per dialog.
- Non-interactive ssh on the mini lacks `~/.local/bin` and `/opt/homebrew/bin` in PATH. The script prefixes them on every remote command.
- macOS ships openrsync (2.6.9-compatible): there's no `--protect-args`, so remote paths are passed through `printf %q`. `/bin/bash` is 3.2, and the script stays compatible with it.
- A tool call the user rejects mid-run may already have executed. Check `tmux -L <SESSION> ls` on the remote before assuming nothing launched.
- A long-lived tmux server (the default socket, started weeks ago) keeps the security context it was started in, and claude inside it can fail to refresh OAuth (`Login expired`, `OAuth session expired and could not be refreshed`) while `claude -p` over ssh works. Transfers made before 1.5.0 run on that default server: relaunch them on their own socket (`tmux -L <SESSION> new -d -s <SESSION> <DEST>/.transfer/run.sh`).
- Remote commands go through the remote login shell, which is zsh on the mini: a word starting with `=` (`echo ====`) is an equals expansion that aborts the whole command line. Quote it or leave it out.
- `-I` reads the model from the transcript and the effort from `settings.json` (`modelSettings.<model>.effortLevel`, else `effortLevel`). An effort changed with `/effort` for this session only is not in the file; pass `-E` then.
- A reply to the user right after the transfer should state the resolved model/effort, the mode and why, and which services keep running on which host.
- Old copy-mode leftovers under `~/transfer/` on the mini are not cleaned automatically any more. List them with `ssh mini 'du -sh ~/transfer/*'` and remove them by hand when the user asks.
