# AI Context on the server (the main copy since 2026-11-23)

The Markdown notes that make up Mark's **AI Context** live here, as plain
folders on this server with local git history. AI assistants reach them through
[basic-memory](https://github.com/basicmachines-co/basic-memory) (AGPL-3.0),
read **and write**, behind the Notes connector's Google OAuth (claude.ai,
https://knowledge.markcheli.com/mcp in MCheli/knowledge; homelab-mcp's `notes_*`
until the per-app MCP split, Tasks #315) or, for Claude
Code sessions on the Mac mini, the LAN vhost; Mark reaches them from his Mac and
iPhone through Obsidian Sync's official headless client. The Seafile library
"AI Context" is a **backup** that this server pushes to every 30 minutes and
that nothing writes to any more.

Cut-over done 2026-11-23 (trial since the same morning, side by side with
Seafile). Before it, the folders were a mirror pulled from Seafile.

```
                 claude.ai ──OAuth──▶ knowledge /mcp ──in-cluster─▶ basic-memory ──rw──▶ $AI_CONTEXT_NOTES_DIR  (MAIN vault, git, auto-commit */15, pushed to MCheli/notes)
   Mac mini sessions ──LAN vhost memory.ops (192.168.1.161 only)──▶    │                        ▲
                                                                        │          obsidian-sync-notes (Obsidian Sync, E2E, bidirectional: Mark's devices)
   house-transcriber ──bind mount /output──────────────────────────────────────▶ $AI_CONTEXT_RAW_DIR  (RAW vault, git, auto-commit */15, local only)
                                                                                   ▲
                                                                     obsidian-sync-raw (Obsidian Sync, E2E)
   both vaults ──seafile-backup-push.py (rw library token, */30, never deletes)──▶ Seafile "AI Context" (backup; 04-work and 05-raw/work-laptop are never pushed)
   Seafile 05-raw/work-laptop ──seafile-pull.py (read-only token, daily 04:20)──▶ /data/ai-context/work-laptop  (no git, no Obsidian Sync; knowledge /raw-work:ro)
```

Everything personal (the notes, the tokens, the compose `.env`) lives outside
the repo checkout. This directory only holds the generic service definitions;
`scripts/ai-context/` holds the generic scripts.

## Layout on the host

| Path (defaults from `.env.example`) | What |
| --- | --- |
| `/data/ai-context/notes` | MAIN vault: `README.md`, `01-about-me/`, `02-systems/`, `03-diary/`, `templates/` |
| `/data/ai-context/raw` | RAW vault: what used to be `05-raw/` (`house-transcripts/`, `iphone-health/`, `mac-mini/`, `whole-foods/`; work-laptop excluded) |
| `/data/ai-context/work-laptop` | server copy of Seafile `05-raw/work-laptop` (since 2026-11-24, Mark's decision): read only by the knowledge app's owner-only Raw area; outside both vaults, so no git, no Obsidian Sync, no backup push |
| `/data/ai-context/state/seafile-push/` | backup push state (`notes.json`, `raw.json`: size/mtime/sha256 per file as last uploaded) |
| `/data/ai-context/state/seafile-pull/` | the old pull's state (kept for a roll-back) |
| `/data/ai-context/state/seafile-pull-work/` | the work-laptop pull's state and lock (mode 700) |
| `/data/ai-context/state/basic-memory/` | basic-memory `config/config.json`, `.bmignore`, SQLite index, log |
| `/data/ai-context/state/obsidian-notes/`, `obsidian-raw/` | headless client login/session state |
| `/data/ai-context/.secrets/seafile-rw-token` | read-write library token for the backup push (mode 600; the same token house-transcriber used for its Seafile writes) |
| `/data/ai-context/.secrets/seafile-token` | the read-only library token: the old pull (kept for a roll-back) and the daily work-laptop pull |
| `/data/ai-context/push-config.json`, `pull-config.json`, `pull-work-config.json` | which folders go where (see each script's docstring) |
| `/data/ai-context/bin/` | copies of the scripts that cron runs |
| `/data/ai-context/logs/` | cron logs |

## Services (k3s since 2026-12-07; `docker-compose.yml` here is the rollback)

basic-memory and both Obsidian Sync clients run in k3s (MCheli/homelab-k8s
`apps/basic-memory`, NodePort 30140, and `apps/obsidian-sync`, namespaces
`obsidian-sync-notes` / `obsidian-sync-raw`), mounting the same host folders
with `hostPath`; nothing was copied. Each is a single writer (`Recreate`; the
Argo CD Applications ignore `replicas`, so a `kubectl scale` sticks). Details,
NetworkPolicy and the cutover log: homelab-k8s `docs/runbook.md` "AI Context
notes stack".

```bash
make k8s-status                                   # Deployments incl. basic-memory, obsidian-sync-*
make k8s-logs a=basic-memory                      # or a=obsidian-sync-notes / obsidian-sync-raw
make k8s-restart a=basic-memory
ssh 83rr-poweredge 'kubectl -n basic-memory exec deploy/basic-memory -- basic-memory status'
```

The compose file keeps all three services under profile `legacy-k8s-moved`
(never alongside their pods). It is still where the one-off Obsidian setup
commands run (below; they write the login into the host folder the pods
mount) and where the obsidian-headless image is built (then imported into
k3s: homelab-k8s `docs/runbook.md` "Locally built images").

### Roll-back to Compose

```bash
cd ~/83rr-poweredge
make k8s-rollback a=basic-memory           # pod to 0, then the Compose container
make k8s-rollback a=obsidian-sync-notes    # and obsidian-sync-raw
# then point the clients back at http://basic-memory:8000:
#   production.conf memory.ops backend, docker-compose.yml KNOWLEDGE_BASIC_MEMORY_URL /
#   (only if knowledge is back in Compose too; pods can't use the Docker name),
#   and drop BM_URL from the recent-ai-changes cron line.
```

The index as of the cutover is kept in
`/data/ai-context/state/basic-memory.pre-k3s-2026-12-07/` (666 MB, taken with
the container stopped); the live index is the same host folder either way.

### basic-memory (MCP, read-write on the real vault)

- Image pinned by digest (1.0.0). The MAIN vault is mounted **read-write** at
  `/notes`; one project (`main`), MCP server started with `--project main`.
  Index/config on the host under `state/basic-memory`.
- It is the only path for AI writes to the notes (Mark's decision, 2026-11-23):
  `bm_write`/`bm_edit` from a Mac mini session, or the write tools of the
  claude.ai Notes connector in knowledge (homelab-mcp's `notes_write`/`notes_edit`
  until its retirement). No session edits vault files directly.
  For scripted calls without an MCP host there is `scripts/ai-context/bm.py`
  (standard-library MCP client; usage and the `bm_write`/`bm_edit` parameters
  in `scripts/ai-context/BM-CLIENT.md`).
- Transport: streamable HTTP, path `/mcp`, **no auth of its own**. NodePort
  30140, but its NetworkPolicy refuses LAN devices that go straight to it
  (only Docker, the node, and the knowledge namespace). Ways in:
  - knowledge in-cluster
    (`http://basic-memory.basic-memory.svc.cluster.local:8000/mcp`): its web
    editor and its claude.ai Notes connector (`/mcp`, Google OAuth, email
    allowlist; tool list and limits in MCheli/knowledge). homelab-mcp used the
    same URL until it was retired.
  - nginx vhost **https://memory.ops.markcheli.com/mcp**, `allow 192.168.1.161;
    deny all;` (the Mac mini only; it was the whole LAN while basic-memory was
    read-only).
  - host cron (`recent-ai-changes.py`): `http://192.168.1.179:30140/mcp`.
- `templates/` is in `.bmignore` (`state/basic-memory/config/.bmignore`, lines
  added 2026-11-23): never indexed, never rewritten, so the templates keep their
  placeholder front matter.
- Front matter: `ensure_frontmatter_on_sync=false`,
  `update_permalinks_on_move=false`, `kebab_filenames=false`, and still
  basic-memory adds a `permalink:` line and re-serialises the YAML front matter
  of every note it indexes (flow lists become block lists, long values get
  folded, the file's final newline goes). That happened **once**, at the
  cut-over, as a single commit in the vault (`basic-memory: one-time
  front-matter normalisation (cutover)`, 2336 notes, +18291/-6648 lines, body
  text untouched apart from the final newline); from then on only notes that
  change are touched. Tag `pre-cutover-2026-11-23` in both vaults marks the
  state before it.
- `.obsidian`, `.git` and the usual noise are ignored by the default
  `.bmignore`.

Quick checks (from the Mac mini):

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://memory.ops.markcheli.com/mcp   # 406/400 without MCP headers = alive; 403 from any other LAN host
ssh 83rr-poweredge 'kubectl -n basic-memory exec deploy/basic-memory -- basic-memory status'
```

### Obsidian Sync headless (one pod per vault)

Built locally from `Dockerfile.obsidian-headless` (`obsidian-headless` npm
package, open beta, Node 22) and imported into k3s; the pods run
`ob sync --continuous`. The Compose services (profile `legacy-k8s-moved`) stay
for the one-off setup below and for rollback. State: login under
`state/obsidian-<vault>/`, sync settings in `<vault>/.obsidian/` (git-ignored).
Bidirectional: what basic-memory or the transcriber writes goes to Mark's
devices, and his edits come back into the vault (then git, basic-memory's
index and the Seafile backup see them). Conflict strategy "conflict" keeps both
copies as `*conflict*` files; `find /data/ai-context -iname '*conflict*'`
should stay empty (it did through the cut-over's 2336-file rewrite).

One-off setup, run as the deploy user (credentials come from 1Password; never
put them on a command line that lands in shell history):

```bash
C="docker compose -f infrastructure/ai-context/docker-compose.yml"
# 1. login (same account for both containers; prompts for email/password/MFA)
$C run --rm obsidian-sync-notes login
$C run --rm obsidian-sync-raw   login
$C run --rm obsidian-sync-notes sync-list-remote
# 2. remote vaults (end-to-end encrypted; the password is prompted, keep it in 1Password)
$C run --rm obsidian-sync-notes sync-create-remote --name "AI Context"     --encryption end-to-end
$C run --rm obsidian-sync-raw   sync-create-remote --name "AI Context Raw" --encryption end-to-end
# 3. connect the folders, keep both copies on conflict, bidirectional
$C run --rm obsidian-sync-notes sync-setup  --vault "AI Context"     --path /vault --device-name 83rr-poweredge
$C run --rm obsidian-sync-notes sync-config --path /vault --mode bidirectional --conflict-strategy conflict --file-types image,audio,video,pdf,unsupported
$C run --rm obsidian-sync-raw   sync-setup  --vault "AI Context Raw" --path /vault --device-name 83rr-poweredge
$C run --rm obsidian-sync-raw   sync-config --path /vault --mode bidirectional --conflict-strategy conflict --file-types image,audio,video,pdf,unsupported
# 4. long-running sync: the k3s pods (scale them to 0 while running setup commands here)
ssh 83rr-poweredge 'kubectl -n obsidian-sync-notes logs deploy/obsidian-sync-notes --tail 5'
$C run --rm obsidian-sync-notes sync-status --path /vault
```

Limits (Sync Plus): 200 MB per file; the vaults here are far below that.

### Writers

| Writer | Path into the vault |
| --- | --- |
| claude.ai (diary writer, any chat) | the Notes connector (knowledge.markcheli.com/mcp) → basic-memory (homelab-mcp's `notes_write` / `notes_edit` until the MCP split) |
| Claude Code sessions on the Mac mini | basic-memory `bm_write` / `bm_edit` at memory.ops |
| house-transcriber | appends files straight into `raw/house-transcripts/YYYY/YYYY-MM-DD.md` (bind mount `/output`, runs as uid 1000; `docs/house-transcriber.md`) |
| Mark | Obsidian on his devices (Obsidian Sync) |
| Mac mini collector | still Seafile `05-raw/mac-mini` at the time of writing; the pull is off, so its dumps reach the RAW vault only once it writes here (ssh/rsync into `raw/mac-mini`) |

## Cron (deploy user)

```
#*/30 * * * * python3 /data/ai-context/bin/seafile-pull.py ...                      # disabled 2026-11-23 (cut-over), line kept commented for a roll-back
*/15 * * * * AUTOCOMMIT_PUSH_REPOS=/data/ai-context/notes /data/ai-context/bin/git-autocommit.sh /data/ai-context/notes /data/ai-context/raw >> /data/ai-context/logs/git-autocommit.log 2>&1
*/30 * * * * python3 /data/ai-context/bin/seafile-backup-push.py --config /data/ai-context/push-config.json >> /data/ai-context/logs/seafile-backup-push.log 2>&1
7 * * * * python3 /data/ai-context/bin/recent-ai-changes.py >> /data/ai-context/logs/recent-ai-changes.log 2>&1
20 4 * * * python3 /data/ai-context/bin/seafile-pull.py --config /data/ai-context/pull-work-config.json >> /data/ai-context/logs/seafile-pull-work.log 2>&1
```

### Work-laptop copy (since 2026-11-24)

Mark wants the work-laptop raw files in the knowledge app's owner-only Raw
area, as a separate server copy kept off Obsidian Sync and out of git. The
daily `seafile-pull.py` run with `pull-work-config.json` mirrors Seafile
`/05-raw/work-laptop` into `/data/ai-context/work-laptop` (owner `mcheli`,
directories 775), and the knowledge container mounts that folder read-only at
`/raw-work` (`KNOWLEDGE_RAW_WORK_DIR`). Nothing else reads it: it sits outside
`raw/` and `notes/`, so obsidian-sync, basic-memory, the git auto-commit and the
backup push never see it, and no agent reads its files (Mark's standing rule:
check it by file count and total size only).

```json
{
  "seafile_url": "https://files.markcheli.com",
  "token_file": "/data/ai-context/.secrets/seafile-token",
  "state_dir": "/data/ai-context/state/seafile-pull-work",
  "workers": 4,
  "targets": [
    {"name": "work-laptop", "dest": "/data/ai-context/work-laptop", "remote_root": "/05-raw/work-laptop",
     "include": ["*"], "redact_names": true, "dir_mode": "775"}
  ]
}
```

- Same read-only token as the old pull (the script refuses any other); GET
  requests only, so Seafile is never written.
- `redact_names` keeps file names out of the log (counts only); the state file
  in `state/seafile-pull-work/` (mode 700) does hold paths.
- Like every pull, it never deletes: a file removed in Seafile stays here until
  removed by hand.
- Safe beside the backup push: this config touches only its own `dest` (the
  warning about the old pull overwriting notes is about `pull-config.json`).
- Check: `find /data/ai-context/work-laptop -type f | wc -l; du -sh /data/ai-context/work-laptop`
  and `tail -3 /data/ai-context/logs/seafile-pull-work.log`.

`recent-ai-changes.py` (with `bm.py` beside it in `bin/`) rewrites the vault
note `maps/Recently changed by AI.md` every hour: the notes written or edited
through basic-memory in the last 7 days, read from its index
(`accepted_project_note_change`, opened read-only), grouped by day
(America/New_York), and written back through basic-memory itself. It finds the
container's IP with `docker inspect` when `BM_URL` is unset.

`git-autocommit.sh` commits whatever changed and, for the repos listed in
`AUTOCOMMIT_PUSH_REPOS` only, pushes to `origin` when the remote is behind (one
attempt per run, failures logged). The MAIN vault pushes to a **private**
GitHub repo as an offsite copy of its history (remote added by hand once;
gitleaks clean in file and git mode before the first push). The RAW vault has
no remote and is never pushed. Each vault's `.gitignore` starts from
`vault.gitignore` (Obsidian workspace files, trash, tool state, files flagged
by the secret scan).

`seafile-backup-push.py` is the reverse of the old pull: it uploads the local
files that changed (size/mtime/sha256 state per target; new files are compared
with Seafile's listing first) into the library at the same paths, with
`replace=1`. It **never deletes** anything in Seafile, refuses anything that
would land under `/04-work` or `/05-raw/work-laptop` (hard-coded), skips
dot-paths, gitignored files (the secret-flagged raw dumps) and the configured
`exclude_names`, and needs the read-write library token (it refuses a read-only
one). Its first run (2026-11-23) uploaded exactly the 2336 notes the
front-matter normalisation had changed and nothing from `raw/`.

Rotating that token (after a leak, say): in Seafile (files.markcheli.com, as the
library owner) open the AI Context library → ⋯ → **Advanced** → **API Token**,
delete the token of app `house-transcriber` (its pre-cut-over name), add the
app again with **Read-Write** and copy the new token; it stops the old one at
once. Write it to `/data/ai-context/.secrets/seafile-rw-token` without echoing
it (`umask 077`, write `seafile-rw-token.new`, then `mv -f` over the old file).
The push refuses a file that isn't mode 600 and a token that isn't read-write.
Verify after the next `:00`/`:30`: `tail -3 /data/ai-context/logs/seafile-backup-push.log`
ends with `done rc=0` and has no `Seafile refused the token` / `need read-write`
line.

Divergence guard: Seafile is not supposed to be written any more, but an old
writer (the claude.ai diary skill into `~/Seafile/AI Context`, say) might still
do it. Before uploading, the script lists every Seafile file under
`guard_prefixes` (default `/03-diary`) that is missing on this server, or that
Seafile holds in a version the script did not upload (file id differs from the
`remote_id` recorded at upload) and with a newer mtime than the local copy, and
logs `DIVERGED <path>` for it. Such a file is never overwritten and never
imported: look at the log (`grep DIVERGED /data/ai-context/logs/seafile-backup-push.log`),
merge by hand through basic-memory, then the next push carries the server copy.
`--adopt-remote` was run once at deployment to record the ids of the files
uploaded before the guard existed.

A Seafile file that is missing on this server but whose id is still the
`remote_id` the script recorded at upload is **stale**, not diverged (since
2026-11-25): the file was renamed or deleted here (e.g. the Nov 24
`_month-summary.md` → `YYYY-MM Month YYYY summary.md` renames). Stale files
are only counted (`stale: N` in one log line and the summary line), left in
Seafile (nothing is deleted) and never DIVERGED. A missing file with no
recorded id, or a different one, is still DIVERGED.

The diary writer's state lives in the vault as notes since the cut-over:
`03-diary/_state.md` (the old `_state.json` as one fenced JSON block) and
`03-diary/_runs.md` (the old `_runs.log` lines), both written and read through
basic-memory; `_state.json` and `_runs.log` stay in place for a roll-back.

The index-copy rsync line that existed during the trial is gone with the copy
(`state/basic-memory-copy` deleted at the cut-over).

## Secret scan before the first commit

```bash
docker run --rm -v /data/ai-context/notes:/scan:ro zricethezav/gitleaks:latest detect --no-git --source /scan --report-format json --report-path /dev/stdout
```

Hits are reported as path + rule only; the files stay on disk and are added
to that vault's `.gitignore`.

## Permalinks (measured 2026-11-23, basic-memory 1.0.0)

basic-memory indexes a note only after it has a `permalink:` line in its YAML
front matter and it adds one itself when the vault is writable. With the vault
read-only, notes without a permalink fail normalisation and are skipped (4 of
2343 indexed on a `:ro` mount). On a writable vault it indexes everything in
about 15 minutes and re-serialises the whole front matter of every note while
doing so (see above). During the trial that is why it indexed a disposable rsync
copy; at the cut-over the rewrite was accepted once, on the real vault, as one
commit, and the copy was dropped.

Also observed on a `:ro` mount: `bm_write` reports "Created …" although the
file write fails (`EROFS`), so never run it read-only expecting writes to fail
loudly.

## Roll-back (to Seafile as the main copy)

Everything needed is still in place; nothing was deleted in Seafile.

1. Stop AI writes: in nginx put `allow 192.168.1.0/24;` back or leave it;
   turn off the Notes connector's write tools in knowledge (homelab-mcp,
   which had them before, is retired).
2. basic-memory back to the copy: in `infrastructure/ai-context/.env` set the
   notes mount back to `state/basic-memory-copy` (the compose variable is
   `AI_CONTEXT_NOTES_DIR`; point a copy dir at it or restore the old
   `AI_CONTEXT_INDEX_COPY_DIR` compose line from git), restore the `*/15 rsync
   -a --update --delete ... notes/ state/basic-memory-copy/` cron line,
   `rm` the index (`state/basic-memory/config/memory.db*`), `up -d basic-memory`
   (since 2026-12-07 basic-memory runs in k3s: do this after "Roll-back to
   Compose" above, or change the pod's notes hostPath in homelab-k8s instead).
3. Cron: comment out the `seafile-backup-push.py` line, uncomment the
   `seafile-pull.py` line (its state and read-only token are still there).
4. house-transcriber back to the Seafile API: `docs/house-transcriber.md`
   (roll-back paragraph).
5. The notes themselves: Seafile already holds the normalised front matter
   (pushed at the cut-over). To get the pre-cut-over text back, `git checkout
   pre-cutover-2026-11-23 -- .` in the vault and let the pull/push settle, or
   leave the permalink lines in place (they are harmless to Obsidian and
   Seafile).
