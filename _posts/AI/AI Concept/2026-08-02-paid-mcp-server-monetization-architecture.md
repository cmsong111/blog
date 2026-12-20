---
title: "유료 MCP 서버 수익화 아키텍처와 x402·Stripe MPP·Cloudflare 설계 비교"
description: "MCP 서버에 과금 계층을 얹는 4계층 구조와 x402, Stripe MPP, Cloudflare Monetization Gateway, OAuth 2.1 구독 모델의 동작 원리와 선택 기준을 정리합니다."
date: 2026-08-02 10:00:00 +0900
tags: [mcp, ai-agent, architecture, oauth2, backend]
alt_url: /en/posts/paid-mcp-server-monetization-architecture/
mermaid: true
---

> MCP 스펙은 OAuth 2.1 기반 호출자 식별까지만 정의하며 결제 프로토콜을 코어에 포함하지 않습니다. 유료 MCP 서버를 직접 운영할 때 필요한 4계층 과금 아키텍처와 x402, Cloudflare, Stripe MPP, OAuth 2.1 SaaS 미터링 방식의 내부 동작과 선택 기준을 비교합니다.

> 본 문서는 MCP `2026-07-28` 스펙, Linux Foundation 산하 x402 Foundation(2026년 4월), Stripe Machine Payments Protocol(MPP, 2026년 3월), Cloudflare Agents SDK 및 Monetization Gateway(2026년 7월 발표) 공식 문서를 기준으로 작성되었습니다.
{: .prompt-info }

## 1. MCP 코어에 결제가 없는 이유와 4계층 수익화 아키텍처

원격 MCP(Model Context Protocol) 서버를 구축해 외부 AI 에이전트나 기업 고객에게 공개할 때 가장 먼저 부딪히는 질문은 "도구 호출당 요금을 어떻게 받을 것인가"입니다. 앞서 [MCP 2026-07-28 Stateless 아키텍처와 모던 설계](/posts/mcp-2026-07-28-stateless-modern-architecture/)에서 정리했듯, 최신 MCP 스펙은 Streamable HTTP 전송과 OAuth 2.1 기반 인증·인가까지는 표준화했지만 결제나 정산 메커니즘은 프로토콜 코어에 두지 않았습니다.

이유는 단순합니다. 결제 수단(신용카드, 계좌이체, 스테이블코인), 과금 단위(호출당 정액, 토큰·행 수 종량제, 월 구독), 세무·인보이스 규제는 지역과 비즈니스 모델마다 극단적으로 다릅니다. 이를 전송 프로토콜 스펙에 고정하면 프로토콜 진화 속도가 느려지고 특정 결제 사업자에 종속될 위험이 커집니다.

따라서 유료 MCP 서버는 MCP 프로토콜 본체(Tool Handler)를 그대로 둔 채 앞단에 **4개의 책임 계층**을 덧씌우는 구조로 설계합니다.

```mermaid
flowchart TD
    A["AI 에이전트 / MCP 클라이언트"] --> B["1. 게이트웨이 · 페이월 (탐색/실행 분리)"]
    B -->|"tools/list (무료)"| E["MCP Tool Handler"]
    B -->|"tools/call (유료)"| C["2. 결제 검증 / Facilitator"]
    C --> D["3. 멱등성 · 한도 가드 (Idempotency & Cap)"]
    D --> E
```

각 계층이 맡는 역할은 명확히 분리됩니다.

1. **게이트웨이 · 페이월 계층**: MCP 라이프사이클 메서드 중 `initialize`와 `tools/list`는 무료로 통과시키고, 실제 연산·외부 API 비용이 발생하는 `tools/call` 요청에만 과금 게이트를 적용합니다. 에이전트가 툴 목록과 JSON Schema를 읽지 못하면 어떤 툴을 호출할지 결정조차 못 하므로 탐색과 실행을 반드시 분리해야 합니다.
2. **결제 검증 · Facilitator 계층**: 요청이 유료 툴을 가리킬 때 호출자의 자격을 확인합니다. 구독형 모델이라면 OAuth 2.1 토큰으로 테넌트의 플랜과 잔여 크레딧을 조회하고, HTTP `402` 기반 모델이라면 요청에 실린 결제 서명이나 바우처를 검증합니다.
3. **멱등성 · 한도 가드 계층**: 네트워크 타임아웃으로 에이전트가 같은 요청을 재전송할 때 이중 과금이나 이중 실행이 일어나지 않도록 `(tool, caller, request_id)` 단위로 1결제 1실행을 보장합니다. 동시에 에이전트 추론 루프가 고장 났을 때 수천 번 연속 호출하는 사고를 막는 상한선(Hard Cap)을 둡니다.
4. **MCP Tool Handler**: 앞선 세 계층을 모두 통과한 요청만 받아 실제 비즈니스 로직을 실행하고 결과를 반환합니다. 핸들러 내부에 결제 SDK 호출이 뒤섞이지 않도록 분리하면, 나중에 결제 수단을 추가하거나 가격 정책을 바꿀 때 도메인 코드를 건드리지 않아도 됩니다.

현재 실무 생태계에서는 이 4계층을 구현하는 방식으로 크게 **x402 + Cloudflare**, **Stripe MPP**, **OAuth 2.1 + Stripe SaaS 미터링** 세 가지 아키텍처가 자리 잡았습니다.

## 2. x402 프로토콜과 HTTP 402 기반 무계정 소액 결제 흐름

자율 에이전트가 사전에 회원가입을 하거나 API 키를 발급받지 않고도 필요한 순간에 툴을 호출하고 몇 센트 단위로 즉시 결제하게 만들려는 시도가 **x402**입니다. x402는 Coinbase가 HTTP 표준 상태 코드 `402 Payment Required`를 활용해 제안했고, 2026년 4월 2일부터 Linux Foundation 산하 **x402 Foundation**(Cloudflare, Stripe, Google, Visa, AWS, Shopify 등 참여)이 Apache 2.0 라이선스·프로토콜 수수료 0% 원칙으로 관리하는 오픈 표준입니다.

기존 SaaS API는 `회원가입 → 카드 등록 → API 키 발급 → 월말 정산`이라는 사람 중심의 온보딩을 전제로 합니다. 반면 x402는 HTTP 요청 한 번의 왕복 안에 결제 요구와 증명을 모두 녹여 계정 없는 Stateless 과금을 구현합니다.

```mermaid
sequenceDiagram
    participant Agent as "에이전트 (지갑)"
    participant Server as "유료 MCP 서버"
    participant Fac as "Facilitator (엣지)"
    Agent->>Server: "tools/call (결제 헤더 없음)"
    Server-->>Agent: "402 Payment Required (가격·지갑·네트워크)"
    Agent->>Server: "tools/call 재시도 (_meta x402/payment)"
    Server->>Fac: "서명 검증 및 비동기 정산 요청"
    Fac-->>Server: "검증 통과 (결제 영수증)"
    Server-->>Agent: "200 OK + 툴 결과 (_meta x402/payment-response)"
```

MCP 전송 스펙 위에서 x402가 동작하는 구체적인 필드 구조는 다음과 같습니다.

- **결제 요구 (Challenge)**: 결제 정보 없이 유료 툴을 호출하면 서버는 HTTP `402 Payment Required` 또는 JSON-RPC 에러 코드 `402`와 함께 `PaymentRequirementsResponse`(예: `0.01 USDC`, 네트워크 `base` 또는 `solana`, 수신 지갑 주소)를 반환합니다.
- **결제 증명 재전송 (Payment Payload)**: 에이전트 클라이언트는 보유한 지갑으로 결제 페이로드에 서명한 뒤, HTTP 레이어에서는 `X-Payment` 헤더로, MCP JSON-RPC 전송 레이어에서는 요청의 `_meta["x402/payment"]` 필드에 서명 페이로드를 담아 동일 호출을 재전송합니다.
- **Facilitator 검증 및 지연 정산 (Deferred Settlement)**: MCP 서버가 직접 블록체인 노드를 운영하거나 온체인 컨펌을 기다리면 응답 지연이 수 초 이상 늘어납니다. 대신 `https://x402.org/facilitator`나 Cloudflare 엣지 Facilitator에 서명 검증을 위임합니다. Facilitator는 엣지에서 암호학적 서명과 잔액 조건을 즉시 검증해 1~2초 미만 지연으로 응답을 돌려주고, 실제 온체인 정산은 비동기 배치로 처리합니다. 건당 수수료는 0.1센트 미만이며 신용카드와 달리 차지백(Chargeback) 리스크가 없습니다.
- **정산 확인 응답**: 툴 실행이 끝나면 서버는 응답의 `_meta["x402/payment-response"]`에 정산 결과를 담아 돌려줍니다.

## 3. Cloudflare Agents SDK와 Monetization Gateway 엣지 과금 구조

x402 프로토콜을 실제 MCP 서버에 적용할 때 가장 성숙한 도구 체인을 제공하는 곳은 Cloudflare입니다. Cloudflare는 구현 주체와 기존 인프라 유무에 따라 **코드 레벨(Agents SDK)**과 **인프라 레벨(Monetization Gateway)** 두 가지 경로를 지원합니다.

### 코드 레벨: Cloudflare Agents SDK (`withX402`, `paidTool`)

TypeScript 기반 Cloudflare Workers 위에서 새 MCP 서버를 만든다면 `agents/x402` 패키지의 `withX402` 래퍼와 `paidTool` 프리미티브를 사용할 수 있습니다. 같은 MCP 서버 안에서 일반 `tool()`(무료)과 `paidTool()`(유료)을 자연스럽게 섞어 등록할 수 있는 점이 장점입니다.

```typescript
// src/server.ts (Cloudflare Agents SDK + agents/x402 예시)
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { withX402 } from "agents/x402";
import { z } from "zod";

const baseServer = new McpServer({ name: "analytics-mcp", version: "1.0.0" });

const server = withX402(baseServer, {
  network: "base",
  recipient: "0xRecipientWalletAddress...",
  facilitator: { url: "https://x402.org/facilitator" },
});

// 무료 툴: 탐색 및 단순 보조 기능
server.tool(
  "health_check",
  "서버 상태를 확인합니다.",
  {},
  async () => ({ content: [{ type: "text", text: "ok" }] })
);

// 유료 툴: 결제 검증 통과 후에만 handler 실행
server.paidTool(
  "run_market_query",
  "실시간 시장 데이터를 조회합니다.",
  0.01, // 호출당 0.01 USDC
  { symbol: z.string() },
  {},
  async ({ symbol }) => ({
    content: [{ type: "text", text: `Query result for ${symbol}` }],
  })
);
```

위 코드는 `agents` 패키지와 `@modelcontextprotocol/sdk`가 구성된 Workers 환경 기준의 핵심 발췌이며, 실제 배포 시에는 `McpAgent` 클래스 마운트와 환경 변수 기반 수신 지갑 주입이 함께 필요합니다.

호출하는 에이전트 측에서는 `withX402Client`를 사용해 `402` 응답을 자동 처리합니다. 특히 `callTool`의 첫 번째 인자로 `onPaymentRequired` 콜백을 넘기면 결제 직전에 사용자 승인 모달(Human-in-the-Loop)을 띄울 수 있고, `null`을 넘기면 사전 설정된 지갑 한도 내에서 에이전트가 완전 자율로 결제합니다.

### 인프라 레벨: Cloudflare Monetization Gateway

이미 Spring Boot나 Python FastAPI로 작성해 운영 중인 MCP 서버가 있다면 결제 SDK를 오리진 애플리케이션에 직접 심기 부담스럽습니다. Cloudflare가 2026년 7월 1일 발표한 **Monetization Gateway**는 이 문제를 엣지 프록시 계층으로 끌어올려 해결합니다.

전 세계 330여 개 도시에 분산된 Cloudflare 엣지가 오리진 MCP 서버 앞단에 서서 x402 핸드셰이크를 대신 수행합니다. 운영자는 오리진 코드를 수정하지 않고 Cloudflare 표현식 규칙만으로 다음 정책을 걸 수 있습니다.

- 특정 엔드포인트나 MCP 라우트에 고정 단가 또는 응답 크기·유형 기반 가변 단가 부과
- 오리진 서버가 반환한 `401 Unauthorized`를 엣지에서 가로채 `402 Payment Required`로 변환해 무계정 결제 플로우로 유도
- 결제 검증이 완료된 요청만 오리진 MCP 서버로 프록시 전달

## 4. Stripe MPP와 Dual-Challenge 멀티 레일 아키텍처

x402는 빠르고 수수료가 낮지만 치명적인 제약이 하나 있습니다. **에이전트와 호출자 모두가 블록체인 지갑과 스테이블코인을 보유해야 한다**는 점입니다. 기업 환경이나 일반 소비자가 쓰는 에이전트는 크립토 지갑 대신 기존 신용카드나 법인 계정에 연결된 경우가 훨씬 많습니다.

이 공백을 메우기 위해 Stripe와 Tempo가 2026년 3월 18일 공개한 오픈 프로토콜이 **MPP(Machine Payments Protocol)**입니다. MPP 역시 HTTP `402 Payment Required` 기반의 `Challenge → Credential → Receipt` 흐름을 따르지만, 특정 블록체인에 묶이지 않는 **멀티 레일(Payment-method agnostic)** 설계를 취합니다.

- **카드 · 법정화폐 레일**: Stripe Shared Payment Tokens(SPT)와 Visa 네트워크를 통해 에이전트가 카드 결제 수행
- **스테이블코인 레일**: Tempo 네트워크 기반 초저수수료 정산
- **Bitcoin Lightning 레일**: Lightspark 연동 즉시 결제
- **통합 정산**: 어떤 레일로 결제되든 공급자는 기존 Stripe 대시보드와 정산 계좌로 수익을 모아 관리

### Charge 모드와 Session 모드

에이전트 워크로드는 호출 패턴이 양극단으로 갈립니다. 보고서 한 편을 생성하는 무거운 툴은 호출 1건당 \$0.50~\$2.00 수준으로 단발 결제가 적합하지만, 코드베이스 검색이나 시세 조회처럼 한 작업 안에서 수백 번 호출되는 툴은 매번 온체인·카드 승인을 거치면 지연이 감당되지 않습니다. MPP는 이를 두 가지 모드로 분리합니다.

- **Charge 모드**: 1회 요청 = 1회 결제. 단가가 높고 빈도가 낮은 단발성 툴에 적합합니다.
- **Session 모드**: 에이전트가 세션 시작 시 예산 상한(예: \$50)을 한 번만 사전 승인해 두고, 이후 호출마다 오프체인 서명 바우처를 스트리밍으로 주고받습니다. 호출당 결제 지연이 사실상 0에 가까워 고빈도 에이전트 루프에 맞습니다.

### `mppx` 미들웨어와 Dual-Challenge `402` 패턴

MPP 공식 TypeScript SDK인 `mppx`는 `mppx/server`, `mppx/hono`, `mppx/express`, `mppx/proxy` 형태로 제공됩니다. 아래는 Hono 또는 Fetch API 호환 런타임(Cloudflare Workers 등)에서 Stripe SPT와 Tempo 세션을 함께 구성하는 핵심 구조입니다.

```typescript
// src/mpp-gateway.ts (mppx/server 기반 멀티 레일 게이트웨이 발췌)
import { Mppx, stripe, tempo } from "mppx/server";

const mppx = Mppx.create({
  methods: [
    // 카드 기반 단발 결제 (Stripe Shared Payment Tokens)
    stripe.spt.charge(),
    // 고빈도 초소액 호출용 Tempo 스테이블코인 세션
    tempo({
      recipient: process.env.TEMPO_RECIPIENT_ADDRESS!,
    }),
  ],
  secretKey: process.env.MPP_SECRET_KEY!,
});

// 단발성 고단가 툴: Charge 모드 ($0.05)
export const handleDeepAnalysis = mppx.charge({ amount: "0.05" })(
  async (request: Request) => {
    // 검증 완료 후 MCP 툴 핸들러로 전달
    return forwardToMcpTool(request, "deep_analysis");
  }
);
```

위 코드는 `mppx` 문서에 공개된 서버 핸들러 인터페이스를 요약한 것이며, 실제 Stripe SPT 연동 시에는 Stripe API 키 초기화와 HTTPS 강제(`MPP_REQUIRE_HTTPS=1`) 설정이 동반되어야 합니다.

실무에서 특히 주목할 지점은 **x402 하위 호환성과 Dual-Challenge 패턴**입니다. MPP 클라이언트는 별도 수정 없이 기존 x402 서버를 소비할 수 있고, 반대로 MCP 서버(또는 엣지 게이트웨이)가 하나의 `HTTP 402` 응답 안에 **`x402` 챌린지와 `MPP` 챌린지를 동시에 내려줄 수도 있습니다.** 이렇게 구성하면 스테이블코인 지갑을 가진 에이전트는 x402로, Stripe 카드 토큰을 가진 에이전트는 MPP로 각자 유리한 레일을 선택해 결제합니다.

> 주의: Stripe의 MCP 결제 플로우는 공식 문서상 실험(Experimental) 단계로 표기되어 있으며, 카드 기반 Shared Payment Tokens(SPT)는 미국·캐나다 및 일부 유럽 국가 중심으로 지원됩니다. 한국을 포함한 미지원 지역 결제 비중이 높다면 스테이블코인 레일이나 전통적인 OAuth 2.1 + Stripe 구독 모델을 병행해야 합니다.
{: .prompt-warning }

## 5. OAuth 2.1과 Stripe SaaS 구독·미터링 아키텍처

HTTP `402` 기반 기계 결제가 빠르게 커지고 있지만, 현재 실제 매출의 상당 부분은 여전히 **사람이 Claude Desktop, Cursor, ChatGPT 같은 클라이언트에 원격 MCP 서버를 연결해 쓰는 시나리오**에서 발생합니다. 기업 구매 담당자 입장에서는 "에이전트가 지갑에서 알아서 돈을 빼가는 구조"보다 월 예산 상한이 명확하고 법인카드·세금계산서(인보이스) 처리가 되는 SaaS 구독을 선호합니다.

이 환경에서는 MCP 표준 인증인 **OAuth 2.1**과 **Stripe Subscriptions / Metered Billing**을 결합하는 정통 백엔드 아키텍처가 가장 안정적입니다.

1. **OAuth 2.1 인가 및 테넌트 식별**: MCP 클라이언트가 최초 연결 시 OAuth 2.1 Authorization Code + PKCE 흐름으로 액세스 토큰을 발급받습니다. 게이트웨이는 토큰의 `sub`·`tenant_id` 클레임으로 호출자의 구독 플랜과 잔여 크레딧을 조회합니다.
2. **사전 한도 검사 (Pre-flight Check)**: `tools/call` 진입 시 Redis나 DB에서 해당 테넌트의 월간 호출 한도·잔여 크레딧을 확인합니다. 한도를 초과했으면 툴 핸들러를 실행하기 전에 명확한 업그레이드 안내 에러를 반환합니다.
3. **툴 실행 및 멱등 사용량 기록**: 툴 실행이 정상 완료된 직후에만 `request_id`를 멱등 키로 삼아 Stripe Metered Billing 사용량 이벤트를 비동기 전송합니다. 월 정액(\$19~\$149/월) 기본 포함 호출량 + 초과분 종량제 구조가 대표적입니다.

사람이 승인 흐름에 개입하는 클라이언트 설계와 안전 경계에 대해서는 앞서 정리한 [Human-in-the-Loop(HITL)와 에이전트 안전성 설계](/posts/human-in-the-loop-hitl-and-agent-safety/)의 승인 패턴을 그대로 적용할 수 있습니다.

## 6. 상황별 아키텍처 선택 기준과 도입을 피해야 하는 경우

세 가지 아키텍처는 서로 대체 관계라기보다 **구매자 유형(자율 에이전트 vs 사람/기업)**과 **호출 단가·빈도**에 따라 영역이 갈립니다.

| 비교 항목 | Cloudflare + x402 | Stripe MPP | OAuth 2.1 + Stripe SaaS |
| --- | --- | --- | --- |
| 주요 구매자 | 무계정 자율 에이전트 | 자율 에이전트 (카드·크립토 혼용) | 사람(Claude/Cursor) 및 B2B 기업 |
| 결제 수단 | 스테이블코인 (USDC 등) | 카드(SPT) · 스테이블코인 · Lightning | 신용카드 · 법인 인보이스 |
| 적합한 단가·빈도 | 초소액(\$0.001~) · 중/고빈도 | 단발(Charge) ~ 초고빈도(Session) | 월 정액 또는 중·고단가 종량제 |
| 온보딩 마찰 | 없음 (회원가입·API 키 불필요) | 낮음 (세션 예산 사전 승인) | 있음 (OAuth 로그인 · 플랜 가입) |
| 정산 · 회계 편의성 | 온체인 지갑 직접 수취 (회계 처리 별도) | Stripe 대시보드 통합 정산 | Stripe 대시보드 · 세금계산서 완비 |
| 기존 서버 침습도 | Monetization Gateway 사용 시 매우 낮음 | `mppx/proxy` 사용 시 낮음 | OAuth · 테넌트 매핑 계층 필요 |

### 언제 각 방식을 쓰지 말아야 하는가

- **x402 단독 도입을 피해야 하는 경우**: 주요 고객이 국내외 엔터프라이즈 기업이거나 회계상 세금계산서·법인카드 영수증이 필수인 경우입니다. 온체인 지갑을 보유하지 않은 에이전트나 일반 사용자는 `402` 챌린지를 받아도 결제 자체를 진행할 수 없어 전환율이 급락합니다.
- **Stripe MPP 단독 도입을 피해야 하는 경우**: 한국·아시아 등 Stripe SPT 카드 레일 미지원 지역 트래픽이 대부분이거나, 프로덕션 SLA상 실험 단계(Experimental) 스펙의 하위 호환성 변경을 감내하기 어려운 금융·공공 도메인입니다.
- **OAuth 2.1 구독 모델만 고집하지 말아야 하는 경우**: 에이전트가 웹을 탐색하다가 처음 발견한 데이터·도구 MCP 서버를 단발성으로 1~2회 호출하는 롱테일 트래픽입니다. 매번 사람이 회원가입하고 월 \$29 구독을 결제해야 한다면 에이전트는 해당 MCP 서버를 건너뛰고 무료 대안으로 이탈합니다.

현실적인 하이브리드 전략은 **B2B·인간 사용자용 OAuth 2.1 구독 경로를 기본으로 두되, 무계정 에이전트 트래픽에 대해서는 엣지 게이트웨이에서 Dual-Challenge(`x402` + `MPP`) `402` 응답을 내려주는 이중 진입 구조**입니다.

## 7. 프로덕션 운영 함정과 적용 전 체크리스트

결제 레일을 무엇으로 고르든 유료 MCP 서버를 실제 트래픽에 올릴 때 가장 자주 터지는 장애는 결제 연동 자체보다 **에이전트 특유의 비결정적 재시도와 루프**에서 나옵니다.

> 주의: MCP 서버에서 `tools/list`나 `initialize`까지 일괄 페이월로 막아두면 에이전트 클라이언트가 툴 스키마를 발견하지 못해 아예 결제 플로우로 진입하지 못합니다. 반드시 탐색(Discovery) 엔드포인트는 무료로 개방하고, 툴 설명(description)이나 어노테이션에 단가와 결제 방식을 명시해야 합니다.
{: .prompt-warning }

프로덕션 배포 전에 반드시 점검해야 할 5가지 항목은 다음과 같습니다.

1. **탐색과 실행의 완전한 분리**: `initialize`, `tools/list`, `resources/list`는 무료로 응답하고 `tools/call` 내부에서 유료 툴 이름에 한해서만 `402` 또는 크레딧 차감을 수행하는지 확인합니다.
2. **1결제 = 1실행 멱등성 보장**: 결제 서명 해시 또는 `(tool_name, caller_id, request_id)`를 Redis 등에 일정 TTL로 기록해, 클라이언트 타임아웃 재시도 시 이중 과금과 이중 실행을 모두 차단합니다.
3. **실패 시 미정산·환불 정책**: 업스트림 API 장애나 5xx 에러로 툴 실행이 실패했을 때 x402/MPP 정산을 확정하지 않거나, SaaS 미터링 이벤트를 기록하지 않도록 실행 성공 후 정산(Post-execution settlement) 또는 보상 트랜잭션 경계를 명확히 합니다.
4. **에이전트 폭주 방지 Hard Cap**: 프롬프트 오류나 환각으로 에이전트가 같은 유료 툴을 1분에 수백 번 호출하는 사고를 막기 위해, 세션당·시간당 최대 호출 횟수와 최대 지출 상한을 게이트웨이 레벨에 강제합니다.
5. **민감정보 및 결제 증명 로그 마스킹**: `X-Payment` 헤더, `_meta["x402/payment"]` 서명 원문, OAuth 액세스 토큰, Stripe API 키가 애플리케이션 액세스 로그나 APM 트레이스에 평문으로 남지 않도록 필터링합니다.

### 참고 자료

{% linkpreview "https://developers.cloudflare.com/agents/tools/payments/x402/charge-for-mcp-tools/" %}

{% linkpreview "https://developers.cloudflare.com/agents/tools/payments/" %}

{% linkpreview "https://blog.cloudflare.com/monetization-gateway/" %}

{% linkpreview "https://docs.stripe.com/agentic-commerce/monetize-mcp" %}

{% linkpreview "https://github.com/wevm/mppx" %}
