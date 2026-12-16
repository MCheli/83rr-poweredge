# homelab-mcp (retired)

homelab-mcp was the single **"83RR" claude.ai connector** at
`https://mcp.markcheli.com/mcp` (Compose from 2026-11, k3s from 2026-12-07,
NodePort 30142). At the per-app MCP split (Tasks #315) its tools moved into one
connector per parent app, and this server was retired:

| Tools | Now | Code |
|---|---|---|
| `notes_*` (search, read, write, edit the AI Context notes via basic-memory) | `https://knowledge.markcheli.com/mcp` (Notes) | MCheli/knowledge |
| `alerts_recent` (ntfy homelab alerts), plus new logs/deploy/cluster tools | `https://control.markcheli.com/mcp` (83RR control) | MCheli/83rr-control |
| `imessage_*` (read, `imessage_send`) | `https://imessage.markcheli.com/mcp` (iMessage) | MCheli/imessage-mcp |
| `bus_*` (Claude Code sessions on the Mac mini) | `https://dispatch.markcheli.com/mcp` (Session dispatch) | MCheli/session-dispatch |
| Seafile `library_info`, `list_directory`, `find_files`, `read_file`, `search_text` | dropped: Seafile is only a backup of the notes since 2026-11-23; the Notes connector reads the main copy | - |

`https://mcp.markcheli.com/` is now a static directory of these connectors
(MCheli/homelab-k8s `apps/mcp-directory`); its old OAuth and `/mcp` paths answer
410 Gone. Each new connector signs in through the shared OAuth module
MCheli/mcp-oauth (vendored), with the same Google allowlist
(`HOMELAB_MCP_ALLOWED_EMAILS` in `.env`, a name kept for continuity).

The Mac mini side is unchanged: imessage-mcp and session-dispatch use this
server's old ssh key and the same bus-gateway (private repo mac-mini-collector).

## The code

The last version of the server, its tests and its Dockerfile are in git history:
commit `38e7d3330b2d4e54a6fb58b32695af4782c0e371`
(`git show 38e7d33:infrastructure/homelab-mcp/app/server.py`). The k8s manifests
were MCheli/homelab-k8s `apps/homelab-mcp` (removed in the same cutover). To bring
it back, restore this folder from that commit, rebuild with
`scripts/k8s-image.sh` from the same commit, and revert the homelab-k8s cutover PRs.

Leftovers after the cutover: the Docker volume `83rr-poweredge_homelab_mcp_data`
was deleted on the server on 2026-12-16 with the other Compose volumes (Tasks
#290); the NAS still holds copies of the old OAuth store
(`k3s-volumes/homelab-mcp_homelab-mcp-data`, `docker-volumes/...`). The `HOMELAB_MCP_*` values in `.env`
other than `HOMELAB_MCP_ALLOWED_EMAILS` are unused and can go then too.
