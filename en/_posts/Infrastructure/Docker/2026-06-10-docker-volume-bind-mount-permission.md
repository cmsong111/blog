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

In [Running Docker containers with volumes, bind mounts, and bridge networks](/en/posts/docker-container-volumes-networks/), I covered basic file lifetimes across container restarts and replacements. In production, choosing the right mount type comes down to who owns the data, how I/O behaves across operating systems, and whether the mount initializes from image files.

| Mount type | Storage location | Managed by | Copies image contents on init | Best fit |
| :--- | :--- | :--- | :---: | :--- |
| **Named volume** | Docker storage area (`/var/lib/docker/volumes/`) | Docker Engine | **Yes** (when empty) | PostgreSQL, Redis, persistent app state |
| **Bind mount** | Arbitrary host path | Host OS / user | No (host shadows container dir) | Local source hot reload, read-only configs (`:ro`) |
| **tmpfs mount** | Host RAM | Kernel memory | No | `/tmp` in `--read-only` containers, ephemeral secrets |

For persistent database files, **named volumes** outperform bind mounts on two practical counts. First, on macOS and Windows Docker Desktop, bind mounts cross the virtualized filesystem layer (VirtioFS), adding I/O latency and occasionally breaking `fsync` or file-locking semantics that databases rely on. Second, named volumes decouple container file ownership from arbitrary host directory permissions and give you a consistent lifecycle through `docker volume` commands.

You also need to recognize **when not to use named volumes**. First, don't force named volumes onto local source trees that your IDE edits live or host configuration files (such as Nginx or Prometheus configs) tracked in Git—bind mounts (with `:ro` in production) are simpler and keep host files directly visible. Second, default `local` named volumes stay pinned to a single host's disk and won't follow containers across nodes in a cluster. When you move past a single host, see [Running stateful services on Docker Swarm with placement constraints](/en/posts/docker-swarm-stateful-storage-placement-constraints/) and [Designing stateful storage with Kubernetes PV, PVC, StorageClass, and StatefulSet](/en/posts/kubernetes-pv-pvc-storageclass-statefulset/).

## Reproducing Linux UID mismatch (Permission denied)

The Linux kernel evaluates file permissions using **numeric UIDs and GIDs**, not human-readable usernames like `appuser`. If a host `root` (`UID 0`) or developer account (`UID 1000`) creates a `drwxr-xr-x (755)` directory, and a non-root container running as `UID 10001` tries to write a file inside it, the VFS layer rejects the write immediately with `EACCES (Permission denied)`.

```mermaid
flowchart TD
    A["Host / volume directory<br/>Owner UID 0 (root), mode 755"] --> B["Non-root container process<br/>Attempts write as UID 10001"]
    B --> C["Linux kernel VFS permission check"]
    C -->|"UID mismatch & no other write bit"| D["EACCES: Permission denied (Exit 1)"]
```

To reproduce the exact error, I created a `root`-owned `/data/sub` directory (`755`) inside a volume and then attempted to write to it from an `alpine:3.21` container running as `--user 10001:10001`:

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

> Docker Desktop on macOS translates bind-mount ownership transparently through VirtioFS so container processes appear to own mounted host files. That hides UID mismatches during local Mac development until the exact same Compose file fails on a Linux CI runner or production server. Always design UID ownership for native Linux.
{: .prompt-warning }

Avoid the reflex to silence `Permission denied` errors with `chmod 777`. Making a data directory world-writable lets any unprivileged local process on the host tamper with or delete container state. Worse, security-sensitive runtimes such as PostgreSQL (`PGDATA`) and OpenSSH explicitly refuse to start if directory permissions are looser than `0700` or `0750`. Because the kernel only compares numeric IDs even when `/etc/passwd` inside the container has no matching username entry, running `ls -nd` on both the host path and the container mount point exposes the mismatch in seconds.

## Inheriting ownership with named volumes and fixing bind mounts

The cleanest fix for container write permissions depends on whether you're using a named volume or a bind mount.

### 1. Named volumes: pre-create and chown the mount path in your Dockerfile

When Docker mounts a **brand-new, empty named volume** into a container for the first time, it copies both the existing files and the **UID/GID ownership** from that path inside the image into the volume. Pre-creating `/data` and running `chown 10001:10001 /data` inside your Dockerfile lets non-root containers write immediately with no root entrypoint hacks. Keep in mind that Docker only runs this copy-on-init step for an empty volume—if you reuse an existing volume that already holds `root`-owned files, you must migrate or fix ownership explicitly.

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

### 2. Bind mounts: pass the host UID locally or pre-chown on Linux servers

Because bind mounts shadow whatever exists inside the container image, Docker doesn't copy image ownership onto the host directory. For local development bind mounts, pass your host UID and GID explicitly via `docker run --user "$(id -u):$(id -g)"` (or `user: "${UID:-1000}:${GID:-1000}"` in Compose). On Linux production servers, prepare the host directory ahead of time with `chown -R 10001:10001 /srv/app/data`, and always append `:ro` to read-only configuration mounts so a compromised container can't tamper with host config files.

If you deploy on SELinux-enforcing Linux distributions (such as RHEL, Fedora, or Rocky Linux), a container can still hit `Permission denied` even when numeric UIDs match perfectly. In those environments, append `:Z` for a private unshared bind mount or `:z` for a shared bind mount so Docker relabels the host directory's SELinux context safely. To inspect where Docker stores a named volume and which driver manages it, run `docker volume inspect <volume-name>` rather than guessing paths under `/var/lib/docker/`.

## Backing up and restoring named volumes with tar

Avoid touching `/var/lib/docker/volumes/` directly on the host filesystem. Instead, attach the named volume read-only (`:ro`) to a disposable `alpine` container and archive its contents into a host backup directory with `tar`:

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

Don't use `tar` directly against a running PostgreSQL or MySQL data directory: copying raw data files while transactions are in flight captures torn writes and produces corrupted backups. For live databases, always use engine-native tools (`pg_dump`, `pg_basebackup`, or `mysqldump`), or stop the database container cleanly before archiving the volume. Notice one helpful detail about the restore command above: because the disposable `alpine` helper container runs as `root`, `tar -xzf` preserves the original numeric UID/GID (`10001:10001`) and file mode bits recorded inside the archive, so your non-root application container can mount the restored volume and write to it immediately without an extra `chown` step. Finally, remember that `docker compose down -v` removes Compose-managed named volumes without confirmation—mark critical database volumes `external: true` so routine teardown commands can't wipe production state by mistake.

## Production checklist

Before deploying container volumes and bind mounts to a Linux host, verify these four items:

- [ ] Are persistent database files stored in named volumes while host-mounted configuration files use `:ro` (read-only) bind mounts?
- [ ] Does your Dockerfile pre-create mount directories and apply `chown 10001:10001` so empty named volumes automatically inherit non-root ownership?
- [ ] Did you align host directory ownership (`chown`) or container `--user` UIDs for Linux instead of papering over errors with `chmod 777`?
- [ ] For live production databases, are backups taken with `pg_dump`/`pg_basebackup` (or after cleanly stopping the container) rather than running `tar` on an active data volume?

{% linkpreview "https://docs.docker.com/engine/storage/" %}
{% linkpreview "https://docs.docker.com/engine/storage/volumes/#back-up-restore-or-migrate-data-volumes" %}
