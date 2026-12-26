---
title: "Gitea Docker volumes and SSH ports: standard vs. rootless"
description: "Reproduce how rootless volume paths on the standard Gitea image leave repositories in an anonymous volume, then recover the data and fix the SSH port."
date: 2026-12-23 10:00:00 +0900
tags: [git, docker, docker-compose, homelab, troubleshooting]
alt_url: /posts/gitea-docker-rootless-image-volume-ssh-paths/
mermaid: true
---

> Mounting `/var/lib/gitea` on `gitea/gitea:latest` appears to work, but the repositories go to a different volume. I reproduced the point where they seem to disappear after `docker compose down`, then recovered them from the old volume.

> I ran Gitea 28.5.0 with the `latest` and `latest-rootless` tags, PostgreSQL 18, and Docker Compose v5.8.1 in a local environment.
{: .prompt-info }

---

## 1. A wrong volume path that looks fine

While reviewing my homelab Compose files, I found an image and a set of volume paths that didn't belong together:

```yaml
services:
  gitea:
    image: gitea/gitea:latest
    environment:
      GITEA__server__SSH_PORT: 2222
      GITEA__server__SSH_LISTEN_PORT: 2222
    ports:
      - "2222:2222"
    volumes:
      - gitea_data:/var/lib/gitea
      - gitea_config:/etc/gitea
```

The YAML is valid. The web page opens, and you can create repositories and push commits. But `/var/lib/gitea` and `/etc/gitea` are the paths used by the **rootless image**. The standard image stores its data in `/data`.

The container's actual mounts show a third volume that isn't in the Compose file. I left the Compose project prefix out of the volume names below:

```bash
docker inspect gitea --format \
  '{{range .Mounts}}{{.Name}} -> {{.Destination}}{{println}}{{end}}'
```

```text
874dadc16e74ee4098430e39ae45464f… -> /data
gitea_config                       -> /etc/gitea
gitea_data                         -> /var/lib/gitea
```

The standard image declares `/data` as a `VOLUME`. Since the Compose file didn't mount that path, Docker created an unnamed volume. My test repository was stored at `/data/git/repositories/demo/hello.git`, while both named volumes were empty.

This affects backups too. You could back up `gitea_data` every night and save an empty volume each time.

---

## 2. Paths and ports in the two images

The tags look similar, but the images use different startup users, storage paths, and SSH servers.

| Item | `latest` | `latest-rootless` |
| :--- | :--- | :--- |
| Container startup user | root | `1000:1000` |
| Repositories | `/data/git/repositories` | `/var/lib/gitea/git/repositories` |
| Configuration | `/data/gitea/conf/app.ini` | `/etc/gitea/app.ini` |
| Volumes to mount | `/data` | `/var/lib/gitea`, `/etc/gitea` |
| SSH port in the container | 22 | 2222 |
| SSH server | OpenSSH | Gitea's built-in server |

The standard image still runs the Gitea process as `git`, but it needs root to initialize the container and run OpenSSH. The rootless image starts as UID 1000.

The SSH settings cause similar confusion. `GITEA__server__SSH_LISTEN_PORT` changes a value in Gitea's `app.ini`. In the standard image, OpenSSH accepts the connections and doesn't read that value. It uses an `sshd_config` generated from separate container variables.

With the settings above, only port 22 was listening inside the standard container. Port 2222 on the host didn't return an SSH response. The rootless image returned its host keys on port 2222 with the same settings.

---

## 3. When the repositories seem to disappear

An anonymous volume doesn't cause a visible problem right away. I connected Gitea to PostgreSQL and tested which Compose commands changed the volume.

| Command | Volume at `/data` | Repository request |
| :--- | :--- | :--- |
| First `up -d` | Volume A | HTTP 200 |
| `up -d --force-recreate gitea` | Volume A | HTTP 200 |
| `down`, then `up -d` | New volume B | HTTP 500 |

When `docker compose up` replaces a container, it carries over the old container's anonymous volumes. You can update the image several times without noticing the mistake. `down` removes the container, so the next `up` has nothing to carry over.

```mermaid
flowchart TD
    A["First run: anonymous volume A"] --> B["up replaces the container"]
    B --> C["Volume A is reused"]
    C --> D["down removes the container"]
    D --> E["up again: new volume B"]
    E --> F["Repository is in the DB<br/>files are missing"]
```

The HTTP 500 came from a mismatch between the two stores. PostgreSQL still had the users and repository list, but the new volume didn't have the Git files. If Gitea lists a repository but can't open its contents, check for this condition.

If you've only run `down`, volume A still exists. It isn't attached to a container, however, so cleanup commands can delete it.

> Don't run `docker compose down -v`, `docker volume prune`, or `docker system prune --volumes` until you've checked your volumes. By default, `docker volume prune` removes unused **anonymous volumes**.
{: .prompt-danger }

---

## 4. Finding and recovering the old volume

If you haven't run `down`, the volume mounted at `/data` in the current container is the original:

```bash
docker inspect gitea --format \
  '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}'
```

If the container already has a new volume, search the unattached volumes for Gitea repositories. This command mounts each volume as read-only:

```bash
for v in $(docker volume ls -qf dangling=true); do
  docker run --rm -v "$v":/v:ro alpine \
    test -d /v/git/repositories && echo "$v"
done
```

This search doesn't list the volume attached to the current container. Compare the repository names and modification times in the volumes it finds with those in the current `/data` volume. Commits pushed after the switch may be in the new volume, so your data could be split. Don't delete either volume yet.

Next, stop Gitea and copy the original into a named volume. Compose adds the project name to the volume's real name. Use `docker volume ls` to find a name such as `development_gitea_data`.

```bash
docker compose stop gitea

OLD_VOLUME=replace-with-volume-id
NEW_VOLUME=development_gitea_data

docker volume inspect "$OLD_VOLUME" "$NEW_VOLUME" >/dev/null &&
docker run --rm \
  -v "$OLD_VOLUME":/from:ro \
  -v "$NEW_VOLUME":/to \
  alpine sh -c 'test -z "$(ls -A /to)" && cp -a /from/. /to/ && ls /to'
```

The command copies files only when both volumes exist and the target is empty. A wrong name produces a `no such volume` error. A successful copy prints `git`, `gitea`, and `ssh`. If you see neither an error nor any output, check whether the target already contains files.

`cp -a` keeps the owners and permissions, and the source volume stays unchanged. Back up PostgreSQL at the same point in time. You need both backups to restore the repository list and Git files together.

---

## 5. Matching the Compose file to the image

If you already run the standard image, the simplest fix is to keep it and correct the path and port:

```diff
 services:
   gitea:
     image: gitea/gitea:latest
     environment:
       GITEA__server__SSH_PORT: 2222
-      GITEA__server__SSH_LISTEN_PORT: 2222
     ports:
-      - "2222:2222"
+      - "2222:22"
     volumes:
-      - gitea_data:/var/lib/gitea
-      - gitea_config:/etc/gitea
+      - gitea_data:/data
```

Leave `SSH_PORT` at 2222 because Gitea uses it in the clone URL. Only the port inside the container changes to 22.

For a new server with no data, you can choose the rootless image. The original volumes and ports are correct for it, so only the image tag changes:

```yaml
services:
  gitea:
    image: gitea/gitea:latest-rootless
    environment:
      GITEA__server__SSH_PORT: 2222
      GITEA__server__SSH_LISTEN_PORT: 2222
    ports:
      - "2222:2222"
    volumes:
      - gitea_data:/var/lib/gitea
      - gitea_config:/etc/gitea
```

I don't recommend changing only the tag on an existing standard installation. The directory layout and the paths inside `app.ini` are different, so that move needs its own migration. I tested only the recovery that keeps the standard image.

---

## 6. Checking recreation and SSH clone

After the change, make sure a named volume is mounted at `/data`. Then repeat the `down` and `up` sequence that exposed the problem.

```bash
docker compose up -d
docker inspect gitea --format \
  '{{range .Mounts}}{{.Name}} -> {{.Destination}}{{println}}{{end}}'

docker compose down
docker compose up -d
```

In my test, the repository request returned HTTP 200 after the recovery and again after recreation. An SSH clone with a registered key also worked:

```bash
git clone ssh://git@git.example.com:2222/demo/hello.git
```

- [ ] Does `docker inspect` show a named volume at the data path?
- [ ] Does the standard image use `/data`, or the rootless image use `/var/lib/gitea` and `/etc/gitea`?
- [ ] Does the public SSH port point to the port that's listening in the container?
- [ ] Can you open repository files after `down` and `up`?
- [ ] Do you back up the data volume and PostgreSQL together?

Keep the original anonymous volume until you've made a new backup and tested restoring it. For the rest of the setup, including Authelia login and an Actions runner, see [Gitea with a rootless runner](/en/posts/gitea-rootless-docker-actions-runner-cicd/).

{% linkpreview "https://docs.gitea.com/installation/install-with-docker" %}
{% linkpreview "https://docs.gitea.com/installation/install-with-docker-rootless" %}
