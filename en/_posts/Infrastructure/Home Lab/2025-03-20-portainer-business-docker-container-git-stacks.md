---
title: "Managing Docker stacks with Portainer Business and GitOps"
description: "Deploy Portainer Business Edition for free on up to 3 nodes and wire GitHub webhooks to automate Docker Compose stack updates on a homelab."
date: 2025-03-20 10:00:00 +0900
tags: [docker, docker-compose, homelab, ci-cd, automation]
alt_url: /posts/portainer-business-docker-container-git-stacks/
mermaid: true
---

> Managing a growing homelab over SSH and manual `docker compose up -d` commands gets tedious fast. Using Portainer's **Take 3 Nodes Free** license, you can run **Portainer Business Edition (EE)** at zero cost and wire a private GitHub repository (`macmini-gitops-infra`) to webhook-driven GitOps stack deployments.

> **Note:** This post describes my setup as of March 2025. For the stacks and networks I use now, see [my nine-stack homelab setup](/en/posts/homelab-docker-compose-stacks-network-design/).
{: .prompt-info }

## 1. Why Portainer Business Edition over CE and when not to use it

Most people default to Portainer Community Edition (CE) on a homelab because it's open source. What many miss is that Portainer offers its commercial **Business Edition (EE)** permanently free for up to three nodes under the **Take 3 Nodes Free** program for personal homelabs, students, and small setups.

| Feature | Portainer Community (CE) | Portainer Business (EE, 3 Nodes Free) |
| :--- | :--- | :--- |
| **License cost** | Open source (free) | Free forever up to 3 nodes |
| **Git webhook auto-deploy** | Polling only (5-minute interval) or limited | Native instant webhook redeployment |
| **Git credentials & access** | Basic PAT auth | Granular saved credentials and branch controls |
| **Activity logs (audit trail)** | Not included | Tracks every container action and exec session |
| **Registry management** | Basic registry login | Private registry caching and extra controls |
| **RBAC** | Simple admin/user split | Role-based team and user permissions |

A personal Mac mini or small homelab cluster rarely exceeds three nodes, so you get every enterprise feature for \$0. For real GitOps—where pushing a `compose.yaml` edit triggers a stack update in seconds instead of waiting on a 5-minute polling loop—EE's native webhook support is the main reason to start with it.

**When not to use Portainer**: If you already manage your entire server declaratively with Ansible, NixOS, or Kubernetes (k3s + ArgoCD), adding Portainer introduces a second control plane that can drift from your IaC state. It shines when you want Docker Compose simplicity with a visual UI and lightweight GitOps.

## 2. GitOps deployment architecture

When I commit a change to `compose.yaml` and push to GitHub, a webhook hits Portainer through Nginx Proxy Manager, and Portainer pulls the latest commit and reconciles the stack over the host Docker socket:

```mermaid
flowchart TD
    Dev["Local Machine (git push)"]
    GitRepo["Private GitHub Repo (macmini-gitops-infra)"]
    NPM["Nginx Proxy Manager (HTTPS / WebSocket)"]
    Portainer["Portainer Business EE (9000 / portainer_data)"]
    DockerSock["Docker Engine (/var/run/docker.sock)"]
    Stacks["GitOps Stacks (Monitoring / Storage)"]

    Dev -->|"1. Push compose.yaml"| GitRepo
    GitRepo -->|"2. Webhook POST"| NPM
    NPM -->|"3. Proxy pass"| Portainer
    Portainer -->|"4. Pull and reconcile"| DockerSock
    DockerSock -->|"5. Recreate containers"| Stacks
```

## 3. Claiming the 3 Nodes Free license

Grab your license key before spinning up the container—it takes about a minute:

1. Open Portainer's [Take 3 Nodes Free](https://www.portainer.io/take-3) page.
2. Submit your name and email address.
3. Copy the 25-character license key (`XXXX-XXXX-XXXX-...`) from your inbox and store it in your password manager.

## 4. Deploying Portainer Business with Docker Compose

Start directly with the `portainer/portainer-ee:latest` image rather than migrating from CE later.

### Write `compose.yaml`

Create a management stack directory (for example, `~/homelab/portainer`) and add `compose.yaml`:

```yaml
# compose.yaml (Portainer Business EE stack)
name: homelab-management

services:
  portainer:
    image: portainer/portainer-ee:latest
    container_name: portainer
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    ports:
      - "127.0.0.1:9000:9000"       # Bind to loopback only (block direct LAN/WAN exposure)
      - "127.0.0.1:9443:9443"       # Optional direct HTTPS port
    volumes:
      - /etc/localtime:/etc/localtime:ro
      - /var/run/docker.sock:/var/run/docker.sock:rw # Host Docker daemon socket
      - portainer_data:/data        # Persist users, stacks, and EE license
    networks:
      - npm-network                 # Shared bridge with Nginx Proxy Manager

volumes:
  portainer_data:
    name: portainer_data

networks:
  npm-network:
    external: true
```

> Binding to `0.0.0.0:9000` exposes the unencrypted Portainer login screen to every device on your LAN (and the internet if misconfigured). Always bind to `127.0.0.1` and route external access strictly through your TLS reverse proxy.
{: .prompt-warning }

### Start the container and activate the license

```bash
docker compose up -d
```

> **5-minute initialization timeout**: Portainer locks its setup screen if you don't create the initial admin user within 5 minutes of first boot. If you hit that timeout, run `docker restart portainer` and reload the page.
{: .prompt-info }

1. Access Portainer via your reverse proxy (or SSH port-forward `ssh -L 9000:127.0.0.1:9000 user@homelab` and open `http://localhost:9000`).
2. Create the `admin` account with a strong password.
3. On the **Submit License** screen, paste your **3 Nodes Free** key to unlock all Business Edition features immediately.

## 5. Putting Portainer behind Nginx Proxy Manager

If you already followed my [Cloudflare DDNS and Nginx Proxy Manager wildcard SSL setup](/en/posts/cloudflare-ddns-nginx-proxy-manager-wildcard-ssl/), exposing Portainer at `https://portainer.namju.kim` takes less than two minutes.

In the NPM admin UI (`http://<homelab-ip>:81`), click **Hosts** -> **Proxy Hosts** -> **Add Proxy Host**:

1. **Details tab**:
   - **Domain Names**: `portainer.namju.kim`
   - **Scheme**: `http`
   - **Forward Hostname / IP**: `portainer` (resolved over `npm-network`)
   - **Forward Port**: `9000`
   - **Block Common Exploits**: ON
   - **Websockets Support**: **ON**
2. **SSL tab**:
   - **SSL Certificate**: Your `*.namju.kim` wildcard certificate
   - **Force SSL**: ON
   - **HTTP/2 Support**: ON
   - **HSTS Enabled**: ON

> Portainer's container exec terminal (`docker exec`) and live log streaming run over WebSockets. If **Websockets Support** is off, opening a container shell drops the connection immediately.
{: .prompt-warning }

## 6. Connecting a private GitHub repo and webhook

With Portainer running behind HTTPS, you can move your stack definitions into a private Git repository so every infrastructure change is versioned and auditable.

### Issue a fine-grained GitHub PAT

Create a read-only token scoped strictly to your homelab repository:

1. In GitHub, go to **Settings** -> **Developer Settings** -> **Personal Access Tokens** -> **Fine-grained tokens**.
2. Set the scope:
   - **Repository access**: `Only select repositories` -> `macmini-gitops-infra`
   - **Repository permissions**: `Contents` -> **Read-only**
3. Generate and copy the token (`github_pat_xxxx...`).

### Create a Git-backed stack in Portainer

1. In Portainer, open **Stacks** -> **Add stack**.
2. Enter a stack **Name** (for example, `homelab-storage`) and pick **Repository** as the build method.
3. Fill in the repository settings:
   - **Repository URL**: `https://github.com/<your-username>/macmini-gitops-infra.git`
   - **Repository reference**: `refs/heads/main`
   - **Compose path**: `stacks/storage/compose.yaml`
   - **Authentication**: ON -> enter your GitHub username and fine-grained PAT
4. Enable **GitOps updates**:
   - **Automatic updates**: **ON**
   - **Mechanism**: **Webhook**
   - Copy the generated **Webhook URL**:
     ```text
     https://portainer.namju.kim/api/stacks/webhooks/xxxx-xxxx-xxxx
     ```
5. Click **Deploy the stack**.

### Register the webhook in GitHub

1. Open `macmini-gitops-infra` on GitHub and go to **Settings** -> **Webhooks** -> **Add webhook**.
2. **Payload URL**: Paste the Portainer Webhook URL.
3. **Content type**: `application/json`.
4. **Which events**: `Just the push event`.
5. Click **Add webhook**.

Now, whenever you edit `compose.yaml` locally and run `git push origin main`, GitHub fires a POST request to Portainer, which pulls the commit and redeploys the affected containers in roughly 5 seconds.

## 7. Hardening the Docker socket, checklist, and references

Mounting `/var/run/docker.sock` gives Portainer root-equivalent control over the Docker host, so treat the UI like SSH root access.

### Audit changes with Activity Logs

Open **Activity Logs** in Portainer Business's sidebar to inspect every stack deployment, container restart, environment variable change, and web console session down to the second. When something breaks on a homelab, this audit log tells you immediately whether a webhook push or a manual edit caused it.

### Restrict UI access with NPM Access Lists

You don't need the Portainer web UI open to the entire public internet. Use **Access Lists** in Nginx Proxy Manager to restrict `portainer.namju.kim` to your home LAN (`192.168.0.0/16`) and private VPN subnet (such as Tailscale's `100.64.0.0/10`).

> If you lock down the entire domain with a private IP allowlist, GitHub's webhook POST requests will be blocked as well. Either allowlist GitHub's webhook CIDR ranges for `/api/stacks/webhooks/` in NPM's Custom Nginx Configuration, or switch the stack auto-update mechanism to polling if you prefer zero public ingress.
{: .prompt-warning }

### Pre-flight checklist

- [ ] Portainer runs `portainer/portainer-ee:latest` with the **3 Nodes Free** license active and `no-new-privileges:true` set.
- [ ] Ports `9000` and `9443` bind to `127.0.0.1` only; external traffic goes through NPM with **Websockets Support** enabled.
- [ ] GitHub fine-grained PAT is restricted to one repo with `Contents: Read-only`.
- [ ] A test `git push` triggers a `200 OK` delivery in GitHub Webhooks, and stacks using floating tags are clearly separated from [Watchtower auto-updates](/en/posts/watchtower-automated-docker-container-updates/) to avoid GitOps drift.

### References

{% linkpreview "https://www.portainer.io/take-3" %}
{% linkpreview "https://docs.portainer.io/user/docker/stacks/add" %}
