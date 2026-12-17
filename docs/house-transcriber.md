# house-transcriber

Transcribes speech heard by the five **indoor** UniFi cameras (Basement, Bedroom, Kitchen,
Living room, Office) into the AI Context RAW vault on this server at
`/data/ai-context/raw/house-transcripts/YYYY/YYYY-MM-DD.md` (bind-mounted as `/output`;
since the 2026-11-23 cut-over the vault is the main copy, and git history and
the Seafile backup push follow it (Obsidian Sync did too until its retirement on 2026-12-09): `infrastructure/ai-context/README.md`). Until the cut-over
it wrote the same files into the Seafile library through its web API; that path is kept in the
image as the roll-back. Code, model choice and cleanup rules:
`github.com/MCheli/house-transcriber` (private), README.

**Since 2026-12-16 it transcribes once a night.** The Deployment runs `HT_MODE=spool`: it only
captures (ffmpeg + Silero VAD, ~0.15 cores) and keeps each speech window **encrypted on this
server's disk** (AES-256-GCM, PVC `house-transcriber-spool`, local-path under
`/data/k3s/storage`, outside the vault) with its room, time and the media flag from capture
time. The CronJob `house-transcriber-batch` runs at **10:30 PM America/New_York** with no network,
transcribes everything captured before it started (12 processes × 4 Whisper threads, 48 of 56
logical cores), appends the lines to the usual day files and deletes each piece of audio once
its lines are fsynced; a killed run resumes without duplicating lines. Why: Whisper bursts of
3.5-5 cores during the evening spun the fans from ~4,500 to ~9,000 RPM. Transcripts now lag by
up to a day: speech after 10:30 PM is written the next night. `HT_MODE=realtime` (old
behaviour, nothing on disk) is the roll-back, with the old limits below.

| | |
| --- | --- |
| Image | `ghcr.io/mcheli/house-transcriber:latest` (private package); Argo CD Image Updater deploys new digests |
| Runs in | **k3s since 2026-12-07**: MCheli/homelab-k8s `apps/house-transcriber`, namespace `house-transcriber`, uid/gid `1000:1000` (the deploy user, owner of the vault), read-only root, Recreate strategy (never two writers) |
| Compose | service `house-transcriber`, profile `legacy-k8s-moved`: rollback only |
| Network | outbound only (NetworkPolicy): Protect (192.168.1.108:443/7441), HA (192.168.1.121:8123), DNS, HTTPS to the internet (Hugging Face, only for a missing model). No ingress |
| Ports / nginx | **none** (the R630 is internet-facing; this must stay outbound-only) |
| Limits | capture Deployment: CPU limit 1, memory 1.5 GiB (measured 0.15 cores, ~160 MiB). Batch CronJob: CPU limit 48, memory 32 GiB. Realtime mode (roll-back): CPU 6, memory 6 GiB, `HT_CPU_THREADS=6` |
| State | PVC `house-transcriber-models` (Whisper weights only, copied from the old `house_transcriber_models` volume, which is kept) and the hostPath `/data/ai-context/raw/house-transcripts` at `/output` (transcript files); PVC `house-transcriber-spool` (encrypted speech windows waiting for the nightly batch, emptied every night, not backed up: losing it loses only untranscribed audio) |
| Secrets | `house-transcriber-env` (keys `HA_TOKEN`, `PROTECT_API_KEY`) created on the server from the `.env` values below (homelab-k8s `docs/app-pattern.md` "Secrets"); `house-transcriber-spool-key` (`HT_SPOOL_KEY`) from External Secrets, 1Password Agents item "house-transcriber spool encryption key", field `key` |
| Logs | counts, room names, errors. Never transcript text (Fluent Bit ships them to OpenSearch, `container_name: house-transcriber`). `make k8s-logs a=house-transcriber` |

**Rollback to Compose**: first set `replicas: 0` in homelab-k8s
`apps/house-transcriber/deployment.yaml` and wait for the pod to go (two instances would
append every line twice), then `make k8s-rollback a=house-transcriber` (it refuses while the
pod is scaled up). The weights volume is still there. The Deploy section below is the Compose
procedure; it applies only to a rollback.

## Rules that must not change

- **Allowlist only.** The five indoor cameras are hard-coded by Protect id and MAC in the
  image. Driveway and the Front Door doorbell must never be captured, not even for a test
  (Massachusetts all-party consent).
- **No plaintext audio** on disk anywhere. Since 2026-12-16 speech windows wait on disk for the
  nightly batch, but only AES-256-GCM encrypted (no key = no capture), and are deleted once
  transcribed. Nothing leaves the R630.
- **Fail closed:** HA toggle `input_boolean.house_transcription` off, unknown, or HA unreachable
  means every ffmpeg stops within ~3 s; spooled speech from the 180 s before is deleted
  (realtime mode: queued audio is discarded).
- **No ports, no nginx route.**

## Credentials (root `.env`, values from 1Password)

| Variable | 1Password item |
| --- | --- |
| `HOUSE_TRANSCRIBER_HA_TOKEN` | Agents / `HA agent token` |
| `HOUSE_TRANSCRIBER_PROTECT_API_KEY` | Agents / `UniFi API Key`, field `key` (Protect → Settings → Control Plane → Integrations → Create API Key) |

The transcriber needs no Seafile token since the 2026-11-23 cut-over (see
[Seafile token](#seafile-token-not-used-by-the-transcriber)).

Optional: `HOUSE_TRANSCRIBER_HA_URL` (default `http://192.168.1.121:8123`; fall back to
`https://home.markcheli.com` only if the LAN address is unreachable from containers),
`HOUSE_TRANSCRIBER_MODEL` (default `large-v3-turbo`, see below),
`HOUSE_TRANSCRIBER_OUTPUT_DIR` (host folder mounted at `/output`; default
`/data/ai-context/raw/house-transcripts`).

Add them to `~/83rr-poweredge/.env` on the server like the other secrets there, without echoing
values into a terminal or log. From the Mac mini, one way is
`op read --no-newline "op://Agents/HA agent token/credential" | ssh 83rr-poweredge 'cd ~/83rr-poweredge && printf "HOUSE_TRANSCRIBER_HA_TOKEN=%s\n" "$(cat)" >> .env'`
(and the same for the Protect key).

### Seafile token: not used by the transcriber

Checked 2026-12-04 (key names only): the running container's environment has no
`SEAFILE_*` variable, the root `.env` has only `HOUSE_TRANSCRIBER_HA_TOKEN`,
`HOUSE_TRANSCRIBER_PROTECT_API_KEY` and `HOUSE_TRANSCRIBER_MODEL`, and transcripts go
straight to the `/output` bind mount. There is nothing to fetch from 1Password for it.

The read-write library token on the server, `/data/ai-context/.secrets/seafile-rw-token`
(mode 600, owner `mcheli`; once the transcriber's, its Seafile app is still named
`house-transcriber`), now belongs to the Seafile backup push
(`scripts/ai-context/seafile-backup-push.py`, cron `*/30`); keep and rotate it with that job
(`infrastructure/ai-context/README.md`). Don't confuse it with
`/data/ai-context/.secrets/seafile-token`, the read-only token of the work-laptop pull.

Only the [roll-back](#deploy) below would need a token again: put that same file's value into
`.env` as `HOUSE_TRANSCRIBER_SEAFILE_TOKEN` on the server, nothing echoed:
`ssh 83rr-poweredge 'cd ~/83rr-poweredge && printf "HOUSE_TRANSCRIBER_SEAFILE_TOKEN=%s\n" "$(cat /data/ai-context/.secrets/seafile-rw-token)" >> .env'`,
and remove the line again when rolling forward.

## Deploy

```bash
ssh 83rr-poweredge
cd ~/83rr-poweredge && git pull

# 1. Image access: the package is private. Works if the server's docker is already logged in
#    to ghcr.io. ~/.docker/config.json is written by host-apply's ghcr-docker-login from
#    the 1Password read:packages token (never `docker login` by hand); if "denied", run
#    `sudo systemctl start ghcr-docker-login.service` and check `journalctl -u ghcr-docker-login`.
docker pull ghcr.io/mcheli/house-transcriber:latest

# 2. Reachability from a container on the infrastructure network (expect 200/401 for HA,
#    a TLS answer from Protect):
docker run --rm --network 83rr-poweredge_infrastructure --entrypoint python \
  ghcr.io/mcheli/house-transcriber:latest -c "
import socket
for h, p in [('192.168.1.121', 8123), ('192.168.1.108', 443), ('192.168.1.108', 7441)]:
    socket.create_connection((h, p), 5).close(); print('ok', h, p)"

# 2b. (once, done at the 2026-11-23 cut-over) the container runs as 1000:1000 so its files
#     belong to the vault; the Whisper cache volume was created by the image's uid 10002:
docker run --rm -v 83rr-poweredge_house_transcriber_models:/m alpine chown -R 1000:1000 /m
#     and the output folder must exist and belong to the deploy user:
ls -ld /data/ai-context/raw/house-transcripts

# 3. Benchmark on this CPU (no cameras involved; synthetic clip in the image). Takes a few
#    minutes and downloads each model into the volume once.
docker compose -f docker-compose.yml -f docker-compose.prod.yml --profile transcriber \
  run --rm --no-deps -e HT_BENCH_BEAMS=1 house-transcriber \
  python -m house_transcriber.bench medium.en large-v3-turbo large-v3
```

**Pick the model:** the most accurate of large-v3 → large-v3-turbo → medium.en whose
"rooms" (packed) figure is **≥ 2** and whose per-call time is **< 8 s**. Set
`HOUSE_TRANSCRIBER_MODEL` in `.env` if it isn't large-v3-turbo. If even medium.en misses,
raise `HT_CPU_THREADS` and the `cpus` limit together (no further than 8; the box also runs
Plex transcodes, Seafile and OpenSearch).

```bash
# 4. Turn it on: add "transcriber" to COMPOSE_PROFILES in .env (e.g. COMPOSE_PROFILES=mcp,transcriber)
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d house-transcriber
docker compose logs -f house-transcriber
#   expect: loading <model> ... / transcription ON / streams resolved: Basement, Bedroom,
#   Kitchen, Living room, Office / <room>: stream open  (x5)
```

Startup exits on purpose (and restarts) if `/output` is missing or not writable (log:
`output folder missing` / `not writable`); the first thing a healthy start logs about output is
`transcripts go to the local folder (bind mount)`.

5. Once it's running, update `house-transcripts/README.md` in the RAW vault if the model or the
   host changed (it describes the R630, CPU Whisper and the gaps).

**Roll-back to the Seafile web API** (the pre-cut-over path, still in the image): in
`docker-compose.yml` drop `HT_OUTPUT_DIR` and the `/output` volume, put back
`SEAFILE_REPO_TOKEN=${HOUSE_TRANSCRIBER_SEAFILE_TOKEN:-}`, `SEAFILE_URL=http://seafile`,
`SEAFILE_HOST_HEADER=files.markcheli.com` and `depends_on: [seafile]`, then
`docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d house-transcriber`. The log then says `transcripts go to Seafile through
its web API (roll-back mode)`.

## Verify

- **Streams:** `docker top house-transcriber | grep -c ffmpeg` → 5, and each ffmpeg command
  line names one of the five allowlisted cameras' RTSPS paths.
- **End to end:** play a short TTS phrase on one indoor camera's speaker from HA (never the
  Driveway or Front Door speaker). Within about a minute, a matching line should appear in
  today's file, `/data/ai-context/raw/house-transcripts/YYYY/YYYY-MM-DD.md` on the server
  (`tail -3`), and in Seafile only after the next backup push (every 30 min). Delete the test
  line afterwards (edit the file on the server or in Obsidian; the service appends to the file
  as it is, so the edit sticks).
- **Ownership:** `ls -l` of today's file shows `mcheli mcheli` (uid 1000), never 10002.
- **Toggle:** turn **House transcription** off in HA (Room Control → Home, the microphone
  button at the bottom). Within ~3 s the log says `transcription OFF` / `all camera streams
  closed` and `docker top` shows no ffmpeg. Turn it on and the five streams reopen.
- **Load:** `docker stats --no-stream house-transcriber` while people talk; the stats line in
  the log every 10 min gives `cpu_busy` vs wall time.

- **Spool (k3s):** files grow in the spool PVC while people talk (`sudo ls <pv path> | wc -l`;
  path from `kubectl get pv`), names `<start ms>-<length ms>-<random>.hts`, every one starting
  with `HTS1` and unreadable without the key.
- **Batch now (k3s):** `kubectl -n house-transcriber create job --from=cronjob/house-transcriber-batch ht-batch-manual-$(date +%s)`,
  then `kubectl -n house-transcriber logs -f job/<name>`; the last line is `batch summary:` with
  audio, wall time, average cores, lines and deleted files.

## Pause, stop, remove

- **Pause:** the HA toggle (fail-closed; no restart needed).
- **Stop:** `docker compose stop house-transcriber`. It stays stopped across `up -d` runs only if
  `transcriber` is also removed from `COMPOSE_PROFILES`.
- **Remove:** drop it from `COMPOSE_PROFILES`, `docker compose rm -sf house-transcriber`,
  `docker volume rm 83rr-poweredge_house_transcriber_models`; revoke the Protect API key (the
  Seafile rw token is also the backup push's, keep it while that runs). Transcripts in the
  AI Context RAW vault stay.
