---
title: "HTTP/1.1부터 HTTP/3까지, 패킷이 유실되면 무엇이 멈출까"
description: "HTTP/1.1의 HOL Blocking 한계부터 HTTP/2 멀티플렉싱·HPACK 헤더 압축, 그리고 UDP 기반 HTTP/3(QUIC)의 0-RTT와 연결 유지 구조까지 비교 정리합니다."
date: 2024-07-01 12:00:00 +0900
tags: [networking, https, performance, backend]
alt_url: /en/posts/http-1-1-to-http-2-and-http-3-quic-evolution/
mermaid: true
---

> 웹 리소스가 늘어나고 모바일 네트워크가 주류가 되면서, HTTP는 텍스트 순차 전송에서 바이너리 멀티플렉싱을 거쳐 UDP 기반 QUIC으로 진화했습니다. 이 글에서는 HTTP/1.1, HTTP/2, HTTP/3가 각각 어떤 HOL Blocking을 해소하고 어떤 운영 트레이드오프를 남겼는지 RFC 스펙과 실무 진단 명령으로 정리합니다.

> 기준 환경: RFC 9110~9114(HTTP/1.1~3), RFC 9000(QUIC), Nginx 1.25.1+ / curl 8.x
{: .prompt-info }

## HTTP/1.1의 Keep-Alive와 앱 레벨 HOL Blocking

HTTP/1.1은 기본 지속 연결(`Keep-Alive`)로 매 요청마다 TCP 연결을 여는 비용을 줄였습니다. 그러나 텍스트 메시지에는 요청과 응답을 구분할 식별자가 없어, 반드시 **요청 순서대로 응답해야 하는 제약**이 남았습니다.

연속 요청을 보내는 파이프라이닝(Pipelining)이 도입되었지만, 첫 번째 느린 응답 하나가 뒤따르는 모든 응답을 막는 **Application-level HOL(Head-of-Line) Blocking**과 프록시 호환성 문제로 브라우저에서 비활성화되었습니다. 이를 우회하려 브라우저는 출처별 병렬 연결을 사용했습니다. 정적 자산을 여러 호스트로 나누는 도메인 샤딩은 DNS 조회와 TLS 핸드셰이크를 늘렸습니다. 압축되지 않은 `Cookie`와 `User-Agent` 헤더도 요청마다 반복해서 전송됐습니다.

## HTTP/2의 바이너리 프레이밍과 TCP 레벨 한계

HTTP/2(RFC 9113)는 **바이너리 프레이밍 계층**을 도입해 메시지를 `HEADERS`, `DATA` 프레임으로 쪼개고 고유 **Stream ID**를 부여했습니다. 덕분에 단일 TCP 커넥션 위에서 여러 요청과 응답 프레임을 비동기적으로 뒤섞어 보내는 **멀티플렉싱(Multiplexing)**이 가능해졌습니다.

HPACK은 61개 항목의 정적 테이블과 연결별 동적 테이블을 써서 반복 헤더를 압축합니다. 문자열에는 허프만 인코딩을 선택적으로 적용합니다. 인증 정보처럼 민감한 값은 동적 테이블에 넣지 않는 표현을 사용할 수 있습니다.

하지만 전송 계층을 들여다보면 HTTP/2에도 한계가 남습니다. 하부가 여전히 **단일 TCP 바이트 스트림**이기 때문입니다. 스트림 1의 데이터를 포함한 TCP 세그먼트 하나가 유실되면, 커널은 재전송이 완료될 때까지 뒤따라 정상 도착한 스트림 3·5의 데이터도 애플리케이션으로 넘기지 못합니다. 앱 레벨 병목을 풀었더니 **TCP 레벨 HOL Blocking**이 전체 스트림을 멈추는 구조입니다.

## HTTP/3와 QUIC의 전송 계층 재설계

중간 라우터와 방화벽이 새로운 TCP 옵션을 차단하는 경직화(Ossification) 때문에, IETF는 **UDP 위 사용자 공간에 자체 신뢰성·혼잡제어·암호화를 구현한 QUIC(RFC 9000)**과 HTTP/3(RFC 9114)를 설계했습니다.

```mermaid
flowchart TD
    H1["HTTP/1.1 (TCP)<br/>텍스트 · 순차 응답"]
    B1["병목: 앱 레벨 HOL Blocking<br/>중복 헤더 · 병렬 연결로 완화"]
    H2["HTTP/2 (TCP)<br/>바이너리 멀티플렉싱 · HPACK"]
    B2["병목: TCP 패킷 유실 시<br/>누락 지점 이후 바이트 전달 대기"]
    H3["HTTP/3 (QUIC / UDP + TLS 1.3)<br/>독립 스트림 · 1-RTT · 선택적 0-RTT · CID"]

    H1 --> B1
    B1 -->|"바이너리 프레이밍 도입"| H2
    H2 --> B2
    B2 -->|"UDP 기반 전송 계층 재설계"| H3
```

QUIC의 핵심 개선은 세 가지입니다.

1. **TLS 1.3 통합 핸드셰이크**. QUIC은 전송 계층 연결 수립과 TLS 1.3 협상을 함께 진행합니다. 일반적인 최초 연결은 1-RTT이며, 재연결할 때 서버가 허용하면 0-RTT로 초기 데이터를 보낼 수 있습니다. [TLS 1.3 핸드셰이크와 인증서 검증](/posts/tls-1-3-handshake-certificate-chain-https/)에서 두 경우를 나눠 설명합니다.
2. **독립 스트림과 QPACK**. 유실된 데이터는 해당 스트림에서 순서대로 복구됩니다. 다른 스트림의 수신 데이터는 TCP와 달리 그 빈자리를 기다리지 않습니다. 다만 여러 스트림이 혼잡 제어를 공유하고, QPACK 동적 테이블 참조가 아직 도착하지 않으면 해당 헤더 블록의 디코딩은 대기할 수 있습니다.
3. **Connection ID 기반 연결 유지**. 클라이언트 IP나 포트가 바뀌어도 QUIC은 Connection ID로 기존 연결을 찾습니다. 연결 설정과 새 경로 검증 결과에 따라 Wi-Fi에서 모바일 데이터로 넘어갈 때도 연결을 이어갈 수 있습니다.

| 비교 항목 | HTTP/1.1 | HTTP/2 | HTTP/3 (QUIC) |
| :--- | :--- | :--- | :--- |
| 전송 계층 | TCP | TCP | UDP (QUIC 신뢰성 내장) |
| 멀티플렉싱 | 미지원 (다중 연결) | 단일 TCP 멀티플렉싱 | 독립 QUIC 스트림 |
| 헤더 압축 | 없음 | HPACK | QPACK |
| 연결 수립(HTTPS) | TCP 1 + TLS 1~2-RTT | TCP 1 + TLS 1~2-RTT | 일반적으로 최초 1-RTT / 재연결 시 0-RTT 선택 가능 |
| HOL Blocking | 앱 + TCP 계층 | TCP 계층 잔존 | 전송 계층 HOL 해소 |
| 네트워크 전환 | 연결 끊김 | 연결 끊김 | 경로 검증 후 유지 가능 |

## 프로토콜 협상 확인과 CLI 진단

HTTPS에서 HTTP/2와 HTTP/3는 각각 ALPN의 `h2`, `h3`로 협상합니다. `Alt-Svc`는 클라이언트에 HTTP/3 접속 주소를 알려주는 방법 중 하나입니다. 아래 설정 예시는 Nginx 1.25.1 이상에서 HTTP/2와 HTTP/3 모듈을 포함한 빌드가 필요합니다.

```nginx
# /etc/nginx/conf.d/api.conf
server {
    listen 443 quic reuseport;
    listen 443 ssl;
    http2 on;

    server_name api.example.com;
    ssl_certificate     /etc/letsencrypt/live/api.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/api.example.com/privkey.pem;
    ssl_protocols       TLSv1.3;

    add_header Alt-Svc 'h3=":$server_port"; ma=86400' always;
}
```

아래는 협상 버전과 지연 시간을 확인하는 명령 예시입니다. `curl -V`의 Features에 HTTP2와 HTTP3가 있는지 확인합니다. `--http2` 요청은 첫 응답 줄을 직접 확인하고, HTTP/3만 확인할 때는 폴백이 없는 `--http3-only`를 사용합니다.

```bash
# 1. HTTP/2 응답 및 Alt-Svc 헤더 확인
curl -sS --http2 -D - -o /dev/null https://api.example.com | grep -iE "^HTTP/|alt-svc"

# 2. HTTP/3 전용 요청 및 연결/TLS/TTFB 시간 측정
curl -sS -o /dev/null --http3-only \
  -w "proto=%{http_version} connect=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s\n" \
  https://api.example.com
```

두 명령은 협상과 응답 확인용입니다. `connect`, `tls`, `ttfb`는 모두 요청 시작부터 각 이벤트까지 잰 누적 시간입니다.

**로컬 HTTP/2 확인**. curl 8.7.1로 Node.js HTTPS 테스트 서버에 GET을 보내 `HTTP/2 200`과 예제로 설정해 둔 `Alt-Svc` 헤더를 확인했습니다. 이 curl 빌드에는 HTTP/3 기능이 없어 두 번째 명령과 UDP 폴백은 진단 예시로 남겼습니다.

## 실무 도입 시 운영 함정과 정리

프로덕션에 HTTP/2와 HTTP/3를 적용할 때는 프로토콜 스펙 밖의 인프라 제약을 반드시 고려해야 합니다.

> 주의: 사내망·공공 Wi-Fi 방화벽이 UDP 443을 차단하거나 속도를 제한하는 환경이 많으므로, HTTP/3를 단독 강제하지 말고 반드시 TCP 443(HTTP/2)과 클라이언트가 폴백할 수 있도록 열어 둡니다.
{: .prompt-warning }

- **0-RTT 재전송 위험**. 초기 데이터는 재전송되어 같은 요청이 다시 처리될 수 있습니다. 결제처럼 부작용이 있는 요청에는 초기 데이터를 사용하지 않습니다. 서버는 재전송을 감당할 수 없는 요청의 조기 처리를 거부할 수 있습니다.
- **내부 마이크로서비스 HTTP/2와 L4 로드밸런싱 불균형**: HTTP/2는 단일 장기 TCP 커넥션에 여러 요청을 실으므로 커넥션 단위로 분배하는 L4 로드밸런서(AWS NLB, kube-proxy) 뒤에서 오토스케일링이 일어나도 기존 연결의 요청은 새 Pod로 분산되지 않습니다. 불균형이 오래 지속되면 L7 프록시나 클라이언트 측 부하 분산을 검토할 수 있습니다.

프로덕션에 HTTP/2 또는 HTTP/3를 도입하기 전에 아래 항목을 점검합니다.

- [ ] `Alt-Svc`로 HTTP/3를 광고할 때도 UDP 차단 클라이언트가 폴백할 수 있도록 TCP 443(HTTP/2)을 함께 유지합니다.
- [ ] 비멱등 API 경로에서는 0-RTT 초기 데이터를 비활성화하거나 재전송 방지 토큰 없이는 `ssl_early_data off`를 유지합니다.
- [ ] 오토스케일링 이후 장기 HTTP/2·gRPC 커넥션이 기존 Pod에만 묶여 트래픽 불균형을 만들지 않는지 확인합니다.
- [ ] 사내망 외부 환경에서 `curl`로 `Alt-Svc` 헤더와 `--http3-only` 응답 시간을 직접 검증합니다.

## 참고 자료

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9113" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9114" %}

- [RFC 9000 - QUIC](https://datatracker.ietf.org/doc/html/rfc9000)
- [RFC 9204 - QPACK](https://www.rfc-editor.org/rfc/rfc9204.html#section-2.1.2)
- [RFC 8470 - Using Early Data in HTTP](https://www.rfc-editor.org/rfc/rfc8470.html)
- [Nginx HTTP/2](https://nginx.org/en/docs/http/ngx_http_v2_module.html#http2) · [Nginx HTTP/3](https://nginx.org/en/docs/http/ngx_http_v3_module.html)
- [RFC 7541 - HPACK](https://www.rfc-editor.org/rfc/rfc7541.html)
- [curl - HTTP/3 options and timings](https://curl.se/docs/manpage.html#--http3-only)
