---
title: "Linux users, groups, file permissions, umask, SUID, and sudo"
description: "How Linux checks numeric UID/GID permissions, file vs. directory rwx bits, umask defaults, SUID/SGID/Sticky Bit, and safe sudoers."
date: 2024-01-24 12:00:00 +0900
tags: [linux, security, configuration, backend]
alt_url: /posts/linux-users-groups-permissions-umask-sudo/
mermaid: true
---

> Getting `Permission denied` on a file that clearly shows `r` permission—or hitting ownership mismatches on a Docker bind mount—usually traces back to numeric `UID`/`GID` checks and directory execute (`x`) bits. This post covers how Linux evaluates permissions, how `umask` computes defaults, when `SUID`/`SGID`/`Sticky Bit` apply, and how to design least-privilege `sudo` rules without resorting to `chmod 777`.

> Based on Linux Kernel 6.x (Debian 12 / Ubuntu 24.04 LTS, POSIX permissions, and `sudo`).
{: .prompt-info }

## 1. The kernel checks numeric `UID` and `GID`, not usernames

When `ls -l` prints `spark spark` or `www-data www-data`, it's easy to assume Linux matches permissions by username string. Inside the kernel, however, every file inode stores only **integer `UID` (User ID) and `GID` (Group ID)** values. User-space utilities such as `ls`, `id`, and `ps` translate those numbers into human-readable names by looking them up in `/etc/passwd` and `/etc/group`.

- **`/etc/passwd`** (`644`, world-readable): Stores username, numeric `UID`, primary `GID`, home directory, and login shell.
- **`/etc/shadow`** (`640`/`600`, `root` or `shadow` group only): Isolates hashed passwords and expiration policies so unprivileged users can't read hashes for offline cracking.
- **`/etc/group`** (`644`): Maps group names to numeric `GID` values and lists supplementary group memberships.

This integer-based design is the root cause behind most Docker bind-mount permission conflicts. Suppose your host account is `namju` with `UID 1000`, and a container runs `appuser` with `UID 1000`. Even though the names differ, the kernel treats them as the exact same owner. Conversely, if the container runs as `UID 1001` against a `644` host file owned by `1000`, writes fail with `EACCES` immediately. For container-specific fixes, see [Resolving Docker volume and bind mount permission issues](/en/posts/docker-volume-bind-mount-permission/) and [Running Docker containers as non-root with Trivy scanning](/en/posts/docker-security-non-root-trivy/).

When a process attempts to open, modify, or execute a file, the kernel evaluates permission bits in a strict top-down order:

```mermaid
flowchart TD
    A["Process access check (eUID / eGID)"] -->|"eUID == 0 (root)"| B["Allow (subject to capabilities)"]
    A -->|"eUID == file UID"| C["Check User bits (rwx) only"]
    A -->|"Group matches"| D["Check Group bits (rwx) only"]
    A -->|"Otherwise"| E["Check Other bits (rwx)"]
```

One detail catches many engineers off guard: **evaluation stops at the first matching category**. If a file's permissions are `044` (owner `---`, group `r--`, other `r--`), the file's own owner matches the `User` branch and is denied read access—even though `Other` has `r`. The kernel never falls through from `User` to `Group` or `Other`.

## 2. How `rwx` differs between files and directories

When `Permission denied` appears on a readable file, the missing bit is frequently on one of its parent directories rather than the file itself. The three bits `r`, `w`, and `x` carry completely different meanings on files vs. directories:

| Bit (octal) | On a regular file | On a directory |
| :--- | :--- | :--- |
| **`r` (4)** | Read file contents (`cat`, `head`) | List entry names inside (`ls`) |
| **`w` (2)** | Modify or overwrite file contents | **Create, delete, or rename** entries inside (`touch`, `rm`, `mv`) |
| **`x` (1)** | Execute binary or script | **Traverse (`cd`) and resolve inodes** inside |

Two practical consequences follow directly from this table:

1. **Missing `x` on any parent directory blocks every path below it**: Even if `/srv/app/config.yml` has mode `644`, setting `/srv/app` to `644` (removing directory `x`) prevents non-root users from `cd`-ing in or reading `config.yml` by full path. In our Linux 6.12 verification, removing `x` from a test directory (`chmod 644 dir`) immediately turned `cat dir/file` into `Permission denied` (`exit 1`) even though `file` remained `644`.
2. **Deleting a file depends on the directory's `w` bit, not the file's own permissions**: A user with `wx` on a directory can `rm` a read-only (`444`) file owned by someone else inside that directory (unless Sticky Bit is set). Removing a file modifies the directory's entry list, not the file's data blocks.

## 3. How `umask` sets default permissions

Every newly created file or directory starts from a base mode requested by the creating process—`0666` for regular files (no execute bit by default for safety) and `0777` for directories. The kernel then clears any bits enabled in the process's **`umask`** (`base & ~umask`) to produce the final permission bits.

Testing `umask 0022` against `umask 0002` on Debian 12 (Linux 6.12) demonstrates the exact bitmask result:

```bash
umask 0022; touch f22; mkdir d22
umask 0002; touch f02; mkdir d02
ls -ld f22 d22 f02 d02
```

```text
drwxrwxr-x 2 spark spark 6 Dec 20 04:43 d02
drwxr-xr-x 2 spark spark 6 Dec 20 04:43 d22
-rw-rw-r-- 1 spark spark 0 Dec 20 04:43 f02
-rw-r--r-- 1 spark spark 0 Dec 20 04:43 f22
```

- **`umask 0022`** (traditional system default): Produces `644` files and `755` directories. Only the owner can write; group members and others get read-only access.
- **`umask 0002`** (shared team or deployment directories): Produces `664` files and `775` directories so members of the same group can collaborate without `chmod 777`.
- **`umask 0077`** (secrets, backup scripts, private keys): Produces `600` files and `700` directories, blocking all group and world access by default.

Remember that `umask` is a per-process attribute inherited by child processes—setting it in your interactive `~/.bashrc` doesn't change the `umask` of a `systemd` service (which uses `UMask=` inside `[Service]`).

## 4. Special permission bits: `SUID`, `SGID`, and `Sticky Bit`

Three special bits sit in front of the standard 9-bit `rwxrwxrwx` mask (forming 4-digit octal modes like `2775` or `1777`). Checking `/usr/bin/passwd` and `/tmp` on Debian 12 shows two of them in everyday use:

```bash
ls -ld /usr/bin/passwd /tmp
```

```text
-rwsr-xr-x 1 root root 68248 Dec 14  2025 /usr/bin/passwd
drwxrwxrwt 1 root root   129 Dec 20 04:43 /tmp
```

| Special bit (octal) | Display | Target | Effect and common production use |
| :--- | :--- | :--- | :--- |
| **`SUID` (`4000`)** | User `x` -> `s` | Executable binary | Runs with the file owner's effective UID (`eUID`), letting `/usr/bin/passwd` update `/etc/shadow` |
| **`SGID` (`2000`)** | Group `x` -> `s` | File or directory | On a directory, new files and subdirs **inherit the directory's group** automatically |
| **`Sticky Bit` (`1000`)** | Other `x` -> `t` | Directory | Even when everyone has `w`, only the **file owner (or `root`)** can delete or rename files inside (`/tmp`) |

When multiple engineers or CI runners deploy into a shared directory like `/srv/app`, avoid `chmod -R 777`. Instead, create a dedicated `deploy` group, assign ownership with `chown -R root:deploy /srv/app`, apply **`chmod 2775 /srv/app`** (SGID), and set `umask 0002`. Every new artifact inherits the `deploy` group automatically while keeping world write access closed.

## 5. Least-privilege `sudo` design without `chmod 777`

When an automation user or operator needs to restart a single service or reload NGINX, granting `ALL=(ALL) NOPASSWD: ALL` hands out full root control over the host. Instead, isolate each narrow rule in its own drop-in file under `/etc/sudoers.d/` using `visudo`:

```bash
# Edit a dedicated drop-in file with syntax checking enabled
sudo visudo -f /etc/sudoers.d/deploy-app
```

```text
# /etc/sudoers.d/deploy-app
# Allow deploy user to restart or check only myapp.service
deploy ALL=(root) NOPASSWD: /usr/bin/systemctl restart myapp.service, /usr/bin/systemctl status myapp.service
```

```bash
# Verify syntax across /etc/sudoers and all /etc/sudoers.d/* files
sudo visudo -c
```

**Know when not to grant `sudo`.** Never allow `NOPASSWD` on interactive editors (`vim`, `nano`, `less`), file archivers (`tar`), or language runtimes (`python3`, `bash`, `node`). Any command that supports shell escapes or arbitrary code execution lets a user spawn a root shell (`:!bash`) immediately. Likewise, if a daemon only needs to bind privileged ports 80/443, assign the narrow Linux capability `CAP_NET_BIND_SERVICE` (`AmbientCapabilities=` in `systemd` or `setcap`) rather than running the process under `sudo` or `root`.

## 6. Production pitfalls and checklist

> **Never edit `/etc/sudoers` directly with `vim` or `nano`.** A single typo breaks `sudo` parsing for every user on the machine and can permanently lock you out of a cloud VM that disables direct root SSH login. Always edit through `visudo`, keep your active root/SSH session open, and test `sudo -l` from a second terminal before closing the first.
{: .prompt-warning }

- [ ] **Inspect the entire path**: When `Permission denied` hits, run `namei -l <full-path>` to verify `x` on every parent directory from `/` downward.
- [ ] **Replace `chmod 777` with group + SGID**: Use a dedicated group and `chmod 2775` for shared team or deployment directories.
- [ ] **Lock down credentials and keys**: Enforce `600` on SSH private keys (`.ssh/id_*`) and `600`/`640` on `.env` or secret config files so `Other` can't read them.
- [ ] **Audit `/etc/sudoers.d/`**: Confirm drop-in files have mode `0440`, pass `visudo -c`, and never whitelist shell-escape commands or overly broad wildcards (`*`).

### References

{% linkpreview "https://man7.org/linux/man-pages/man7/credentials.7.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/umask.2.html" %}

{% linkpreview "https://www.sudo.ws/docs/man/sudoers.man/" %}
