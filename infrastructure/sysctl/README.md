# Host sysctl settings

Kernel settings the host needs beyond Ubuntu's defaults. Install a file with

```bash
sudo install -m 0644 infrastructure/sysctl/<file>.conf /etc/sysctl.d/
sudo sysctl --system
```

| File | Setting | Why |
|---|---|---|
| `90-inotify-instances.conf` | `fs.inotify.max_user_instances = 1024` (default 128) | Since k3s runs next to Docker, root's processes hold well over 128 inotify instances (236 counted on 2026-12-07). Fluent Bit (root) then could not start its tail inputs and shipped nothing until the limit was raised. |

`vm.max_map_count` (OpenSearch needs at least 262144) is already 1048576 on
this host (Ubuntu 24.04's default), so it has no file here.

Check: `sysctl fs.inotify.max_user_instances vm.max_map_count`.
