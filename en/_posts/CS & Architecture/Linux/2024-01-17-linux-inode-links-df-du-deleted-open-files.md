---
title: "Linux inodes, links, and diagnosing df vs. du disk mismatches"
description: "Linux dentries, inodes, and data blocks, hard vs. symbolic links, why deleted open files keep df -h full, and df -i inode checks."
date: 2024-01-17 12:00:00 +0900
tags: [linux, storage, troubleshooting, backend]
alt_url: /posts/linux-inode-links-df-du-deleted-open-files/
mermaid: true
---

> Deleting a multi-gigabyte log file with `rm` doesn't free space in `df -h` if a running process still holds its file descriptor open. This post explains Linux's `dentry → inode → data block` layout, hard vs. symbolic links, how to recover space from deleted open files with `lsof +L1`, and how to catch `inode` exhaustion with `df -i`.

> Based on Linux Kernel 6.x (`ext4`/`xfs`, GNU Coreutils) behavior.
{: .prompt-info }

## 1. Separating file names, metadata, and data blocks

If you come from desktop file managers, it's easy to picture a file as one bundle containing its name, permissions, and bytes together. Linux filesystems deliberately split those responsibilities into three separate structures so multiple paths can reference the same underlying object and renames stay fast:

- **Directory entry (`dentry`)**: A lookup table mapping a human-readable file name to an integer `inode` number. On Linux, a directory is simply a special file whose payload is a list of these name-to-inode mappings.
- **`inode` (Index Node)**: The metadata record identified by its unique integer number within a filesystem. It stores file type, permission bits (`rwx`), numeric owner (`UID`/`GID`), byte size, timestamps (`atime`, `mtime`, `ctime`), hard-link count, and pointers (or extents in `ext4`/`xfs`) to the actual disk blocks. **The file name itself is never stored inside the `inode`.**
- **Data blocks**: The raw disk regions where the file's actual byte contents live.

```mermaid
flowchart TD
    A["Directory entry (app.log -> #1179789)"] -->|"References inode"| C["inode #1179789 (mode, size, links=2)"]
    B["Directory entry (app-hard.log -> #1179789)"] -->|"Same inode"| C
    C -->|"Block pointers"| D["Disk data blocks (file bytes)"]
    E["Symlink (app-soft.log -> #1179790)"] -->|"Stores target path string"| A
```

This three-layer split explains why `mv` moves a 20 GB database dump within the same filesystem in a few milliseconds: the kernel only updates the directory entries without copying a single data block. When you run `mv` across two different mount points or partitions, however, inode numbers belong to separate filesystems, so `mv` has to copy every byte to a newly allocated inode on the target filesystem and unlink the source afterward.

## 2. Hard links vs. symbolic links

Because names live outside the inode, Linux supports two fundamentally different link types. Creating both a hard link (`ln`) and a symbolic link (`ln -s`) to `app.log` on Debian 12 (Linux 6.12) shows how they behave at the inode level:

```bash
ls -li
```

```text
1179789 -rw-r--r-- 2 spark spark 18 Dec 20 04:43 app-hard.log
1179790 lrwxrwxrwx 1 spark spark 17 Dec 20 04:43 app-soft.log -> /tmp/demo/app.log
1179789 -rw-r--r-- 2 spark spark 18 Dec 20 04:43 app.log
```

Look closely at the first and third columns. Both `app.log` and `app-hard.log` point to inode `1179789` and share a link count of `2`. Neither name is the "primary" copy—they are equal directory entries referencing the exact same metadata and data blocks. By contrast, `app-soft.log` gets its own inode (`1179790`) whose payload is just the 17-byte path string `/tmp/demo/app.log`.

When you delete `app.log` with `rm`:
- `app-hard.log` drops its link count from `2` to `1` and still reads `hello linux inode` cleanly (exit code `0`).
- `cat app-soft.log` fails immediately with `No such file or directory` (exit code `1`) because the target path no longer resolves—a broken or **dangling link**.

| Dimension | Hard link (`ln`) | Symbolic link (`ln -s`) |
| :--- | :--- | :--- |
| **`inode` number** | Shares the target's `inode` | Allocates a new `inode` |
| **After `rm` on original** | Data stays intact while link count >= 1 | Breaks immediately (dangling link) |
| **Cross-filesystem** | Not allowed (`EXDEV` error) | Allowed (stores target path string) |
| **Directory links** | Disallowed for regular users (avoids cycles) | Allowed (used in `usr-merge` and atomic deploys) |

In production, symbolic links shine for atomic release switches (`/srv/current -> /srv/releases/20240117`) and cross-volume references, while hard links power space-efficient deduplicated backups (`rsync --link-dest`) where unchanged files share disk blocks across snapshots without doubling storage usage.

## 3. Why `df -h` stays full after `rm`

One of the most common midnight-outage surprises is deleting a 30 GB application log, running `df -h`, and seeing the disk still stuck at 100% while `du -sh *` reports only half the partition size. `df` and `du` disagree because they inspect completely different layers of the kernel:

- **`du` (Disk Usage)** recursively walks directory entries from your starting path and sums the sizes of files currently linked into the tree.
- **`df` (Disk Free)** queries the filesystem superblock directly (`statvfs`) for the total number of blocks the kernel still marks as allocated.

Inside the Linux kernel, an inode's data blocks are freed **only when two independent reference counts both reach zero**:

1. **On-disk link count (`i_nlink`)**: How many directory entries point to this inode.
2. **In-memory open count (`i_count`)**: How many active file descriptors across running processes hold this inode open.

Running `rm` invokes the `unlink()` syscall, which decrements `i_nlink` by 1 and removes the name from the directory. If NGINX, PostgreSQL, or a JVM still has that log file open for writing, `i_count` stays greater than zero. Because the name vanished from the directory tree, `du` stops counting it immediately—yet the kernel keeps every data block allocated (and the process even keeps appending new bytes to the invisible file) so `df -h` never drops.

In our Debian 12 (Linux 6.12) reproduction, a process opened a 10 MB `big.log` file and unlinked it while keeping the descriptor open. `du -sh` on the directory dropped straight to `4.0K`, while `/proc/<PID>/fd/` still exposed the open handle with a `(deleted)` marker:

```text
/proc/<PID>/fd/3 -> /tmp/demo/big.log (deleted)
```

## 4. Finding hidden open files with `lsof +L1` and reclaiming space

To find every deleted file still held open by a live process, run `lsof +L1` (files whose link count is less than 1). On minimal containers where `lsof` isn't installed, scan `/proc/*/fd` directly:

```bash
# 1. List deleted files still held open, along with PID and size in bytes
sudo lsof +L1 | grep deleted

# 2. Fallback when lsof isn't installed
sudo ls -l /proc/[0-9]*/fd 2>/dev/null | grep '(deleted)'

# 3. Cleanest fix: reload or restart the holding service so it closes the old FD
sudo systemctl reload nginx
```

Reloading NGINX (`SIGHUP` or `USR1` via `logrotate`) or restarting the owning application closes the old file descriptor, drops `i_count` to zero, and returns the gigabytes to `df -h` immediately.

If you can't restart the process right away during an active outage, you can truncate the open file descriptor in place through `/proc` to release its blocks without killing the process:

```bash
# Emergency relief: truncate an open deleted FD to 0 bytes without restarting the process
: > /proc/<PID>/fd/<FD_NUMBER>
```

> Truncating an open file is safe only when the application opens the log in `O_APPEND` mode. If the process writes using its current file offset without `O_APPEND`, the next write jumps back to the old multi-gigabyte offset and creates a sparse file—or breaks log shippers tracking byte offsets. Treat `/proc/<PID>/fd` truncation as emergency relief only, and configure `logrotate` (`copytruncate` or `postrotate` reload) as the permanent fix.
{: .prompt-warning }

## 5. Second trap: `No space left on device` with free blocks (`df -i`)

Sometimes `df -h` shows 40% free space, `lsof +L1` is completely empty, and yet creating a 1-byte file or starting a container still fails with `No space left on device` (`ENOSPC`). The culprit is almost always **inode exhaustion**.

Traditional filesystems such as `ext4` pre-allocate a fixed total number of inodes when the partition is formatted (`mkfs.ext4`). If a misbehaving cron job, PHP session directory, mail spool, or build cache drops millions of tiny 100-byte files onto disk, you burn through 100% of the inode table long before filling the gigabytes of data blocks.

```bash
# 1. Check inode utilization (IUse%) per mounted filesystem
df -i

# 2. Find the top 10 directories holding the highest number of files under /var
sudo find /var -xdev -printf '%h\n' | sort | uniq -c | sort -rn | head -n 10
```

Passing `-xdev` keeps `find` from crossing into other mounts like `/proc` or network volumes. Once you locate the runaway directory, purge expired files in batches (`find /path -type f -mtime +7 -delete` instead of `rm *`, which hits `Argument list too long`) and add a TTL or rotation policy.

In Docker hosts, accumulated `overlay2` container layers and unrotated JSON logs routinely consume both blocks and inodes at the same time; see [Fixing Docker disk bloat from overlay2 and container logs](/en/posts/docker-disk-bloat-overlay2-log-rotation-cleanup/) for container-specific cleanup steps.

## 6. Triage matrix and operational checklist

When a disk alert fires, run through this matrix before deleting anything blindly:

| Symptom | First command | Root cause | Recommended fix |
| :--- | :--- | :--- | :--- |
| `df -h` at 100%, `du -sh` much lower | `lsof +L1` | Deleted open files (`i_count > 0`) | Reload/restart holding process or emergency `: > /proc/<PID>/fd/<FD>` |
| `df -h` has space, writes fail with `ENOSPC` | `df -i` | Inode table 100% full from tiny files | Find top file-count directories, batch-delete, add TTL |
| Both `df -h` and `du -sh` at 100% | `du -xh --max-depth=1 /var` | Large active logs, DBs, or images | Enforce `logrotate`/`journald` caps or expand volume |
| `df -h` drops after unmount | `findmnt` | Files hidden underneath a mount point | Unmount or inspect underlying mount directory |

Notice that last edge case: if a process wrote gigabytes into `/mnt/data` *before* the external disk was mounted on top of `/mnt/data`, `du` only sees the mounted disk's contents while `df` on `/` still counts the hidden files underneath.

- [ ] **Truncate instead of `rm` on live logs**: Use `truncate -s 0 <file>` or `logrotate` rather than deleting files a running daemon still holds open.
- [ ] **Alert on both `df -h` and `df -i`**: Monitor inode usage (`IUse%`) alongside block usage so tiny-file leaks page before 100%.
- [ ] **Audit symlinks in deployments**: Confirm release cleanup scripts don't remove a target directory while an active symlink still points to it.
- [ ] **Cap container and daemon logs**: Set `max-size` and `max-file` on Docker's `json-file` driver and `SystemMaxUse=` in `journald`.

### References

{% linkpreview "https://man7.org/linux/man-pages/man7/inode.7.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man2/unlink.2.html" %}

{% linkpreview "https://man7.org/linux/man-pages/man1/df.1.html" %}
