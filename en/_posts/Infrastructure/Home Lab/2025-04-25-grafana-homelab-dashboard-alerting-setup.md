---
title: "Setting up Grafana dashboards and alerting for a homelab"
description: "Deploy Grafana in Docker with provisioned Prometheus datasources, official dashboards (1860, 7362, 11835), Nginx Proxy Manager WebSockets, and Telegram alerts."
date: 2025-04-25 10:00:00 +0900
tags: [docker, homelab, grafana, prometheus, monitoring]
alt_url: /posts/grafana-homelab-dashboard-alerting-setup/
mermaid: true
---

> Collecting metrics in Prometheus only helps if you can read them quickly and get notified when something breaks. This post walks through deploying Grafana with Docker Compose, provisioning the Prometheus datasource as code, importing proven community dashboards, and routing Unified Alerting notifications to Telegram and Discord.

> Tested with Grafana `11.2.0`, Prometheus `v2.54.1`, and Nginx Proxy Manager on a homelab Docker host.
{: .prompt-info }

## Why dashboards and alerting belong together

Once [Node Exporter](/en/posts/prometheus-node-exporter-homelab-system-metrics/) and the [MariaDB and Redis exporters](/en/posts/mysqld-redis-exporter-database-monitoring/) are feeding Prometheus, you have all the raw time-series data you need. Typing PromQL into the Prometheus Graph tab works for ad-hoc debugging, but it's a poor way to spot trends across host hardware and databases—and nobody stares at a browser tab 24 hours a day.

Pairing **visual dashboards** with **threshold-based alerting** closes that loop. Grafana handles both in one container:

```mermaid
flowchart TD
    USER["Browser"] -->|"HTTPS"| NPM["Nginx Proxy Manager"]
    NPM -->|"SSL / WebSocket proxy"| DASH["Grafana Dashboards"]
    PROM["Prometheus TSDB (:9090)"] -->|"PromQL queries"| DASH
    PROM -->|"1m rule evaluation"| ENGINE["Grafana Unified Alerting"]
    ENGINE -->|"Threshold breach"| NOTIFY["Telegram / Discord Alerts"]
```

Grafana queries Prometheus over the internal Docker network, renders interactive panels, and evaluates alert rules on a schedule before dispatching notifications to Telegram and Discord.

### Grafana Unified Alerting vs. Prometheus Alertmanager

Before wiring up alert rules, it helps to compare Grafana's built-in alerting against running a standalone Prometheus Alertmanager container:

| Dimension | Grafana Unified Alerting | Prometheus Alertmanager |
| :--- | :--- | :--- |
| **Container footprint** | Built into the Grafana container | Requires an extra Alertmanager container |
| **Supported datasources** | Evaluates across Prometheus, Loki, SQL, and more | Focused on Prometheus (and compatible TSDB) alerts |
| **Rule and route management** | Web UI plus YAML provisioning | Declarative YAML (`alertmanager.yml`, `rules.yml`) |
| **Inhibition and routing** | Basic notification policies and silences | Rich inhibition, grouping, and deduplication at cluster scale |
| **Best fit** | Single-node homelabs and small teams wanting one UI | Multi-cluster production setups with PagerDuty on-call rotations |

### When not to use Grafana Unified Alerting

When shouldn't you use Grafana Unified Alerting? If you already run a dedicated Alertmanager cluster with complex inhibition rules, label-based routing trees, and PagerDuty escalation policies managed in Git, splitting alert logic into Grafana adds a second source of truth. For a single-node homelab, however, Grafana's built-in alerting eliminates an extra container and lets you inspect the exact graph panel alongside the rule that fired.

## Provisioning the Prometheus datasource as code

Clicking through the Grafana UI to add a datasource works once, but if you rebuild the container or migrate to a new host, you end up repeating manual steps. Grafana's file-based **provisioning** registers datasources automatically on startup.

Create `grafana/provisioning/datasources/prometheus.yml`:

```yaml
# grafana/provisioning/datasources/prometheus.yml
apiVersion: 1

datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    # Resolve Prometheus by container/service name on the shared bridge network
    url: http://monitoring-prometheus:9090
    isDefault: true
    editable: false
    jsonData:
      timeInterval: 15s
      httpMethod: POST
```

- `url: http://monitoring-prometheus:9090`: Talks directly to Prometheus over Docker DNS without exposing or depending on a host port.
- `editable: false`: Locks the datasource in the UI so you can't accidentally break or delete it while browsing settings.

> Grafana runs as UID/GID `472:472` inside the container. If you bind-mount a host directory instead of a named Docker volume, Grafana will fail to start with `Permission denied` unless you run `chown -R 472:472 ./grafana/data` first. Using a named volume (`grafana_data`) avoids this headache.
{: .prompt-warning }

## Three community dashboards worth importing

Building panels from scratch takes hours. The Grafana community maintains battle-tested dashboards that you can import by ID in under a minute:

| Dashboard | Grafana.com ID | Key metrics covered |
| :--- | :---: | :--- |
| **Node Exporter Full** | `1860` | Per-core CPU load, RAM and swap usage, uptime, disk space by mount, network bandwidth |
| **MySQL / MariaDB Overview** | `7362` | QPS, active threads (`Threads Connected`), slow query trends, InnoDB buffer pool hit ratio |
| **Redis Exporter Dashboard** | `11835` | `used_memory`, `mem_fragmentation_ratio`, cache hit rate, commands/sec, client connections |

Together, these three dashboards cover the entire homelab stack from bare-metal hardware up through MariaDB and Redis. One detail to check after importing is the datasource variable dropdown at the top of each dashboard: community templates sometimes pin an older label selector (such as `job="node"` instead of `job="node-exporter"`), so verify that every panel populates rather than showing `No data`.

## Docker Compose and environment setup

Add Grafana and its provisioning directory to the existing `~/homelab-monitoring` layout:

```text
~/homelab-monitoring/
├── .env
├── docker-compose.yml
├── grafana/
│   └── provisioning/
│       └── datasources/
│           └── prometheus.yml
└── prometheus/
    └── prometheus.yml
```

### Environment file (`.env`)

Store the admin credentials, public URL, and alert webhook tokens in `.env` (kept out of Git):

```bash
# .env
TZ=Asia/Seoul
PROMETHEUS_PORT=9090
GRAFANA_PORT=3000

# Grafana admin account and domain
GF_SECURITY_ADMIN_USER=admin
GF_SECURITY_ADMIN_PASSWORD=replace_with_strong_grafana_password
GF_SERVER_DOMAIN=grafana.namju.kim
GF_SERVER_ROOT_URL=https://grafana.namju.kim/

# Alerting tokens (masked placeholders)
TELEGRAM_BOT_TOKEN=1234567890:ABCdefGHIjklMNOpqrsTUVwxyz_SAMPLE
TELEGRAM_CHAT_ID=-1001234567890
DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/1234567890/sample_token_abcdefg
```

### Complete `docker-compose.yml`

Notice `GF_USERS_ALLOW_SIGN_UP=false` to block public registration, and `GF_SERVER_ROOT_URL` so alert links point to the real HTTPS domain instead of `localhost:3000`:

```yaml
# docker-compose.yml
services:
  prometheus:
    image: prom/prometheus:v2.54.1
    container_name: monitoring-prometheus
    restart: unless-stopped
    user: "65534:65534"
    command:
      - "--config.file=/etc/prometheus/prometheus.yml"
      - "--storage.tsdb.path=/prometheus"
      - "--storage.tsdb.retention.time=30d"
      - "--storage.tsdb.retention.size=20GB"
      - "--storage.tsdb.wal-compression"
      - "--web.enable-lifecycle"
    ports:
      - "${PROMETHEUS_PORT:-9090}:9090"
    volumes:
      - ./prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prometheus_data:/prometheus
    networks:
      - monitoring-net

  grafana:
    image: grafana/grafana:11.2.0
    container_name: monitoring-grafana
    restart: unless-stopped
    ports:
      - "${GRAFANA_PORT:-3000}:3000"
    environment:
      - TZ=${TZ:-Asia/Seoul}
      - GF_SECURITY_ADMIN_USER=${GF_SECURITY_ADMIN_USER:-admin}
      - GF_SECURITY_ADMIN_PASSWORD=${GF_SECURITY_ADMIN_PASSWORD}
      - GF_USERS_ALLOW_SIGN_UP=false
      - GF_SERVER_DOMAIN=${GF_SERVER_DOMAIN}
      - GF_SERVER_ROOT_URL=${GF_SERVER_ROOT_URL}
      - GF_INSTALL_PLUGINS=grafana-clock-panel,grafana-piechart-panel
    volumes:
      - grafana_data:/var/lib/grafana
      - ./grafana/provisioning/datasources:/etc/grafana/provisioning/datasources:ro
    networks:
      - monitoring-net
    depends_on:
      - prometheus

volumes:
  prometheus_data:
    name: homelab_prometheus_data
  grafana_data:
    name: homelab_grafana_data

networks:
  monitoring-net:
    name: homelab_monitoring_net
    driver: bridge
```

Launch the Grafana container:

```bash
docker compose up -d grafana
```

## Reverse proxy and WebSocket setup in Nginx Proxy Manager

Expose Grafana at `https://grafana.namju.kim` through Nginx Proxy Manager:

1. In NPM, open **Hosts > Proxy Hosts > Add Proxy Host**.
2. Set the **Details** tab:
   - **Domain Names**: `grafana.namju.kim`
   - **Scheme**: `http`
   - **Forward Hostname / IP**: your host IP or Docker gateway IP
   - **Forward Port**: `3000`
   - **Block Common Exploits**: ON
   - **Websockets Support**: **ON**
3. Under the **SSL** tab, select your wildcard SSL certificate and turn on **Force SSL**, **HTTP/2 Support**, and **HSTS Enabled**.

> **Don't skip Websockets Support.** Grafana Live relies on WebSockets for real-time panel updates. If you leave `Websockets Support` disabled in NPM, browser devtools will fill up with `WebSocket connection failed` errors and live streaming panels will stall.
{: .prompt-danger }

## Configuring Telegram and Discord alerts

With Grafana running, set up Unified Alerting so real problems reach your phone without flooding you with noise.

### Register Contact Points

In the Grafana sidebar, go to **Alerting > Contact points > Add contact point**:

1. **Telegram**:
   - **Name**: `Homelab Telegram Alerts`
   - **Integration**: `Telegram`
   - **BOT API Token**: your `${TELEGRAM_BOT_TOKEN}`
   - **Chat ID**: your `${TELEGRAM_CHAT_ID}`
   - Click **Test** to confirm the test message arrives in your Telegram chat.

2. **Discord**:
   - **Name**: `Homelab Discord Alerts`
   - **Integration**: `Discord`
   - **Webhook URL**: your `${DISCORD_WEBHOOK_URL}`
   - Click **Test** to confirm the webhook posts to your Discord channel.

### Define high-signal Alert Rules

Go to **Alerting > Alert rules > New alert rule** and start with two baseline rules that prevent actual outages:

#### Rule 1: Sustained high CPU (`HostHighCpuUsage`, Warning)
- **PromQL**:
  ```promql
  100 - (avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100)
  ```
- **Condition**: `IS ABOVE 90`
- **Evaluation**: Every `1m`, **Pending period**: `5m`
- **Why 5 minutes?** Short Docker builds or Gradle compilations routinely spike CPU for 30–60 seconds. Requiring a 5-minute pending window filters out harmless build spikes and keeps alert fatigue down.

#### Rule 2: Low root disk space (`HostDiskSpaceCritical`, Critical)
- **PromQL**:
  ```promql
  (node_filesystem_avail_bytes{mountpoint="/rootfs"} * 100) / node_filesystem_size_bytes{mountpoint="/rootfs"}
  ```
- **Condition**: `IS BELOW 10`
- **Evaluation**: Every `1m`, **Pending period**: `1m`
- **Why 1 minute?** Once free disk space drops under 10%, you want immediate notice before container logs or database writes lock up the Docker daemon.

Also configure a **No data / Error handling** state on both rules (for example, `Alerting` or `Keep Last State` depending on how you treat maintenance reboots). If Prometheus or `node-exporter` goes down silently, a rule set to `OK` on `NoData` will hide the outage instead of paging you.

## Importing the dashboards and final checklist

Log in to `https://grafana.namju.kim` with your admin account:

1. Go to **Dashboards > New > Import**.
2. Enter `1860` under **Import via grafana.com** and click **Load**.
3. Pick the provisioned `Prometheus` datasource from the dropdown and click **Import**.
4. Repeat for `7362` (MariaDB) and `11835` (Redis).

Before calling the setup done, run through this quick checklist:

- [ ] **Provisioned datasource**: Confirm `Prometheus` appears automatically with `editable: false` after a container recreate.
- [ ] **Public sign-up disabled and Root URL set**: Verify `GF_USERS_ALLOW_SIGN_UP=false` and `GF_SERVER_ROOT_URL` match your HTTPS domain before exposing Grafana externally.
- [ ] **WebSockets enabled**: Check the browser console on a live dashboard to confirm zero `WebSocket connection failed` errors.
- [ ] **Tested alert delivery**: Send a test notification to both Telegram and Discord, and tune pending periods so routine builds don't page you.

With time-series metrics and alerting covered, the other half of homelab observability is centralized log search—which I set up using a lightweight [Docker ELK stack](/en/posts/docker-elk-centralized-log-management-kibana/).

### References

{% linkpreview "https://grafana.com/docs/grafana/latest/administration/provisioning/" %}

{% linkpreview "https://grafana.com/docs/grafana/latest/alerting/" %}
