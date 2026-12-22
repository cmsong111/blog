---
title: "TLS 1.3 핸드셰이크와 OpenSSL 인증서 체인 진단"
description: "TLS 1.3의 1-RTT 핸드셰이크와 순방향 비밀성의 조건, SNI와 인증서 체인, OpenSSL에서 호스트 이름 오류를 진단하는 방법을 정리합니다."
date: 2024-07-08 12:00:00 +0900
tags: [networking, https, security, dns]
alt_url: /en/posts/tls-1-3-handshake-certificate-chain-https/
mermaid: true
---

> HTTPS는 키 배송 문제, 서버 신원 검증, 대용량 처리 성능을 모두 해결하기 위해 비대칭키와 대칭키를 결합한 보안 계층입니다. 이 글에서는 TLS 1.3의 1-RTT 핸드셰이크와 PFS 개선, X.509 인증서 체인 및 SNI 동작 원리, 그리고 `openssl` 진단과 실무 인증서 장애 대응을 정리합니다.

> 기준 환경: RFC 9846(TLS 1.3), RFC 5280(X.509 PKI), OpenSSL 3.x / Java 21
{: .prompt-info }

## HTTPS가 비대칭키와 대칭키를 결합하는 이유

HTTPS가 신뢰할 수 없는 공용 네트워크 위에서 HTTP 트래픽을 보호하려면 세 가지 요건을 동시에 만족해야 합니다. 제3자가 내용을 엿보지 못하는 **기밀성(Confidentiality)**, 전송 도중 변조를 탐지하는 **무결성(Integrity)**, 그리고 실제로 연결한 대상이 올바른 도메인 소유자인지 확인하는 **신원 인증(Authentication)**입니다.

대칭키 암호화만으로 통신하면 속도는 빠르지만, 사전에 만난 적 없는 클라이언트와 서버가 비밀키를 안전하게 나눠 가질 방법(키 배송 문제)이 없습니다. 반대로 비대칭키(공개키·개인키)만으로 모든 HTTP 요청과 응답 본문을 암호화하면 연산 비용이 지나치게 커져 대용량 웹 트래픽을 감당할 수 없습니다.

그래서 HTTPS의 인증서 기반 핸드셰이크는 역할을 나눈 하이브리드 구조를 취합니다. 먼저 **ECDHE(Elliptic Curve Diffie-Hellman Ephemeral)**로 비밀키 자체를 네트워크에 흘리지 않고 양쪽이 동일한 공유 비밀을 합의합니다. 서버는 인증서에 대응하는 개인키로 핸드셰이크 트랜스크립트에 서명(`CertificateVerify`)해 그 키를 실제로 보유하고 있음을 증명합니다. 합의가 끝나면 양쪽은 공유 비밀에서 세션 키를 도출하고, 이후 실제 HTTP 데이터의 기밀성과 무결성은 AES-GCM이나 ChaCha20-Poly1305 같은 대칭 **AEAD(Authenticated Encryption with Associated Data)** 암호로 보호합니다.

## TLS 1.2와 TLS 1.3 핸드셰이크 비교

TLS 1.2의 일반적인 전체 핸드셰이크는 [TCP 연결 수립](/posts/tcp-handshake-time-wait-connection-reuse/) 이후 2-RTT가 필요했습니다. TLS 1.2에서 허용되던 정적 RSA 키 교환은 장기 개인키가 유출되면 과거에 수집된 트래픽도 복호화될 수 있었습니다. TLS 1.3은 정적 RSA 키 교환을 제거했습니다.

아래 그림은 서버 인증서와 ECDHE를 사용하는 전체 핸드셰이크입니다. 첫 `ClientHello`의 `key_share`를 서버가 수락하는 경우입니다.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: ClientHello + key_share + SNI
    S-->>C: ServerHello + key_share
    Note over C,S: 공유 비밀에서 핸드셰이크 키 도출
    S-->>C: EncryptedExtensions + Certificate + CertificateVerify + Finished
    Note over C: 서버 인증서와 핸드셰이크 서명 검증
    C->>S: Finished (핸드셰이크 키)
    C->>S: HTTP 요청 (애플리케이션 키)
    S-->>C: HTTP 응답 (애플리케이션 키)
```

| 비교 항목 | TLS 1.2 | TLS 1.3 |
| :--- | :--- | :--- |
| 일반적인 전체 핸드셰이크 | 2-RTT | 1-RTT |
| 세션 재개 | 1-RTT | 1-RTT, 조건 충족 시 0-RTT 초기 데이터 |
| 키 합의 | RSA, DHE, ECDHE 등 | (EC)DHE, PSK, PSK + (EC)DHE |
| 순방향 비밀성 | 임시 키 교환을 쓰면 지원 | 임시 키 교환을 쓰면 지원 |
| 서버 인증서 | 평문 | `ServerHello` 이후 핸드셰이크 키로 암호화 |

서버가 다른 `key_share`를 요청하는 `HelloRetryRequest` 경로에서는 왕복이 한 번 늘어납니다. 반대로 클라이언트가 `x25519` 같은 널리 쓰이는 키 교환 그룹을 첫 `ClientHello`에 미리 담아 보내고 서버가 이를 수락하면, 별도의 키 협상 왕복을 생략해 1-RTT 만에 핸드셰이크를 마칠 수 있습니다. 또한 TLS 1.3은 `ServerHello` 직후 도출한 핸드셰이크 키로 `EncryptedExtensions`와 `Certificate`를 암호화하므로, TLS 1.2에서 평문으로 노출되던 서버 인증서 정보가 네트워크 관찰자에게 가려집니다.

세션을 재개할 때는 PSK(Pre-Shared Key)만 쓰거나 임시 키 교환을 함께 사용할 수 있습니다. PSK 단독 모드와 0-RTT 초기 데이터에는 순방향 비밀성이 보장되지 않습니다. 초기 데이터에는 재전송(Replay) 위험도 있으므로 같은 요청을 여러 번 받아도 안전한 멱등 조회에만 제한적으로 사용해야 합니다.

## X.509 인증서 체인과 SNI 동작 원리

TLS 클라이언트는 서버가 보낸 인증서만 보고 신뢰를 결정하지 않습니다. 운영체제나 JVM의 신뢰 저장소(Truststore)에 미리 등록된 **루트 CA(Root CA)** 인증서까지 이어지는 **신뢰 체인(Chain of Trust)**을 검증합니다. 실제 발급 구조에서는 루트 CA의 개인키를 오프라인에 격리하고, 그 아래의 **중간 CA(Intermediate CA)**가 서버의 리프(Leaf) 인증서에 서명합니다.

따라서 서버는 리프(서버) 인증서를 먼저 보내고, 체인을 잇는 중간 CA 인증서를 뒤에 붙인 번들(`fullchain.pem`)을 전달해야 합니다. 루트 인증서는 일반적으로 클라이언트의 신뢰 저장소에서 가져오므로 서버가 전송할 필요가 없습니다. 클라이언트는 신뢰 앵커까지 이어지는 인증 경로와 유효기간을 검증하고, 요청한 호스트 이름이 인증서의 **SAN(Subject Alternative Name)**에 있는지도 확인합니다. RFC 5280과 최신 브라우저·TLS 클라이언트는 구식 `CN(Common Name)` 대신 SAN 일치 여부를 기준으로 호스트 이름을 검증합니다.

여러 HTTPS 도메인이 한 IP를 공유하면 서버는 암호화된 HTTP `Host` 헤더를 읽기 전에 어떤 인증서를 내려줄지 골라야 합니다. 이때 `ClientHello`의 **SNI(Server Name Indication)** 확장에 담긴 호스트 이름을 사용합니다. 다만 기본 SNI는 평문으로 전송되어 어떤 도메인에 접속하는지 네트워크 경로에서 보일 수 있으며, 이를 가리는 ECH(Encrypted Client Hello)를 사용하면 실제 서버 이름을 담은 내부 `ClientHello`가 암호화됩니다.

## OpenSSL로 TLS 1.3과 인증서 체인 진단하기

다음은 접속 주소를 바꿔 사용하는 진단 명령입니다. `-servername`으로 SNI를 지정하고, `-verify_hostname`으로 요청한 이름과 인증서를 비교합니다. 검증 오류가 나면 `-verify_return_error`가 연결을 중단합니다. 사설 CA를 사용하는 서버라면 신뢰할 루트 PEM을 `-verifyCAfile`로 지정합니다.

```bash
# 1. TLS 1.3 협상 및 서버가 보낸 인증서 출력
openssl s_client -connect api.example.com:443 \
  -servername api.example.com -tls1_3 -showcerts \
  -verify_hostname api.example.com -verify_return_error < /dev/null

# 2. 인증서 주체, 발급자, 만료일, SAN 빠른 확인
openssl s_client -connect api.example.com:443 \
  -servername api.example.com < /dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
```

`-showcerts`는 서버가 보낸 목록을 표시합니다. 검증 로그의 깊이에는 로컬 저장소의 루트 인증서도 나타날 수 있습니다.

**로컬 TLS 확인**. OpenSSL 3.6.5와 임시 인증서를 사용했습니다. 위 `s_client` 명령의 주소와 검증 이름을 로컬 서버에 맞추고, 해당 인증서를 신뢰하도록 설정하니 `TLSv1.3`과 `Verify return code: 0 (ok)`가 나왔습니다. 검증 이름만 바꾸자 오류 62로 연결이 중단됐습니다. 별도의 로컬 인증서 체인 검사에서는 중간 인증서를 빠뜨리면 오류 20이 발생했습니다.

## 실무 인증서 운영 함정과 정리

> 주의: **중간 인증서가 누락**된 서버는 브라우저의 AIA 자동 조회나 캐시 때문에 웹 화면에서는 정상처럼 보이지만, JVM·Go·`curl` 같은 서버 간 클라이언트에서는 `unable to get local issuer certificate`(오류 20)로 즉시 실패합니다. 또한 **TLS 1.3 0-RTT 초기 데이터**는 네트워크 공격자가 패킷을 그대로 재전송(Replay)할 수 있으므로 결제·주문 생성 같은 비멱등 API에는 절대 활성화하지 않습니다.
{: .prompt-warning }

중간 인증서가 서버 설정에서 빠지면 이를 캐시하거나 AIA(Authority Information Access)를 통해 가져올 수 있는 클라이언트에서는 정상처럼 보일 수 있습니다. 그러나 인증 경로를 자체적으로 완성할 수 없는 백엔드 HTTP 클라이언트나 배치 작업에서는 검증이 실패합니다.

Java 21의 기본 SunJSSE는 명시한 `javax.net.ssl.trustStore`를 사용하며, 설정하지 않았다면 `jssecacerts`, `cacerts` 순으로 찾습니다. JDK 기본 `cacerts`를 직접 수정하면 컨테이너 이미지나 JDK 마이너 버전 업그레이드 시 설정이 유실되므로, 사내 CA가 필요하면 전용 PKCS12 트러스트스토어에 루트 인증서를 등록하고 JVM 옵션(`-Djavax.net.ssl.trustStore=...`)으로 해당 경로를 지정합니다.

```bash
keytool -importcert \
  -alias internal-root-ca \
  -file /etc/ssl/certs/internal-root-ca.crt \
  -keystore /app/certs/custom-truststore.p12 \
  -storetype PKCS12 -storepass:env TRUSTSTORE_PASSWORD
```

갱신 파일이 내려와도 웹 서버나 인그레스 컨트롤러가 재로딩하지 않으면 이전 인증서를 계속 제공할 수 있습니다. 만료 모니터링은 디스크 파일과 함께 실제 HTTPS 엔드포인트의 인증서를 대상으로 삼아야 합니다.

프로덕션 HTTPS 인증서와 TLS 1.3 설정을 점검할 때 아래 항목을 확인합니다.

- [ ] `openssl s_client -showcerts -verify_hostname <host> -verify_return_error`로 `TLSv1.3` 협상과 `Verify return code: 0 (ok)`를 확인합니다.
- [ ] 서버 설정에 리프 인증서뿐 아니라 중간 CA까지 포함한 `fullchain.pem`이 연결되어 있는지 검증합니다.
- [ ] 상태 변경·결제 API 경로에서 0-RTT 초기 데이터(`ssl_early_data`)가 비활성화되어 있는지 확인합니다.
- [ ] 디스크 인증서 파일이 아니라 실제 운영 HTTPS 엔드포인트 기준으로 만료일 알림과 자동 리로드를 점검합니다.

## 참고 자료

{% linkpreview "https://www.rfc-editor.org/rfc/rfc9846.html" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc5280" %}

- [RFC 9846 - TLS 1.3](https://www.rfc-editor.org/rfc/rfc9846.html)
- [OpenSSL 3.6 - s_client](https://docs.openssl.org/3.6/man1/openssl-s_client/)
- [Java 21 - JSSE Reference Guide](https://docs.oracle.com/en/java/javase/21/security/java-secure-socket-extension-jsse-reference-guide.html)
