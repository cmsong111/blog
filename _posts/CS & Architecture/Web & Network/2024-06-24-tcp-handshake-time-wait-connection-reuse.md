---
title: "TCP 연결이 닫혀도 TIME_WAIT가 남는 이유"
description: "TCP 연결 수립과 4-Way 종료 과정, TIME_WAIT 상태가 남는 이유, 리눅스 임시 포트 고갈 원인과 HTTP Keep-Alive·커넥션 풀 대응을 정리합니다."
date: 2024-06-24 12:00:00 +0900
tags: [networking, linux, performance, troubleshooting]
alt_url: /en/posts/tcp-handshake-time-wait-connection-reuse/
mermaid: true
---

> 외부 API 호출이 몰릴 때 `Cannot assign requested address`가 나오면 같은 목적지로 향하는 임시 포트부터 확인할 수 있습니다. 이 글에서는 TCP 핸드셰이크의 커널 큐 동작, `TIME_WAIT`가 남는 이유, 임시 포트 고갈 진단과 커넥션 풀 해결 방법을 정리합니다.

> 기준 환경: RFC 9293(TCP), Linux Kernel 6.x, Spring Boot 3.2+ / Apache HttpClient 5.2+ / Java 21
{: .prompt-info }

## TCP 3-Way Handshake와 커널 큐 구조

TCP는 양방향 시퀀스 번호(ISN)를 동기화하기 위해 `SYN` → `SYN-ACK` → `ACK` 3단계 핸드셰이크를 거쳐 `ESTABLISHED` 상태에 진입합니다. 리눅스 커널 내부에서는 리스닝 소켓 뒤에 두 개의 큐가 이 과정을 처리합니다.

1. **SYN Queue**: 서버가 `SYN`을 받고 `SYN-ACK`를 보낸 `SYN_RECV` 연결이 대기하는 큐입니다(`net.ipv4.tcp_max_syn_backlog` 영향).
2. **Accept Queue**: 최종 `ACK`가 도착해 연결이 수립된 소켓이 이동하는 큐입니다. 크기는 `min(backlog, net.core.somaxconn)`로 제한되며, 서버 프로세스가 `accept()`를 호출할 때 비로소 소비됩니다.

트래픽 폭주로 Accept Queue가 가득 차면 리눅스 기본값(`tcp_abort_on_overflow = 0`)에서는 커널이 새 `SYN`을 버리거나 최종 `ACK`를 처리하지 못할 수 있습니다. 이 경우 클라이언트나 서버가 핸드셰이크 패킷을 재전송하면서 연결 수립이 늦어질 수 있습니다.

## 4-Way Handshake와 TIME_WAIT가 2MSL을 유지하는 이유

연결 종료 시에는 양방향 스트림을 각각 닫는 보통 그림처럼 네 단계로 진행됩니다. 먼저 `FIN`을 보내는 쪽이 **Active Close**, 수신하는 쪽이 **Passive Close**입니다.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: FIN 전송 (Active Close)
    Note over C: FIN_WAIT_1
    S-->>C: ACK 응답
    Note over S: CLOSE_WAIT
    Note over C: FIN_WAIT_2
    S->>C: FIN 전송 (Passive Close)
    Note over S: LAST_ACK
    C-->>S: 마지막 ACK 응답
    Note over C: TIME_WAIT (Linux 60초)
    Note over S: CLOSED
```

Active Close 측이 마지막 `ACK`를 보낸 뒤 즉시 닫히지 않고 **`TIME_WAIT`** 상태로 **2MSL**(Linux 6.12에서 타이머 `TCP_TIMEWAIT_LEN`은 60초)을 기다리는 이유는 두 가지입니다.

- **마지막 ACK 유실 대비**: 마지막 `ACK`가 유실되면 `LAST_ACK` 상태의 상대가 `FIN`을 재전송합니다. 소켓이 이미 닫혀 있으면 `RST`를 반환해 비정상 종료가 되므로, 재전송된 `FIN`에 `ACK`를 다시 보낼 시간을 확보합니다.
- **지연 패킷 혼선 방지**: 같은 4-Tuple(출발지/목적지 IP·Port)로 새 연결을 곧바로 열었을 때, 이전 연결의 지연 패킷이 뒤늦게 도착해 새 스트림 데이터를 오염시키는 현상을 차단합니다.

실무에서 자주 혼동하는 `TIME_WAIT`와 `CLOSE_WAIT`는 원인과 대응이 정반대입니다.

| 구분 | TIME_WAIT | CLOSE_WAIT |
| :--- | :--- | :--- |
| 발생 주체 | Active Close (먼저 종료 요청) | Passive Close (`FIN` 수신 측) |
| 발생 원인 | TCP 정상 종료 보호 절차 | 상대가 닫았고 로컬 애플리케이션 종료 대기 |
| 유지 시간 | 2MSL (리눅스 60초) 후 자동 회수 | 로컬 애플리케이션이 소켓을 닫을 때까지 |
| 장애 증상 | 임시 포트(Ephemeral Port) 고갈 | 파일 디스크립터(FD) 고갈 |
| 우선 대응 | HTTP Keep-Alive·커넥션 풀 | 스트림 해제 코드·타임아웃 수정 |

## 임시 포트 고갈 진단과 리눅스 커널 확인

외부 API를 대량 호출하는 백엔드 서버는 Active Close 주체가 되기 쉽습니다. 리눅스 아웃바운드 연결은 `net.ipv4.ip_local_port_range`(기본 `32768 60999`, 약 28,232개)에서 임시 포트를 할당받습니다. 하나의 출발지 IP에서 같은 목적지로 초당 500건의 새 TCP 연결을 열고 클라이언트가 먼저 닫는다면, 60초 동안 약 30,000개의 임시 포트가 필요하다는 계산이 나옵니다. 실제 개수는 연결 종료와 재사용에 따라 달라집니다. 자동 할당할 포트가 바닥나면 Linux의 `connect()`가 `EADDRNOTAVAIL`을 반환할 수 있습니다.

다음은 Linux 진단 명령 예시입니다. 목적지 IP는 점검할 서버 주소로 바꿉니다.

```bash
# 1. TCP 상태별 소켓 집계
ss -tan | awk 'NR>1 {cnt[$1]++} END {for (s in cnt) print s, cnt[s]}' | sort -k2 -nr

# 2. 특정 목적지로 묶인 TIME-WAIT 개수 확인
ss -Htan state time-wait dst 10.20.30.40:443 | wc -l

# 3. 임시 포트 범위, Accept Queue 상한, TIME_WAIT 재사용 파라미터 조회
sysctl net.ipv4.ip_local_port_range net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_tw_reuse

# 4. Accept Queue 오버플로 누적 확인
nstat -az TcpExtListenOverflows TcpExtListenDrops
```

`nstat -az`는 누적값을 보여줍니다. 장애 구간의 전후 값을 비교해 증가량을 확인합니다.

## 커넥션 풀을 통한 포트 고갈 해결

HTTP Keep-Alive와 커넥션 풀을 사용하면 기존 `ESTABLISHED` 소켓을 재사용해 새 핸드셰이크와 `TIME_WAIT` 누적을 줄일 수 있습니다. 다음은 Spring Boot 3.2부터 제공되는 `RestClient.Builder`에 Apache HttpClient 5.2 이상의 풀을 연결하는 설정 예시입니다. Spring이 관리하는 요청 팩토리가 컨텍스트 종료 시 풀과 유휴 연결 정리 스레드를 닫습니다.

```kotlin
// src/main/kotlin/com/example/config/HttpClientConfig.kt
package com.example.config

import org.apache.hc.client5.http.config.ConnectionConfig
import org.apache.hc.client5.http.impl.classic.HttpClients
import org.apache.hc.client5.http.impl.io.PoolingHttpClientConnectionManagerBuilder
import org.apache.hc.core5.util.TimeValue
import org.apache.hc.core5.util.Timeout
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.client.HttpComponentsClientHttpRequestFactory
import org.springframework.web.client.RestClient

@Configuration(proxyBeanMethods = false)
class HttpClientConfig {

    @Bean
    fun externalRequestFactory(): HttpComponentsClientHttpRequestFactory {
        val connConfig = ConnectionConfig.custom()
            .setConnectTimeout(Timeout.ofSeconds(2))
            .setSocketTimeout(Timeout.ofSeconds(5))
            .setTimeToLive(TimeValue.ofMinutes(3))
            .build()

        val manager = PoolingHttpClientConnectionManagerBuilder.create()
            .setDefaultConnectionConfig(connConfig)
            .setMaxConnTotal(200)
            .setMaxConnPerRoute(50)
            .build()

        val httpClient = HttpClients.custom()
            .setConnectionManager(manager)
            .evictExpiredConnections()
            .evictIdleConnections(TimeValue.ofSeconds(30))
            .build()

        return HttpComponentsClientHttpRequestFactory(httpClient)
    }

    @Bean
    fun externalRestClient(
        builder: RestClient.Builder,
        externalRequestFactory: HttpComponentsClientHttpRequestFactory,
    ): RestClient = builder.requestFactory(externalRequestFactory).build()
}
```

**로컬 실행**. Java 21, Kotlin 1.9.25, Spring Framework 6.2.19, HttpClient 5.5.2에서 이 설정으로 같은 테스트 서버에 GET을 두 번 보냈습니다. 두 응답이 모두 200이었고 서버가 본 클라이언트 출발지 포트는 같았습니다. Spring 컨텍스트를 닫은 뒤에는 풀에서 연결을 빌릴 수 없었습니다. 위 `ss` 명령과 임시 포트 고갈 계산은 Linux 환경을 위한 별도 진단 예시입니다.

단일 외부 호스트 호출이 많다면 기본값이 작은 `maxConnPerRoute`를 트래픽에 맞게 늘리고, `evictIdleConnections`는 상대 서버의 Keep-Alive 타임아웃(예: Nginx 65초, ALB 60초)보다 짧게 설정해 상대가 이미 닫은 연결을 꺼낼 가능성을 줄일 수 있습니다. 또한 `timeToLive`를 함께 두면 클라우드 로드밸런서 IP가 DNS 상에서 교체될 때 오래된 연결에 계속 묶이는 현상을 완화할 수 있습니다.

## 커널 튜닝을 피해야 할 때와 운영 함정

> Linux 6.12 기준으로 `tcp_tw_reuse`의 기본값 `2`는 루프백 연결에 적용됩니다. `1`은 프로토콜상 안전할 때 루프백 밖에서도 재사용을 허용합니다. NAT 뒤 여러 호스트의 타임스탬프를 같은 호스트의 값으로 간주하던 문제는 Linux 4.12에서 제거된 [`tcp_tw_recycle`](https://github.com/torvalds/linux/commit/4396e46187ca5070219b81773c4e65088dac50cc)에 해당합니다.
{: .prompt-warning }

단발성 CLI 작업자처럼 커넥션 풀을 두기 어려운 환경이라면 `ip_local_port_range` 확장이나 `net.ipv4.tcp_tw_reuse = 1`을 보조 수단으로 검토할 수 있습니다. 그러나 상시 실행되는 백엔드에서 커널 파라미터만 먼저 조정하면 커넥션 풀 누락이나 스트림 미반환 같은 근본 원인을 가리게 됩니다. 특히 `CLOSE_WAIT`가 쌓이는 장애는 커널 설정으로 해결되지 않으므로 애플리케이션의 응답 스트림 해제 코드와 타임아웃부터 점검해야 합니다.

네트워크 장애 대응 시 아래 항목을 순서대로 확인합니다.

- [ ] `ss -tan`으로 `TIME_WAIT`(Active Close·풀 미사용)와 `CLOSE_WAIT`(응답 스트림 미반환)을 먼저 구분합니다.
- [ ] 연결 지연이 1초·3초 단위로 튀면 `nstat -az TcpExtListenOverflows` 증가량을 확인합니다.
- [ ] HTTP 클라이언트의 `maxConnPerRoute`와 `maxConnTotal`을 라이브러리 기본값에 두지 않고 명시적으로 산정합니다.
- [ ] 클라이언트의 유휴 커넥션 회수 주기를 업스트림 프록시·로드밸런서의 Keep-Alive 타임아웃보다 짧게 유지합니다.

## 참고 자료

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9293" %}

{% linkpreview "https://docs.kernel.org/networking/ip-sysctl.html" %}

- [Spring Framework 6.1 - HttpComponentsClientHttpRequestFactory](https://docs.spring.io/spring-framework/docs/6.1.x/javadoc-api/org/springframework/http/client/HttpComponentsClientHttpRequestFactory.html#destroy())
- [iproute2 - ss](https://man7.org/linux/man-pages/man8/ss.8.html)
- [Linux 6.12 - SNMP counters](https://docs.kernel.org/6.12/networking/snmp_counter.html#tcpextlistenoverflows-and-tcpextlistendrops)
