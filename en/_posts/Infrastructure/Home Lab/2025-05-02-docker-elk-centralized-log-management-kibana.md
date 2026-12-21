---
title: "Centralized homelab container logging with Docker ELK stack"
description: "Build a lightweight Docker ELK stack for homelab container logs with single-node Elasticsearch heap tuning, Filebeat, Logstash, Kibana, and 7-day ILM policies."
date: 2025-05-02 10:00:00 +0900
tags: [docker, homelab, logging, observability]
alt_url: /posts/docker-elk-centralized-log-management-kibana/
mermaid: true
---

> Tailing logs across half a dozen `docker logs -f` terminals falls apart the moment a container recreates or an error spans multiple services. This post covers deploying a memory-capped Docker ELK stack (Elasticsearch, Logstash, Kibana, and Filebeat) for a homelab, tuning JVM heaps and Linux kernel limits, and automating 7-day log cleanup with ILM.

> Tested with Elastic Stack `8.15.2` (Elasticsearch, Logstash, Kibana, Filebeat) on Docker Compose.
{: .prompt-info }

## Why `docker logs` stops scaling in a homelab

Once a homelab grows past a few containers—Spring Boot APIs, MariaDB, Redis, Nginx Proxy Manager, and background workers—debugging with `docker logs -f <container>` hits three walls fast:

1. **Logs vanish on recreate**: When a container crashes and gets recreated (`docker compose down && up`), the previous stdout log disappears with the old container unless you shipped it elsewhere.
2. **No cross-service timeline**: Correlating a `502 Bad Gateway` in Nginx Proxy Manager with a `NullPointerException` in a Spring Boot container across separate terminal windows is slow and error-prone.
3. **No full-text search**: Grepping through thousands of unstructured lines for a specific trace ID or error message doesn't hold up during an incident.

To centralize container stdout/stderr in one searchable store, I run a single-node **ELK + Filebeat** pipeline:

```mermaid
flowchart TD
    APPS["Homelab Containers<br/>(Spring Boot / NPM / DB)"] -->|"Read-only log mount"| FB["Filebeat (Log shipper)"]
    FB -->|"Beats (:5044)"| LS["Logstash (Parse & enrich)"]
    LS -->|"Daily index write"| ES[("Elasticsearch (Single node / 1GB)")]
    NPM["Nginx Proxy Manager"] -->|"HTTPS reverse proxy"| KB["Kibana (:5601)"]
    KB -->|"REST API search"| ES
```

### ELK stack vs. Grafana Loki + Promtail

Before allocating RAM to Elasticsearch, compare the ELK stack against Grafana Loki, the most common lightweight alternative in homelabs:

| Dimension | Docker ELK + Filebeat | Grafana Loki + Promtail (or Alloy) |
| :--- | :--- | :--- |
| **Indexing model** | Full-text inverted index across log bodies | Label-only index with compressed log chunks |
| **Typical homelab RAM** | ~2.5–3 GB minimum even after heap tuning | ~200–500 MB on small hosts |
| **Query capabilities** | Strong full-text KQL search and field aggregations | Label filtering first, then LogQL stream scans |
| **UI integration** | Dedicated Kibana web interface | Embedded directly inside existing Grafana dashboards |
| **Best fit** | 16 GB+ hosts needing rich text search and parsing | 4–8 GB low-power nodes prioritizing minimal footprint |

### When not to run ELK on a homelab

Even after capping JVM heaps, Elasticsearch, Logstash, and Kibana still consume roughly 2.5–3 GB of host RAM once you count JVM off-heap memory, Lucene page cache, and Kibana's Node.js runtime. On a 4–8 GB Raspberry Pi or tight mini-PC, running ELK alongside application containers risks triggering the Linux OOM killer against your database. Stick to Grafana Loki if host memory is scarce or label-based tailing covers your needs. On a 16 GB+ host where you want full-text KQL search, structured field parsing, and ad-hoc aggregations, a capped ELK stack holds up well.

## Tuning Elasticsearch and Logstash for homelab RAM

Out of the box, Elasticsearch assumes a multi-node production cluster and happily claims 4–8 GB of RAM. To coexist peacefully with your other homelab services, lock down three settings before starting anything.

### 1. Single-node discovery (`discovery.type=single-node`)

Disables master election and replica shard overhead so Elasticsearch boots cleanly as a standalone node without complaining about yellow unassigned replicas.

### 2. Fixed JVM heap limits

- **Elasticsearch (`ES_JAVA_OPTS="-Xms1g -Xmx1g"`)**: A 1 GB heap handles homelab container log volumes without trouble. Setting `-Xms` and `-Xmx` to the same value prevents heap-resizing pauses during GC.
- **Logstash (`LS_JAVA_OPTS="-Xms512m -Xmx512m"`)**: 512 MB is enough for Beats ingestion and light JSON filtering at homelab traffic levels.

### 3. Linux kernel `vm.max_map_count`

Elasticsearch uses memory-mapped files (`mmap`) for indices and refuses to boot if the host's map count limit is too low. Raise it on your Linux host and persist it across reboots:

```bash
# Apply immediately on the host
sudo sysctl -w vm.max_map_count=262144

# Persist across reboots
echo "vm.max_map_count=262144" | sudo tee -a /etc/sysctl.conf
```

> Docker Desktop on macOS handles `vm.max_map_count` inside its Linux VM automatically, but bare-metal Linux homelab hosts don't. Skipping this step causes Elasticsearch to exit immediately with `max virtual memory areas vm.max_map_count [65530] is too low`.
{: .prompt-danger }

## Logstash pipeline and Filebeat configuration

Filebeat tails Docker's container log files on disk, attaches Docker metadata (container name, image, labels), and ships events to Logstash over port `5044`. Logstash normalizes the fields and writes daily indices to Elasticsearch.

### `logstash/pipeline/logstash.conf`

```ruby
# logstash/pipeline/logstash.conf
input {
  beats {
    port => 5044
  }
}

filter {
  # Promote container name to a top-level service_name field
  if [container][image][name] {
    mutate {
      add_field => { "service_name" => "%{[container][name]}" }
    }
  }

  # Parse ISO8601 timestamps into @timestamp
  date {
    match => [ "timestamp", "ISO8601" ]
    target => "@timestamp"
  }
}

output {
  elasticsearch {
    hosts => ["http://elasticsearch:9200"]
    index => "homelab-docker-logs-%{+YYYY.MM.dd}"
    user => "elastic"
    password => "${ELASTIC_PASSWORD}"
  }
}
```

### `filebeat/filebeat.yml`

```yaml
# filebeat/filebeat.yml
filebeat.inputs:
  - type: container
    paths:
      - /var/lib/docker/containers/*/*.log
    processors:
      - add_docker_metadata:
          host: "unix:///var/run/docker.sock"

output.logstash:
  hosts: ["logstash:5044"]
```

## Complete Docker Compose stack

Organize the ELK stack in its own directory:

```text
~/homelab-elk/
├── .env
├── docker-compose.yml
├── filebeat/
│   └── filebeat.yml
└── logstash/
    └── pipeline/
        └── logstash.conf
```

### Environment file (`.env`)

```bash
# .env
ELASTIC_VERSION=8.15.2
ELASTIC_PASSWORD=replace_with_strong_elastic_password
KIBANA_PASSWORD=replace_with_strong_kibana_password
ES_PORT=9200
KIBANA_PORT=5601
TZ=Asia/Seoul
```

### `docker-compose.yml`

Notice that Elasticsearch (`9200`) and Logstash (`5044`) bind strictly to `127.0.0.1` so neither port is exposed on your LAN, while Filebeat mounts `/var/lib/docker/containers` and `/var/run/docker.sock` read-only. Remember that Filebeat needs `user: root` because Docker creates container JSON log files under `/var/lib/docker/containers` owned by `root:root`; keep both host mounts strictly `:ro` so Filebeat can only read logs and metadata without modifying container state.

```yaml
# docker-compose.yml
services:
  elasticsearch:
    image: docker.elastic.co/elasticsearch/elasticsearch:${ELASTIC_VERSION:-8.15.2}
    container_name: elk-elasticsearch
    restart: unless-stopped
    environment:
      - node.name=homelab-es01
      - cluster.name=homelab-logs
      - discovery.type=single-node
      - bootstrap.memory_lock=true
      - "ES_JAVA_OPTS=-Xms1g -Xmx1g"
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
      - xpack.security.enabled=true
      - xpack.security.http.ssl.enabled=false # Simplified for internal Docker bridge traffic
    ulimits:
      memlock:
        soft: -1
        hard: -1
      nofile:
        soft: 65535
        hard: 65535
    ports:
      - "127.0.0.1:${ES_PORT:-9200}:9200" # Bind to host loopback only
    volumes:
      - es_data:/usr/share/elasticsearch/data
    networks:
      - logging-net

  logstash:
    image: docker.elastic.co/logstash/logstash:${ELASTIC_VERSION:-8.15.2}
    container_name: elk-logstash
    restart: unless-stopped
    environment:
      - "LS_JAVA_OPTS=-Xms512m -Xmx512m"
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
    volumes:
      - ./logstash/pipeline/logstash.conf:/usr/share/logstash/pipeline/logstash.conf:ro
    ports:
      - "127.0.0.1:5044:5044"
    networks:
      - logging-net
    depends_on:
      - elasticsearch

  kibana:
    image: docker.elastic.co/kibana/kibana:${ELASTIC_VERSION:-8.15.2}
    container_name: elk-kibana
    restart: unless-stopped
    environment:
      - SERVER_NAME=kibana.namju.kim
      - ELASTICSEARCH_HOSTS=http://elasticsearch:9200
      - ELASTICSEARCH_USERNAME=elastic
      - ELASTICSEARCH_PASSWORD=${ELASTIC_PASSWORD}
      - I18N_LOCALE=en-US
    ports:
      - "${KIBANA_PORT:-5601}:5601"
    networks:
      - logging-net
    depends_on:
      - elasticsearch

  filebeat:
    image: docker.elastic.co/beats/filebeat:${ELASTIC_VERSION:-8.15.2}
    container_name: elk-filebeat
    user: root # Required to read /var/lib/docker/containers logs
    restart: unless-stopped
    volumes:
      - ./filebeat/filebeat.yml:/usr/share/filebeat/filebeat.yml:ro
      - /var/lib/docker/containers:/var/lib/docker/containers:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - logging-net
    depends_on:
      - logstash

volumes:
  es_data:
    name: homelab_es_data

networks:
  logging-net:
    name: homelab_logging_net
    driver: bridge
```

Bring up the entire stack:

```bash
docker compose up -d
```

## Reverse proxy and timeout tuning in Nginx Proxy Manager

Expose Kibana at `https://kibana.namju.kim` via Nginx Proxy Manager:

- **Domain Names**: `kibana.namju.kim`
- **Scheme**: `http`
- **Forward Hostname / IP**: your host's LAN IP
- **Forward Port**: `5601`
- **Block Common Exploits**: ON
- **Websockets Support**: ON
- **SSL**: select your `*.namju.kim` wildcard certificate and enable **Force SSL** and **HTTP/2 Support**.

### Extending Nginx timeouts for heavy searches

Aggregating several days of logs in Kibana can take longer than Nginx's default 60-second proxy timeout, returning a `504 Gateway Timeout`. Open the proxy host's **Advanced** tab and add:

```nginx
proxy_read_timeout 300s;
proxy_connect_timeout 300s;
proxy_send_timeout 300s;
client_max_body_size 50M;
```

## Creating a Kibana Data View and 7-day ILM policy

Once Kibana finishes booting, open `https://kibana.namju.kim` and sign in with `elastic` and your `${ELASTIC_PASSWORD}`.

### Register the Data View

1. Go to **Management > Stack Management > Data Views** (formerly Index Patterns).
2. Click **Create data view**:
   - **Name**: `Homelab Containers`
   - **Index pattern**: `homelab-docker-logs-*`
   - **Timestamp field**: `@timestamp`
3. Save and switch to **Analytics > Discover**.

Every container's stdout now lands in one timeline. You can filter instantly with KQL queries like `service_name: "spring-app" and message: "ERROR"`. If your Spring Boot services emit structured JSON with trace IDs (as in my [Spring Boot structured logging guide](/en/posts/spring-boot-structured-logging-trace-id/)), you can jump straight from an API error to every log line in that request.

### Automate cleanup with Index Lifecycle Management (ILM)

Without automatic pruning, daily indices will eventually exhaust both shard limits and SSD space. Set up a 7-day deletion policy in **Stack Management > Index Lifecycle Policies**:

1. Click **Create policy** and name it `homelab-7day-retention`.
2. Leave **Hot phase** at its defaults.
3. Keep **Warm** and **Cold** phases disabled (on a single-node homelab, tier migration adds nothing).
4. Enable the **Delete phase** and set **Move to delete phase after** to `7 days`.
5. Save the policy and attach it to an index template matching `homelab-docker-logs-*`.

Elasticsearch will now drop indices older than 7 days automatically in the background.

## Caveats and checklist

> **Operational pitfall:** In Elastic Stack 8.x, connecting Kibana with the superuser `elastic` account works for initial bring-up, but Elastic recommends switching Kibana to the dedicated `kibana_system` service account or an enrollment token for long-term stability across minor upgrades. Also watch Elasticsearch disk watermarks: once host disk usage crosses 85% (low watermark) and 95% (flood-stage watermark), Elasticsearch flips indices to read-only (`read_only_allow_delete`) and Logstash stops indexing silently. Always confirm your ILM policy is actually attached to the `homelab-docker-logs-*` index template, not just saved in the policy list.
{: .prompt-warning }

Before relying on this log stack in daily operation, check these four items:

- [ ] **Linux `vm.max_map_count` persisted**: Does `sysctl vm.max_map_count` return at least `262144` on the host, and is it saved in `/etc/sysctl.conf`?
- [ ] **JVM heaps and single-node mode locked**: Are `discovery.type=single-node`, `ES_JAVA_OPTS=-Xms1g -Xmx1g`, and `LS_JAVA_OPTS=-Xms512m -Xmx512m` set so log ingestion cannot starve application containers?
- [ ] **Loopback port isolation and proxy timeouts**: Are Elasticsearch (`9200`) and Logstash (`5044`) bound strictly to `127.0.0.1`, with `proxy_read_timeout 300s` configured in Nginx Proxy Manager for Kibana?
- [ ] **ILM policy bound to index template**: Is `homelab-7day-retention` attached to the `homelab-docker-logs-*` index template so indices older than 7 days delete automatically?

With [Prometheus and Grafana](/en/posts/grafana-homelab-dashboard-alerting-setup/) handling time-series metrics and this ELK stack indexing container logs, both core pillars of homelab observability are in place.

### References

{% linkpreview "https://www.elastic.co/guide/en/elasticsearch/reference/current/docker.html" %}

{% linkpreview "https://www.elastic.co/guide/en/elasticsearch/reference/current/index-lifecycle-management.html" %}
