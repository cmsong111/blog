---
title: "Docker ELK 스택을 활용한 홈서버 컨테이너 로그 중앙 집중 분석"
description: "홈서버 컨테이너 로그를 중앙 수집·검색하기 위한 경량 ELK 스택 구축 가이드입니다. Elasticsearch 단일 노드 JVM 힙 최적화, Logstash 파이프라인, Kibana 및 NPM 리버스 프록시 연동을 정리합니다."
date: 2025-05-02 10:00:00 +0900
tags: [docker, homelab, logging, observability]
alt_url: /en/posts/docker-elk-centralized-log-management-kibana/
mermaid: true
---

> 홈서버에서 구동되는 여러 컨테이너의 표준 출력 로그를 터미널마다 일일이 확인하는 한계를 극복하고, 리소스가 제한된 환경에 맞추어 JVM 힙 메모리를 최적화한 경량 Docker ELK(Elasticsearch, Logstash, Kibana) 스택을 구축하여 실시간 중앙 집중 로그 검색 및 보관 파이프라인을 완성합니다.

---

## 1. 분산 컨테이너 환경에서 중앙 집중 로그의 필요성

홈서버 환경에 Spring Boot 백엔드, MariaDB, Redis, Nginx Proxy Manager, 기타 마이크로서비스 컨테이너들이 늘어나면 운영 시 가장 큰 병목은 **"로그 추적"**에서 발생합니다.

특정 API 호출이 실패했을 때 터미널 창을 여러 개 띄우고 `docker logs -f <container_name>`을 번갈아 가며 조회하는 방식은 다음과 같은 명확한 한계를 가집니다.

1. **컨테이너 생명주기와 로그 증발**: 컨테이너가 예기치 않게 종료되거나 재생성(`docker compose down && up`)되면 이전 에러 로그가 유실될 위험이 큽니다.
2. **시간대 동기화 및 크로스 분석 불가**: 게이트웨이(NPM)에서 발생한 502 에러와 백엔드 애플리케이션의 NullPointerException 예외 로그를 타임스탬프 기준으로 교차 검증하기 어렵습니다.
3. **전체 텍스트 검색 부재**: 수천 줄의 로그 파일에서 특정 트랜잭션 ID나 에러 키워드를 빠르게 필터링할 수 없습니다.

이를 해결하기 위해 로그 수집 및 전체 텍스트 검색의 표준인 **ELK(Elasticsearch, Logstash, Kibana) 스택**을 도입합니다.

```mermaid
flowchart TD
    APPS["홈서버 컨테이너<br/>(Spring Boot / NPM / DB)"] -->|"JSON 로그 마운트"| FB["Filebeat (로그 수집기)"]
    FB -->|"Beats (:5044)"| LS["Logstash (파싱 및 정형화)"]
    LS -->|"일자별 인덱스 색인"| ES[("Elasticsearch (단일 노드 / 1GB)")]
    NPM["Nginx Proxy Manager"] -->|"HTTPS 리버스 프록시"| KB["Kibana (:5601)"]
    KB -->|"REST API 검색"| ES
```

### 1.1. ELK 스택 vs Grafana Loki + Promtail 선택 기준

홈랩에서 중앙 로그 시스템을 고를 때는 흔히 ELK 스택과 Grafana Loki 스택을 비교하게 됩니다. 두 방식은 인덱싱 구조와 메모리 소비 특성이 뚜렷하게 다릅니다.

| 비교 항목 | Docker ELK + Filebeat | Grafana Loki + Promtail(또는 Alloy) |
| :--- | :--- | :--- |
| **인덱싱 방식** | 로그 본문 전체 역인덱스(Full-Text Index) | 메타데이터 라벨만 인덱싱, 본문은 청크 압축 |
| **홈랩 최소 RAM 요구량** | 경량 튜닝 후에도 약 2.5~3 GB 이상 권장 | 약 200~500 MB 수준으로 저사양 서버 구동 가능 |
| **검색 표현력** | KQL·복합 집계·전문(Full-Text) 검색에 강점 | LogQL 라벨 필터 후 스트림 스캔 방식 |
| **기존 Grafana 통합** | 별도 Kibana UI 사용 | 기존 Grafana UI 안에서 메트릭과 로그 교차 조회 |
| **적합한 홈랩 환경** | 16 GB+ RAM, 복잡한 텍스트 검색·집계 중심 | 4~8 GB 저사양 호스트, 최소 메모리 우선 |

### 1.2. 언제 ELK 스택을 쓰지 말아야 하는가

Elasticsearch, Logstash, Kibana는 힙 메모리를 보수적으로 고정해도 JVM 오프힙(Off-heap)과 OS 페이지 캐시, Node.js 기반 Kibana 프로세스까지 합치면 호스트에서 약 2.5~3 GB의 RAM을 점유합니다. 라즈베리 파이(4~8 GB RAM)나 메모리가 빠듯한 미니 PC에서 애플리케이션 컨테이너와 함께 ELK를 띄우면 OOM Killer가 DB나 백엔드 컨테이너를 강제 종료할 위험이 큽니다. 호스트 RAM이 8 GB 이하이거나 라벨 기반 단순 로그 조회만 필요하다면 Grafana Loki 스택을 선택하는 편이 현실적입니다. 반대로 16 GB 이상 여유 메모리가 있고 KQL 기반 전문 검색과 필드 집계가 필요할 때 경량 ELK 구성이 제 역할을 합니다.

---

## 2. 홈서버를 위한 Elasticsearch & Logstash 경량화 튜닝

Elasticsearch는 본래 대규모 분산 클러스터를 전제로 설계되어 기본 상태에서는 상당한 양의 RAM(기본 4GB~8GB 이상)을 요구합니다. 홈서버(16GB~32GB 메모리 환경)에서 다른 서비스들과 공존하기 위해서는 철저한 리소스 상한선 설정이 필수적입니다.

### 2.1. 단일 노드 모드 지정 (`discovery.type=single-node`)
클러스터 마스터 선출이나 복제본 샤드 구성을 비활성화하여 단일 인스턴스에서 메모리 오버헤드 없이 즉시 기동되도록 만듭니다.

### 2.2. JVM 힙(Heap) 메모리 고정
- **Elasticsearch**: `ES_JAVA_OPTS: "-Xms1g -Xmx1g"`  
  홈서버의 컨테이너 로그 수집 용도로는 최소 1GB, 최대 1GB의 힙 메모리면 충분합니다. 최소값(`-Xms`)과 최대값(`-Xmx`)을 동일하게 고정하여 힙 리사이징에 따른 JVM 가비지 컬렉션(GC) 일시 정지를 방지합니다.
- **Logstash**: `LS_JAVA_OPTS: "-Xms512m -Xmx512m"`  
  Logstash는 이벤트 버퍼링과 필터링 작업에 512MB 정도의 힙이면 홈서버 트래픽을 지연 없이 처리할 수 있습니다.

### 2.3. 호스트 커널 매개변수 설정 (`vm.max_map_count`)
Elasticsearch는 mmap 카운트가 부족하면 기동 단계에서 비정상 종료됩니다. 호스트 머신에서 커널 파라미터를 영구적으로 상향해야 합니다.

```bash
# 호스트 터미널에서 즉시 적용
sudo sysctl -w vm.max_map_count=262144

# 서버 재부팅 후에도 유지되도록 /etc/sysctl.conf에 등록
echo "vm.max_map_count=262144" | sudo tee -a /etc/sysctl.conf
```

> macOS 호스트 환경(Docker Desktop)에서는 가상 머신 내부 설정이 자동 처리되지만, Linux 기반 베어메탈 홈서버에서는 `vm.max_map_count` 미설정 시 Elasticsearch 컨테이너가 `max virtual memory areas vm.max_map_count [65530] is too low` 에러와 함께 즉사합니다.
{: .prompt-danger }

---

## 3. Logstash 파이프라인 및 Filebeat 설정

로그를 정제하여 Elasticsearch에 전달하는 파이프라인을 구성합니다.

### 3.1. `logstash/pipeline/logstash.conf`
Filebeat로부터 전달받은 Docker JSON 로그를 파싱하고 타임스탬프를 보정합니다.

```ruby
# logstash/pipeline/logstash.conf
input {
  beats {
    port => 5044
  }
}

filter {
  # Docker 기본 컨테이너 로그(JSON 형태) 파싱
  if [container][image][name] {
    mutate {
      add_field => { "service_name" => "%{[container][name]}" }
    }
  }

  # 날짜 파싱 및 표준 타임스탬프 등록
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

### 3.2. `filebeat/filebeat.yml`
호스트의 Docker 컨테이너 로그 경로를 마운트하여 실시간으로 수집합니다.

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

---

## 4. 완성형 `docker-compose.yml` 및 환경 구성

ELK 스택 전용 디렉터리를 구성합니다.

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

### 4.1. 환경 변수 파일 (`.env`)
Elasticsearch와 Kibana 접속 비밀번호를 명시합니다.

```bash
# .env
ELASTIC_VERSION=8.15.2
ELASTIC_PASSWORD=elk_secure_cluster_pass_2026!
KIBANA_PASSWORD=kibana_system_secure_pass_2026!
ES_PORT=9200
KIBANA_PORT=5601
TZ=Asia/Seoul
```

### 4.2. 완성형 `docker-compose.yml`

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
      - xpack.security.http.ssl.enabled=false # 내부 통신 단순화
    ulimits:
      memlock:
        soft: -1
        hard: -1
      nofile:
        soft: 65535
        hard: 65535
    ports:
      - "127.0.0.1:${ES_PORT:-9200}:9200" # 호스트 로컬 루프백에만 바인딩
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
      - I18N_LOCALE=ko-KR # 한국어 UI 설정
    ports:
      - "${KIBANA_PORT:-5601}:5601"
    networks:
      - logging-net
    depends_on:
      - elasticsearch

  filebeat:
    image: docker.elastic.co/beats/filebeat:${ELASTIC_VERSION:-8.15.2}
    container_name: elk-filebeat
    user: root # 도커 로그 파일 읽기 권한 확보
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

설정 후 전체 스택을 가동합니다.

```bash
docker compose up -d
```

---

## 5. NPM(Nginx Proxy Manager) 리버스 프록시 연동

Kibana 웹 UI(`:5601`)를 외부에서 안전하게 접근할 수 있도록 Nginx Proxy Manager를 통해 도메인(`kibana.namju.kim`)을 연결합니다.

### 5.1. NPM Proxy Host 설정
- **Domain Names**: `kibana.namju.kim`
- **Scheme**: `http`
- **Forward Hostname / IP**: 호스트 내부 IP
- **Forward Port**: `5601`
- **Block Common Exploits**: ON
- **Websockets Support**: ON
- **SSL 탭**:
  - `*.namju.kim` Let's Encrypt 인증서 선택
  - **Force SSL**: ON
  - **HTTP/2 Support**: ON

### 5.2. 대용량 로그 검색을 위한 타임아웃 튜닝 (Custom Nginx Configuration)
Kibana에서 수일 치 대용량 로그를 집계할 때 Nginx 기본 타임아웃(60s)으로 인해 504 Gateway Timeout 에러가 발생할 수 있습니다. NPM의 **Advanced** 탭에 아래 지시어를 추가합니다.

```nginx
proxy_read_timeout 300s;
proxy_connect_timeout 300s;
proxy_send_timeout 300s;
client_max_body_size 50M;
```

---

## 6. Kibana 데이터 뷰 등록 및 7일 ILM 보관 정책

스택이 정상 가동되면 브라우저에서 `https://kibana.namju.kim`에 접속합니다.

### 6.1. Kibana 데이터 뷰(Data View) 등록
1. `elastic` 계정과 설정한 `${ELASTIC_PASSWORD}`로 로그인합니다.
2. 좌측 메뉴의 **Management > Stack Management > Data Views**(과거 Index Patterns)로 이동합니다.
3. **Create data view**를 클릭합니다.
   - **Name**: `Homelab Containers`
   - **Index pattern**: `homelab-docker-logs-*`
   - **Timestamp field**: `@timestamp`
4. 저장을 완료한 후 좌측 메뉴의 **Analytics > Discover**로 이동합니다.

이제 홈서버에서 구동되는 모든 컨테이너의 표준 출력이 밀리초 단위로 집약되며, `service_name: "spring-app"`이나 `message: "ERROR"`와 같은 KQL(Kibana Query Language) 쿼리를 활용해 원하는 장애 로그를 빠르게 찾아낼 수 있습니다.

### 6.2. 인덱스 수명 주기(ILM) 7일 보관 정책

로그가 무제한으로 쌓이면 Elasticsearch의 샤드 수와 디스크 사용량이 감당할 수 없을 정도로 불어납니다. 홈서버의 안정성을 위해 **인덱스 수명 주기 관리(ILM)** 정책을 반드시 적용해야 합니다.

Kibana의 **Stack Management > Index Lifecycle Policies**에서 새 정책을 생성합니다.

1. **Policy Name**: `homelab-7day-retention`
2. **Hot Phase**: 기본 유지
3. **Warm / Cold Phase**: 비활성화 (홈서버는 단일 노드이므로 티어 이동 불필요)
4. **Delete Phase 활성화**:
   - **Move to delete phase after**: `7 days` (7일 경과 시)
5. 저장을 완료한 후 `homelab-docker-logs-*` 인덱스 템플릿에 해당 ILM 정책을 바인딩합니다.

이렇게 설정해 두면 7일이 지난 일자별 인덱스는 백그라운드에서 자동으로 완전 삭제되어 디스크 여유 공간이 유지됩니다.

> **운영 함정 주의:** Elastic Stack 8.x의 `docker-compose.yml`에서 `ELASTICSEARCH_USERNAME=elastic`으로 Kibana를 연결하면 보안 경고나 버전 업그레이드 시 호환성 제약이 발생할 수 있으므로, 장기 운영 단계에서는 `kibana_system` 전용 서비스 계정의 비밀번호를 설정하거나 Enrollment Token으로 분리하는 편이 안전합니다. 또한 ILM 정책을 만들기만 하고 인덱스 템플릿(`homelab-docker-logs-*`)에 연결하지 않으면 기존·신규 인덱스 모두 삭제되지 않고 디스크를 계속 채우게 되므로, 템플릿 바인딩 여부와 Elasticsearch 워터마크(디스크 85% 도달 시 읽기 전용 전환)를 함께 점검해야 합니다.
{: .prompt-warning }

---

## 정리

홈서버에서 경량 Docker ELK 스택을 안정적으로 운영하기 전 최종 점검할 체크리스트입니다.

- [ ] **Linux 커널 `vm.max_map_count` 영구 적용**: 호스트에서 `sysctl vm.max_map_count` 값이 `262144` 이상이며 `/etc/sysctl.conf`에 영구 등록되었는가?
- [ ] **JVM 힙 상한 및 단일 노드 고정**: `discovery.type=single-node`와 `ES_JAVA_OPTS=-Xms1g -Xmx1g`, `LS_JAVA_OPTS=-Xms512m -Xmx512m` 설정으로 메모리 고갈을 차단했는가?
- [ ] **내부 포트 루프백 격리 및 Nginx 타임아웃**: Elasticsearch(`9200`)와 Logstash(`5044`)를 `127.0.0.1`에만 바인딩하고, NPM에 `proxy_read_timeout 300s`를 반영했는가?
- [ ] **ILM 정책의 인덱스 템플릿 바인딩**: `homelab-7day-retention` 정책이 `homelab-docker-logs-*` 인덱스 템플릿에 정상 연결되어 7일 경과 인덱스가 자동 정리되는가?

[Prometheus와 Grafana 기반 시계열 메트릭 모니터링](/posts/grafana-homelab-dashboard-alerting-setup/)에 이 ELK 로그 파이프라인을 더하면, 홈서버의 메트릭과 컨테이너 로그를 함께 추적하는 관측성 기반이 완성됩니다.

### 참고 자료

{% linkpreview "https://www.elastic.co/guide/en/elasticsearch/reference/current/docker.html" %}

{% linkpreview "https://www.elastic.co/guide/en/elasticsearch/reference/current/index-lifecycle-management.html" %}
