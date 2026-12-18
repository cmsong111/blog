---
title: "Fixing Docker bind mount permission errors and volume traps"
description: "Compare Docker named volumes, bind mounts, and tmpfs, reproduce Linux UID permission errors locally, and verify tar volume backup and restore."
date: 2026-06-10 12:00:00 +0900
tags: [docker, storage, security]
alt_url: /posts/docker-volume-bind-mount-permission/
mermaid: true
---

> Mounting a host directory into a non-root container often works on macOS and then fails immediately with `Permission denied` on a Linux server. Here is how Linux UID ownership checks cause `EACCES`, how empty named volumes inherit image ownership, and how to back up and restore named volumes cleanly with `tar`.

> All commands and outputs below were verified on Docker Engine `29.9.3` (`linux/arm64`) with `alpine:3.21`.
{: .prompt-info }

## Choosing between named volumes, bind mounts, and tmpfs

In [Running Docker containers with volumes, bind mounts, and bridge networks](/en/posts/docker-container-volumes-networks/), I covered basic file lifetimes across container restarts and replacements. In production, picking the right mount type comes down to ownership, I/O behavior, and lifecycle:

| Mount type | Storage location | Managed by | Copies image contents on init | Best fit |
| :--- | :--- | :--- | :---: | :--- |
| **Named volume** | Docker storage area (`/var/lib/docker/volumes/`) | Docker Engine | **Yes** (when empty) | PostgreSQL, Redis, persistent app state |
| **Bind mount** | Arbitrary host path | Host OS / user | No (host shadows container dir) | Local source hot reload, read-only configs (`:ro`) |
| **tmpfs mount** | Host RAM | Kernel memory | No | `/tmp` in `--read-only` containers, ephemeral secrets |

Named volumes beat bind mounts for database storage on two counts: they avoid VirtioFS latency and file-locking quirks on macOS/Windows Docker Desktop, and they decouple container permissions from arbitrary host directory ownership.

## Reproducing Linux UID mismatch (Permission denied)

The Linux kernel checks file permissions by **numeric UID and GID**, not username. When a non-root container (`UID 10001`) writes to a `drwxr-xr-x (755)` directory owned by host `root (UID 0)` or a developer account (`UID 1000`), the kernel rejects the write with `EACCES`:

```mermaid
flowchart LR
    H["Host / volume directory<br/>Owner: UID 0 (root), mode 755"] -.->|"Write as UID 10001"| K["Linux VFS permission check"]
    K -->|"UID mismatch & no other write bit"| E["EACCES: Permission denied (Exit 1)"]
```

Creating a `root`-owned directory inside a volume and writing to it as `--user 10001:10001` reproduces the exact failure:

```bash
docker run --rm -v w2-10-rootvol:/data alpine:3.21 \
  sh -c 'mkdir -p /data/sub && chmod 755 /data/sub && ls -ld /data/sub'

docker run --rm --user 10001:10001 -v w2-10-rootvol:/data alpine:3.21 \
  sh -c 'id; touch /data/sub/fail.txt 2>&1 || echo "EXIT=$?"'
```

```text
drwxr-xr-x    2 root     root          4096 Dec 18 08:32 /data/sub
uid=10001 gid=10001 groups=10001
touch: /data/sub/fail.txt: Permission denied
EXIT=1
```

> Docker Desktop on macOS translates bind-mount ownership transparently through VirtioFS, which hides UID mismatches locally until the same Compose file hits a Linux CI runner or production server. Always design UID ownership for native Linux.
{: .prompt-warning }

## Inheriting ownership with named volumes and fixing bind mounts

For **named volumes**, Docker copies both files and **UID/GID ownership** from the image into an empty volume on first mount. Pre-creating and `chown`-ing `/data` in the Dockerfile lets non-root containers write without entrypoint hacks:

```dockerfile
# Dockerfile
FROM alpine:3.21
RUN addgroup -g 10001 -S app && adduser -u 10001 -S app -G app \
    && mkdir -p /data && chown 10001:10001 /data
USER 10001:10001
```

```bash
docker build -t w2-10-vol .
docker run --rm -v w2-10-named:/data w2-10-vol sh -c '
  ls -ld /data
  echo "persisted-v1" > /data/app.txt
  cat /data/app.txt
'
```

```text
drwxr-xr-x    2 app      app           4096 Dec 18 08:32 /data
persisted-v1
```

For **bind mounts**, match the host UID explicitly during local runs (`--user "$(id -u):$(id -g)"` or `user: "${UID:-1000}:${GID:-1000}"` in Compose), or pre-create the host directory with `chown -R 10001:10001` on Linux servers. Always append `:ro` for read-only configuration files.

## Backing up and restoring named volumes with tar

Avoid digging into `/var/lib/docker/volumes/` directly. Instead, attach the volume read-only (`:ro`) to a disposable `alpine` container and archive it with `tar`:

```bash
# 1) Back up named volume to host tar.gz
docker run --rm \
  -v w2-10-named:/from:ro \
  -v "$PWD:/backup" \
  alpine:3.21 tar -czf /backup/data-backup.tar.gz -C /from .
ls -lh data-backup.tar.gz

# 2) Restore into a new named volume and verify
docker run --rm \
  -v w2-10-restored:/to \
  -v "$PWD:/backup:ro" \
  alpine:3.21 sh -c 'tar -xzf /backup/data-backup.tar.gz -C /to && cat /to/app.txt'
```

```text
-rw-r--r--  1 user  staff   145B Dec 18 17:32 data-backup.tar.gz
persisted-v1
```

Never `tar` a live PostgreSQL or MySQL data directory while the database is running; use `pg_dump` or `pg_basebackup`, or stop the database container first to avoid torn writes.

## Production checklist

- **Use named volumes for databases and `:ro` bind mounts for configs**: Keeps data integrity and host isolation intact.
- **Pre-`chown` mount points in your Dockerfile**: Ensures fresh named volumes inherit non-root ownership automatically.
- **Avoid `chmod 777`**: Opening world-writable permissions papers over UID mismatches at the cost of local host security.
- **Plan beyond single-host volumes**: Named volumes stay tied to one node—see [Running stateful services on Docker Swarm with placement constraints](/en/posts/docker-swarm-stateful-storage-placement-constraints/) and [Designing stateful storage with Kubernetes PV, PVC, StorageClass, and StatefulSet](/en/posts/kubernetes-pv-pvc-storageclass-statefulset/).

## References

- [Docker Docs — Manage data in Docker](https://docs.docker.com/engine/storage/)
- [Docker Docs — Back up, restore, or migrate data volumes](https://docs.docker.com/engine/storage/volumes/#back-up-restore-or-migrate-data-volumes)
