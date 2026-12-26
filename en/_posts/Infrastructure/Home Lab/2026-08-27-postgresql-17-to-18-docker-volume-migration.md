---
title: "Moving PostgreSQL 17 data to the PostgreSQL 18 Docker image"
description: "See why postgres:18 exits with a volume at /var/lib/postgresql/data, then move PostgreSQL 17 roles and data to a new volume with pg_dumpall and verify it."
date: 2026-08-27 10:00:00 +0900
tags: [postgresql, docker, docker-compose, homelab, troubleshooting]
alt_url: /posts/postgresql-17-to-18-docker-volume-migration/
---

> Changing `postgres:17` to `postgres:18` isn't enough to upgrade an existing Compose service. Version 18 expects its volume at `/var/lib/postgresql`, and the version 17 data has to be migrated separately.

> I tested this in December 2026 with the official Debian images for PostgreSQL 17.12 and 18.7. PostgreSQL 19.0 uses the same volume layout. The migration covers two application roles and two small databases, so it doesn't measure how long a large database takes.
{: .prompt-info }

---

## 1. The error after changing only the image tag

Through PostgreSQL 17, a typical Compose file mounted the data directory directly:

```yaml
services:
  postgres:
    image: postgres:17
    volumes:
      - postgres_data:/var/lib/postgresql/data
```

If you change only the tag to `postgres:18`, the container exits with code `1`. These are the relevant lines from the log:

```text
Error: in 18+, these Docker images are configured to store database data in a
       format which is compatible with "pg_ctlcluster" (specifically, using
       major-version-specific directory names).
       ...
       Counter to that, there appears to be PostgreSQL data in:
         /var/lib/postgresql/data
```

With `restart: unless-stopped`, this can look like a restart loop. Run `docker compose logs postgres` to find the message above.

Two changes overlap here. The image stores its data in a different place, and a new PostgreSQL major version can't open the old version's data directory. Fixing the path solves only the first problem.

I tried each combination of volume and mount path:

| Image | Volume contents | Mount path | Result |
| :--- | :--- | :--- | :--- |
| `postgres:18` | Version 17 data | `/var/lib/postgresql/data` | Exit code 1 |
| `postgres:18` | Empty | `/var/lib/postgresql/data` | Exit code 1 |
| `postgres:18` | Version 17 data | `/var/lib/postgresql` | Exit code 1 |
| `postgres:18` | Empty | `/var/lib/postgresql` | Starts |

The second row matters even if you have no data to migrate. **A new installation also fails with the old mount path.** Since `postgres:latest` now points past version 18, copying an older Compose example can trigger the same error.

---

## 2. PGDATA now includes the major version

Print the default data path from both images to see the change:

```bash
docker run --rm postgres:17 sh -c 'echo $PGDATA'
docker run --rm postgres:18 sh -c 'echo $PGDATA'
```

```text
/var/lib/postgresql/data
/var/lib/postgresql/18/docker
```

The image's declared `VOLUME` also moved up from `/var/lib/postgresql/data` to `/var/lib/postgresql`. With the major version in the path, one volume can hold a directory for each version side by side. That helps `pg_upgrade --link`, which uses hard links and needs both clusters on the same file system.

Don't move a version 17 volume to the parent path without also changing `PGDATA`. The version 17 image still declares `/var/lib/postgresql/data` as a volume. If you mount only the parent, Docker creates a separate unnamed volume for `data`:

```text
postgres_data                      -> /var/lib/postgresql
6e017f5c940c4354df6ed24e2275bca7…  -> /var/lib/postgresql/data
```

I created a table in this setup, removed the container, and started it again with the same settings. Docker attached a new anonymous volume, and the table was gone from view. Keep the version and path together: use `/var/lib/postgresql/data` for 17 and `/var/lib/postgresql` for 18. To adopt the new layout on 17, the image documentation has you set `PGDATA=/var/lib/postgresql/17/docker` and move the existing files there.

---

## 3. Choosing pg_dumpall or pg_upgrade

There are two common ways to move the data between major versions.

| Question | `pg_dumpall` | `pg_upgrade` |
| :--- | :--- | :--- |
| How does it work? | Exports SQL and runs it on a new server | Converts an existing cluster for the new version |
| What does it need? | A running old server and a new server | PostgreSQL binaries for both versions |
| What happens to the source? | The old volume stays unchanged | With `--link`, the old cluster isn't safe to use after the new server starts |
| When does it fit? | Small homelab databases that can stop briefly | Large databases where reloading takes too long |

Each official image contains binaries for one major version. To run `pg_upgrade`, you need an image with both. PostgreSQL 18 also enables data checksums by default when `initdb` creates a cluster. If your version 17 cluster doesn't use checksums, you need to create the new cluster with a matching setting before running `pg_upgrade`.

Most databases behind homelab apps are small, so I use `pg_dumpall` here. It moves the roles and password hashes along with the databases. It also leaves the original volume alone, which makes a rollback easier.

---

## 4. Moving the data to a new volume

These commands assume that both the Compose service and the container are named `postgres`. Stop every app that writes to the database first. Anything written after the dump won't reach the new server.

### Export from version 17

```bash
docker exec postgres pg_dumpall -U postgres > all17.sql
echo $?
tail -n 3 all17.sql
```

Check for exit code `0` and the line `PostgreSQL database cluster dump complete` near the end of the file. The dump contains all of your data and the password hashes for every role. Keep it out of Git and restrict who can read it.

The PostgreSQL documentation recommends using the newer version's `pg_dumpall` when possible. I used the version 17 tool to avoid another container, and it restored this small dataset correctly. If you use extensions or more complex objects, connect the version 18 image's `pg_dumpall` to the version 17 server instead.

If `POSTGRES_USER` has another value, replace `postgres` after `-U` in the commands below.

### Change the Compose file

Remove the old container without deleting its volume. Don't add `-v` to this command:

```bash
docker compose down
```

Then change the image, volume name, and mount path together:

```diff
 services:
   postgres:
-    image: postgres:17
+    image: postgres:18
     volumes:
-      - postgres_data:/var/lib/postgresql/data
+      - postgres18_data:/var/lib/postgresql

 volumes:
-  postgres_data:
+  postgres18_data:
```

The new volume name protects the original data. If you reuse the old name, version 18 finds the version 17 files and refuses to start.

### Restore into version 18

```bash
docker compose up -d --wait postgres
until docker exec postgres pg_isready -h 127.0.0.1 -U postgres; do sleep 1; done
docker exec -i postgres psql -X -U postgres -d postgres < all17.sql > restore.log 2>&1
echo $?
grep -E 'ERROR|FATAL|error:' restore.log
```

Without a health check, `--wait` only confirms that the container is running. The `pg_isready` loop waits for a TCP connection so the restore doesn't start during initialization. If the loop doesn't finish, press `Ctrl+C` and check `docker compose logs postgres`.

The exit code should be `0`. My restore also left this one message:

```text
ERROR:  role "postgres" already exists
```

The new container had already created that role, so the message is expected. `psql` continues with the next statement. Investigate any other error before reconnecting your apps. A nonzero exit code means the restore failed. But `psql` can also continue after an SQL error and return `0`, so **check both the exit code and the log**. If the message above is missing altogether, the dump may not have run.

The dump also contains the old administrator's password. Even if you put a different password in the new `.env`, the version 17 password applies after the restore.

Finally, collect statistics for the query planner:

```bash
docker exec postgres vacuumdb -U postgres --all --analyze-in-stages
```

---

## 5. Checking data and permissions

A running container doesn't prove that the migration worked. I compared these values with the source:

| Check | Version 17 source | Version 18 restore |
| :--- | :--- | :--- |
| Rows in `gitea.repo` | 1,000 | 1,000 |
| Next sequence value | 1,001 | 1,001 |
| Rows in `outline.doc` | 250 | 250 |
| Database owners | One role per app | Same |
| Login with existing passwords | Works | Works |

Use these commands to check database owners and the active data directory on your server:

```bash
docker exec postgres psql -U postgres -Atc \
  "select datname, pg_get_userbyid(datdba) from pg_database where not datistemplate"
docker exec postgres psql -U postgres -Atc "show data_directory"
```

The second command should print `/var/lib/postgresql/18/docker`.

Next, recreate the container and query the same data again. A wrong volume path often stays hidden until this step.

```bash
docker compose down
docker compose up -d --wait postgres
```

Test app passwords from outside the container or from another container. The official image's default `pg_hba.conf` allows local connections inside the container without a password.

---

## 6. Rollback and final checks

To roll back, stop version 18 and restore `postgres:17` with `postgres_data:/var/lib/postgresql/data`. After my migration, I reattached the version 17 volume and could still read all 1,000 rows. Version 17 won't contain anything your apps wrote after the switch, though. Finish your checks before you allow writes again.

> `postgres:latest` moves when a new major version is released. Pin a major version such as `postgres:18`, and plan the next major upgrade together with a backup.
{: .prompt-warning }

- [ ] Did you stop the apps before the dump and find the completion message at the end?
- [ ] Does version 17 use `/var/lib/postgresql/data`, and version 18 use `/var/lib/postgresql`?
- [ ] Is the restore exit code `0`, with `role "postgres" already exists` as the only error in `restore.log`?
- [ ] Do row counts, owners, and app logins match the source?
- [ ] Does the data remain after you recreate the container?
- [ ] Have you decided how long to keep the old volume and dump file?

For one PostgreSQL server shared by several apps, see my [homelab PostgreSQL and Redis stack](/en/posts/homelab-v2-postgresql-redis-database-stack/).

{% linkpreview "https://github.com/docker-library/postgres/pull/1259" %}
{% linkpreview "https://www.postgresql.org/docs/18/upgrading.html" %}
