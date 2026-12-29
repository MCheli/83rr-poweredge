# AI Context on the server (the main copy since 2026-11-23)

The Markdown notes that make up Mark's **AI Context** live here, as plain
folders on this server with local git history. AI assistants reach them through
[basic-memory](https://github.com/basicmachines-co/basic-memory) (AGPL-3.0),
read **and write**, behind the Notes connector's Google OAuth (claude.ai,
https://knowledge.markcheli.com/mcp in MCheli/knowledge; homelab-mcp's `notes_*`
until the per-app MCP split, Tasks #315) or, for Claude
Code sessions on the Mac mini, the LAN vhost; Mark reads them at
https://knowledge.markcheli.com. The Seafile library "AI Context" is a
**backup** that this server pushes to every 30 minutes and that nothing writes
to any more; the other copies are the nightly NAS mirror, the R2 off-site
backup and the vaults' git history.

**Obsidian Sync was retired on 2026-12-09** (Mark's decision): its headless
clients (k3s `obsidian-sync-notes` / `obsidian-sync-raw`, image
`obsidian-headless`) were unused, having brought in 3 files ever, all on
2026-11-23. Its Compose definitions, Dockerfile and rollback case are gone; the
old login state under `state/obsidian-*` and the vaults' `.obsidian/` folders
are inert leftovers.

Cut-over done 2026-11-23 (trial since the same morning, side by side with
Seafile). Before it, the folders were a mirror pulled from Seafile.

```
                 claude.ai ──OAuth──▶ knowledge /mcp ──in-cluster─▶ basic-memory ──rw──▶ $AI_CONTEXT_NOTES_DIR  (MAIN vault, git, auto-commit */15, pushed to MCheli/notes)
   Mac mini sessions ──LAN vhost memory.ops (192.168.1.161 only)──▶    │
   house-transcriber ──bind mount /output──────────────────────────────────────▶ $AI_CONTEXT_RAW_DIR  (RAW vault, git, auto-commit */15, local only)
   both vaults ──seafile-backup-push.py (rw library token, */30, never deletes)──▶ Seafile "AI Context" (backup; 04-work and 05-raw/work-laptop are never pushed)
   Seafile 05-raw/work-laptop ──seafile-pull.py (read-only token, daily 04:20)──▶ /data/ai-context/work-laptop  (no git; knowledge /raw-work:ro)
```

Everything personal (the notes, the tokens, the compose `.env`) lives outside
the repo checkout. This directory only holds the generic service definitions;
`scripts/ai-context/` holds the generic scripts.

## Layout on the host

| Path (defaults from `.env.example`) | What |
| --- | --- |
| `/data/ai-context/notes` | MAIN vault: `README.md`, `01-about-me/`, `02-systems/`, `03-diary/`, `templates/` |
| `/data/ai-context/raw` | RAW vault: what used to be `05-raw/` (`house-transcripts/`, `iphone-health/`, `mac-mini/`, `whole-foods/`; work-laptop excluded) |
| `/data/ai-context/work-laptop` | server copy of Seafile `05-raw/work-laptop` (since 2026-11-24, Mark's decision): read only by the knowledge app's owner-only Raw area; outside both vaults, so no git, no backup push |
| `/data/ai-context/state/seafile-push/` | backup push state (`notes.json`, `raw.json`: size/mtime/sha256 per file as last uploaded) |
| `/data/ai-context/state/seafile-pull/` | the old pull's state (kept for a roll-back) |
| `/data/ai-context/state/seafile-pull-work/` | the work-laptop pull's state and lock (mode 700) |
| `/data/ai-context/state/basic-memory/` | basic-memory `config/config.json`, `.bmignore`, SQLite index, log |
| `/data/ai-context/state/obsidian-notes/`, `obsidian-raw/` | login state of the retired Obsidian Sync clients (inert since 2026-12-09) |
| `/data/ai-context/.secrets/seafile-rw-token` | read-write library token for the backup push (mode 600; the same token house-transcriber used for its Seafile writes) |
| `/data/ai-context/.secrets/seafile-token` | the read-only library token: the old pull (kept for a roll-back) and the daily work-laptop pull |
| `/data/ai-context/push-config.json`, `pull-config.json`, `pull-work-config.json` | which folders go where (see each script's docstring) |
| `/data/ai-context/bin/` | retired: hand-placed script copies cron used to run until 2026-12-18 (they drifted and missed #229's fix, Tasks #507); only `bm.py` is left there, the rest moved to `bin/retired-2026-12-18/`. Cron runs the repo's `scripts/ai-context/` from `/opt/host-apply` (host-apply's root-owned checkout, kept at the verified, applied `main`), so a merged change reaches the jobs within ~5 minutes with no copy step |
| `/data/ai-context/logs/` | cron logs |

## Services (k3s since 2026-12-07; `docker-compose.yml` here is the rollback)

basic-memory runs in k3s (MCheli/homelab-k8s `apps/basic-memory`, NodePort
30140), mounting the same host folders with `hostPath`; nothing was copied. It
is a single writer (`Recreate`; the Argo CD Application ignores `replicas`, so
a `kubectl scale` sticks). Details, NetworkPolicy and the cutover log:
homelab-k8s `docs/runbook.md` "AI Context notes stack".

```bash
make k8s-status                                   # Deployments incl. basic-memory
make k8s-logs a=basic-memory
make k8s-restart a=basic-memory
ssh 83rr-poweredge 'kubectl -n basic-memory exec deploy/basic-memory -- basic-memory status'
```

The compose file keeps basic-memory under profile `legacy-k8s-moved` (never
alongside its pod), for rollback only.

### Roll-back to Compose

```bash
cd ~/83rr-poweredge
make k8s-rollback a=basic-memory           # pod to 0, then the Compose container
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

### Obsidian Sync (retired 2026-12-09)

From 2026-11-23 to 2026-12-09 one Obsidian Sync headless client per vault
(`obsidian-headless` npm package, built here, pods `obsidian-sync-notes` /
`obsidian-sync-raw`) synced the vaults bidirectionally with Obsidian on Mark's
devices. It brought in 3 files in all (on 2026-11-23) and was removed as
unused. Mark reads the notes at https://knowledge.markcheli.com, AI writes go
through basic-memory, and the copies are the Seafile backup push, the NAS
mirror, the R2 off-site backup and git. The setup commands are in this file's
git history if it is ever wanted back.

### Writers

| Writer | Path into the vault |
| --- | --- |
| claude.ai (diary writer, any chat) | the Notes connector (knowledge.markcheli.com/mcp) → basic-memory (homelab-mcp's `notes_write` / `notes_edit` until the MCP split) |
| Claude Code sessions on the Mac mini | basic-memory `bm_write` / `bm_edit` at memory.ops |
| house-transcriber | appends files straight into `raw/house-transcripts/YYYY/YYYY-MM-DD.md` (bind mount `/output`, runs as uid 1000; `docs/house-transcriber.md`) |
| Mark | the knowledge app's editor (knowledge.markcheli.com; edits go through basic-memory). Obsidian Sync until 2026-12-09 |
| Mac mini collector | still Seafile `05-raw/mac-mini` at the time of writing; the pull is off, so its dumps reach the RAW vault only once it writes here (ssh/rsync into `raw/mac-mini`) |

## Cron (deploy user)

`mcheli`'s crontab (source: `infrastructure/cron/crontab`, every line through
`cron-notify.sh`) runs the scripts straight from host-apply's checkout
`/opt/host-apply/scripts/ai-context/`: root-owned (mcheli can read but not change
them), updated by host-apply within ~5 minutes of a merge, only to commits GitHub
verified, and put back on the next run if its working tree ever differs from the
applied commit. `scripts/test_crontab.py` fails a PR whose crontab runs a script
that isn't in the repo or runs anything from `/data/ai-context/bin/`.

```
#*/30 * * * * python3 /opt/host-apply/scripts/ai-context/seafile-pull.py ...                 # disabled 2026-11-23 (cut-over), line kept commented for a roll-back
*/15 * * * * AUTOCOMMIT_PUSH_REPOS=/data/ai-context/notes .../cron-notify.sh ai-context-autocommit /opt/host-apply/scripts/ai-context/git-autocommit.sh /data/ai-context/notes /data/ai-context/raw >> /data/ai-context/logs/git-autocommit.log 2>&1
*/30 * * * * .../cron-notify.sh seafile-backup-push python3 /opt/host-apply/scripts/ai-context/seafile-backup-push.py --config /data/ai-context/push-config.json >> /data/ai-context/logs/seafile-backup-push.log 2>&1
7 * * * * BM_URL=http://192.168.1.179:30140/mcp .../cron-notify.sh recent-ai-changes python3 /opt/host-apply/scripts/ai-context/recent-ai-changes.py >> /data/ai-context/logs/recent-ai-changes.log 2>&1
20 4 * * * .../cron-notify.sh seafile-pull-work python3 /opt/host-apply/scripts/ai-context/seafile-pull.py --config /data/ai-context/pull-work-config.json >> /data/ai-context/logs/seafile-pull-work.log 2>&1
```

### Work-laptop copy (since 2026-11-24)

Mark wants the work-laptop raw files in the knowledge app's owner-only Raw
area, as a separate server copy kept outside the vaults and out of git. The
daily `seafile-pull.py` run with `pull-work-config.json` mirrors Seafile
`/05-raw/work-laptop` into `/data/ai-context/work-laptop` (owner `mcheli`,
directories 775), and the knowledge container mounts that folder read-only at
`/raw-work` (`KNOWLEDGE_RAW_WORK_DIR`). Nothing else reads it: it sits outside
`raw/` and `notes/`, so basic-memory, the git auto-commit and the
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
no remote and is never pushed.

The push authenticates with a **deploy key that can write to MCheli/notes
only** (since 2026-12-10), never with an account-wide SSH key. Key
`/home/mcheli/.ssh/github_notes_deploy` (ed25519, no passphrase, mode 600,
comment "83rr notes autocommit deploy key"), registered on MCheli/notes →
Settings → Deploy keys as "83rr-poweredge notes autocommit" with write access,
and selected for this one repo by its git config. On a rebuild (or to rotate
the key):

```bash
ssh-keygen -t ed25519 -N "" -C "83rr notes autocommit deploy key" -f ~/.ssh/github_notes_deploy
gh api repos/MCheli/notes/keys -f title="83rr-poweredge notes autocommit" \
  -f key="$(cat ~/.ssh/github_notes_deploy.pub)" -F read_only=false   # from a machine with gh; public key only
git -C /data/ai-context/notes config core.sshCommand \
  "ssh -i /home/mcheli/.ssh/github_notes_deploy -o IdentitiesOnly=yes"
ssh -i ~/.ssh/github_notes_deploy -o IdentitiesOnly=yes -T git@github.com   # "Hi MCheli/notes! ..."
git -C /data/ai-context/notes push --dry-run origin HEAD
```

Then check the next quarter-hour run: `tail -3 /data/ai-context/logs/git-autocommit.log`
shows `pushed N commit(s)`, and `git -C /data/ai-context/notes rev-parse HEAD`
matches `gh api repos/MCheli/notes/commits?per_page=1 --jq '.[0].sha'`. Remove
the old key from the repo's deploy keys when rotating. The server holds no
account-wide GitHub key: its 83rr-poweredge checkouts fetch over HTTPS (public
repo, pull only). Each vault's `.gitignore` starts from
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

The library listing goes straight to Seafile's NodePort on the
server (`http://127.0.0.1:30201`, config `listing_url`; `""` turns it off) and
falls back to `seafile_url` per request if that fails: through Cloudflare a listing slower
than ~100 s is cut with HTTP 524 (2026-12-19, under the house-transcriber batch).

Since 2026-12-29 (Tasks #618) the listing is one request per folder instead of
one recursive listing of `/`: folders above depth 3 are listed flat, each folder
at depth 3 (e.g. `/05-raw/mac-mini/2026`) recursively, and `/04-work` and
`/05-raw/work-laptop` are not listed at all. The single listing took ~64 s on a
quiet server but 250-600 s per attempt while house-transcriber-batch runs, past
the 310 s `proxy_read_timeout` of Seafile's in-pod nginx: the 04:30 UTC run on
2026-12-29 failed after three 504s. Seafile's listing thread was not waiting for
CPU then (cgroup CPU pressure ~0), it ran ~4x slower on cores shared with the
batch, so CPU weights would not have helped. Checked on the live library: the
walk finds the same 14859 files (same ids, mtimes, sizes) and 2878 folders as
the old listing outside those two folders, in 243 requests and 29 s, the
slowest request 3.9 s.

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
