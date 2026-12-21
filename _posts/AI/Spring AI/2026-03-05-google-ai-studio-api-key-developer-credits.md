---
title: "Google AI Studio API 키 발급과 무료 Gemini API·월 $10 크레딧 사용법"
description: "Google AI Studio에서 결제 없이 무료 Gemini API 키를 발급받아 호출하는 방법과 Google AI Pro 월 $10 Cloud 크레딧 신청, Prepay 선불 잔액·429/402 오류 확인 기준을 정리합니다."
date: 2026-03-05 12:00:00 +0900
tags: [gemini, ai, configuration, rest-api]
alt_url: /en/posts/google-ai-studio-api-key-developer-credits/
---

> 결제 카드를 등록하지 않고도 Google AI Studio에서 무료 Gemini API 키를 발급받아 코드에서 바로 호출할 수 있습니다. Google AI Pro 구독자라면 AI Studio 안에서 월 $10 Cloud 크레딧을 신청해 결제가 연결된 프로젝트의 적격 Gemini API 비용에 적용할 수 있습니다.

> 2026년 12월 5일 기준입니다. Google은 11월 13일부터 AI Studio에서 개발자 크레딧 신청과 Cloud Billing 연결을 한 화면에서 지원한다고 안내했습니다. [Google의 기능 발표](https://blog.google/innovation-and-ai/technology/developers-tools/google-cloud-credits-gdp-ai-studio/)
{: .prompt-info }

## 무료로 시작하는 방법

| 하려는 일 | 시작할 곳 | 확인할 조건 |
| :--- | :--- | :--- |
| 브라우저에서 프롬프트 실험 | Google AI Studio의 Chat에서 모델을 골라 실행 | 유료 기능에 유료 프로젝트 키를 연결하면 해당 사용량에 요금이 붙습니다. |
| 코드에서 Gemini 호출 | Free Tier 프로젝트의 API 키와 무료 등급 지원 모델 | 모델별 요청·토큰 한도 안에서 실습합니다. 일부 프로젝트에는 인증이 필요합니다. |
| 이미 구독 중인 Google AI Pro 혜택 사용 | AI Studio에서 월 $10 Cloud 크레딧 신청 | 크레딧을 받은 결제 계정에 프로젝트를 연결합니다. Prepay 계정은 선불 잔액이 필요합니다. |

저라면 브라우저에서 답변만 확인할 때는 Chat에서 시작하고, 앱에 연동할 때 Free Tier 키로 첫 요청을 보냅니다. API 무료 등급에서는 지원 모델을 프로젝트별 한도 안에서 호출할 수 있습니다. 분당 요청 수(RPM), 분당 입력 토큰 수(TPM), 일일 요청 수(RPD)는 모델에 따라 달라집니다. 같은 프로젝트의 키를 추가해도 한도를 공유합니다. [AI Studio 결제 FAQ](https://aistudio.google.com/docs/billing#is-AI-Studio-free) · [Gemini API 사용량 한도](https://aistudio.google.com/docs/rate-limits)

**Free Tier를 쓰지 말아야 하는 경우**: 고객 개인정보, 사내 기밀 문서, 비공개 소스 코드를 다루는 서비스나 일정 수준 이상의 동시 요청을 보장해야 하는 프로덕션 트래픽에는 Free Tier 키를 쓰지 않는 편이 안전합니다. 무료 등급은 제품 개선을 위한 데이터 활용 약관이 적용되며(EEA·스위스·영국 등 지역 예외 제외), 프로젝트 단위 RPM/RPD 한도에 걸리면 즉시 `429 RESOURCE_EXHAUSTED`로 차단됩니다.

## Free Tier API 키로 첫 요청 보내기

1. AI Studio의 **프로젝트**에서 실습할 프로젝트가 `Free Tier`인지 확인합니다. 새 사용자라면 약관 동의 후 생성된 기본 프로젝트를 사용할 수 있습니다.
2. **API 키**에서 해당 프로젝트의 키를 선택하거나 새로 만듭니다. 현재 AI Studio의 새 키는 Generative Language API로 기본 제한된 인증 키입니다.
3. 프로젝트에 **Verification needed**가 표시되면 프로젝트 페이지의 기기 인증을 먼저 완료합니다. 인증은 프로젝트 단위로 적용됩니다. [AI Studio API 키](https://aistudio.google.com/api-keys) · [키 관리 문서](https://aistudio.google.com/docs/api-key) · [프로젝트 인증 안내](https://aistudio.google.com/docs/verification)

이 예제는 `gemini-3.5-flash-lite`에 텍스트만 보냅니다. 가격표의 **Standard → Free Tier**에서 입력과 출력 모두 무료로 표시됩니다. 모델을 바꾸거나 검색 그라운딩을 켤 때는 해당 항목의 지원 범위를 확인합니다. 무료 서비스의 입력과 응답은 제품 개선에 사용될 수 있으므로 실습에는 공개 문장이나 더미 데이터를 씁니다. 데이터 처리에는 지역별 약관 예외가 있습니다. [Flash-Lite 가격표](https://aistudio.google.com/docs/pricing#gemini-3.5-flash-lite) · [무료 서비스 약관](https://aistudio.google.com/docs/terms#data-use-unpaid)

Bash 또는 Zsh에서 첫 줄을 실행한 뒤 키를 붙여넣고 Enter를 누릅니다. 입력값은 화면에 표시되지 않습니다. 둘째 줄로 환경 변수를 등록합니다. 키는 Git 저장소나 브라우저에서 실행되는 JavaScript에 넣지 않습니다.

```bash
read -rs GEMINI_API_KEY
export GEMINI_API_KEY
```

`curl` 7.76.0 이상에서 다음 명령을 실행합니다. `x-goog-api-key` 헤더로 인증하고 응답 JSON을 터미널에 출력합니다. [Gemini API 빠른 시작](https://aistudio.google.com/docs/quickstart)

```bash
curl --fail-with-body -sS \
  -H "x-goog-api-key: ${GEMINI_API_KEY:?Set GEMINI_API_KEY first}" \
  -H 'Content-Type: application/json' \
  --data '{"contents":[{"parts":[{"text":"Reply with OK."}]}]}' \
  'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent'
```

성공 응답에서 `candidates[].content.parts[].text`는 모델 답변이고, `usageMetadata.totalTokenCount`는 해당 요청에 기록된 토큰 수입니다. 로컬 모의 서버에서 `curl`은 HTTP 200에 응답 본문을 출력하고 `0`으로 종료했습니다. HTTP 429에서는 오류 JSON을 남기고 `22`로 종료했습니다. 실제 프로젝트의 한도는 AI Studio의 **비율 제한**에서 확인합니다. [응답 필드](https://aistudio.google.com/api-reference/generate-content) · [비율 제한 화면](https://aistudio.google.com/rate-limit)

## AI Studio에서 월 $10 크레딧 신청하기

Google AI Pro는 구독자 본인에게 Google Developer Program을 통해 월 **US$10** 상당의 Cloud 크레딧을 제공합니다. 이 개발자 혜택은 가족 그룹과 공유할 수 없습니다. 개발자 혜택을 처음 활성화한 날을 기준으로 매월 지급되며, 각 지급분은 발급일로부터 12개월간 유효합니다. 원화로 적용되는 금액은 적용 시점의 환율에 따라 달라집니다. [Google AI Pro 혜택](https://support.google.com/googleone/answer/14534406) · [개발자 프로그램 크레딧 FAQ](https://developers.google.com/profile/help/benefits#google-cloud-credits)

1. **Google AI Pro를 구독 중인 계정**으로 AI Studio에 로그인합니다.
2. 왼쪽 메뉴의 크레딧 표시를 엽니다. 미수령 크레딧이 있다면 **Claim Google Cloud Credits** 창에서 **Redeem and Continue**를 선택합니다.
3. 화면 안내에 따라 Google Developer Program 프로필을 연결하거나 만들고, 크레딧을 받을 **Cloud Billing 계정**을 선택합니다. AI Studio에서 결제 계정을 설정하고 이후 지급분의 자동 적용까지 설정할 수 있습니다. [AI Studio 크레딧 신청 가이드](https://aistudio.google.com/learn/claim-google-ai-plan-credits-in-ai-studio)
4. API를 사용할 프로젝트가 무료 등급이라면 **프로젝트 → 결제 등급(Billing Tier) → 결제 설정(Set up billing)**에서 크레딧을 받은 결제 계정을 선택합니다. 프로젝트의 연결 상태를 확인한 뒤, **사용량 및 결제 → 결제** 상단의 **사용 가능한 GCP 크레딧 잔액**에서 적용된 크레딧을 확인합니다. [프로젝트 결제 연결](https://aistudio.google.com/docs/billing#setup-billing) · [AI Studio 결제 화면](https://aistudio.google.com/billing)

신청할 크레딧이 있는 계정이라면 Google 공식 안내의 **Claim your credits → Open AI Studio** 버튼으로도 신청 화면을 열 수 있습니다. 로그인 상태에 따라 AI Studio 왼쪽 메뉴에 신청 카드 또는 현재 잔액이 표시됩니다. [공식 크레딧 신청 안내](https://aistudio.google.com/learn/claim-google-ai-plan-credits-in-ai-studio)

![공식 신청 안내의 Claim your credits 카드와 강조 표시된 Open AI Studio 버튼](/assets/images/2026-12-05/ai-studio-credit-claim-guide.webp)
_그림 1. Google 공식 신청 안내에서 **Open AI Studio**를 선택하면 크레딧 신청 화면으로 이동합니다._

![Google AI Studio의 결제 메뉴와 사용 가능한 GCP 크레딧 잔액 표시](/assets/images/2026-12-05/ai-studio-gcp-credit-balance-ko.webp)
_그림 2. 실제 AI Studio에서 왼쪽 **결제** 메뉴를 열고 상단의 **사용 가능한 GCP 크레딧 잔액**을 선택하면 크레딧 상세 내역을 볼 수 있습니다. 계정과 실제 금액은 가렸습니다._

신청 항목이 보이지 않으면 로그인한 계정과 구독 계정이 같은지 확인하고, Google Developer Program의 **My Benefits**에서 크레딧 상태를 확인합니다. 여기서 결제 계정을 고를 때 **Always use this billing account**를 선택하면 이후 지급분도 같은 계정에 자동 적용됩니다. 이미 적용된 크레딧은 다른 결제 계정으로 옮길 수 없으므로 프로젝트의 결제 계정을 먼저 대조합니다. [My Benefits](https://me.developers.google.com/benefits) · [크레딧 적용 및 자동 수령 안내](https://developers.google.com/profile/help/benefits#google-cloud-credits)

## 선불 잔액과 실제 비용 확인하기

**Prepay(선불)** 계정에서 크레딧을 API 비용에 쓰려면 최소 **US$5 또는 현지 통화 상당액**을 먼저 충전합니다. 내 계정의 최소 금액은 AI Studio 구매 화면에서 확인합니다. 선불 잔액이 0보다 클 때 적격 Cloud 크레딧이 선불 잔액보다 먼저 차감됩니다. 선불 잔액이 0이면 월간 크레딧이 남아 있어도 적용이 멈추며, 연결된 API 키에서 `402 Payment Required`가 발생할 수 있습니다. 결제 화면에서 프로모션 크레딧, 선불 잔액, 자동 충전 설정을 각각 확인합니다. [선불 충전](https://aistudio.google.com/docs/billing#purchase-prepay) · [Prepay 차감 순서](https://aistudio.google.com/docs/billing#cloud-credits-prepay)

> **₩16,000을 충전하는 경우** 그 금액은 직접 구매한 선불 잔액에 들어갑니다. 월 $10 프로모션 크레딧은 별도로 표시됩니다. 실제 최소 충전액은 **결제 → 크레딧 구매하기**에서 지역과 등급에 맞춰 안내됩니다. 다음 월간 크레딧이 들어올 때 선불 잔액이 0보다 크면, 그 크레딧으로 적격 API 비용을 결제할 수 있습니다. [계정별 최소 충전액](https://aistudio.google.com/docs/billing#purchase-prepay)
{: .prompt-info }

`serviceTier: standard`는 요청 처리 방식입니다. 무료·유료 가격표가 모두 Standard 항목을 사용하므로 청구 등급이나 크레딧 차감 여부는 결제 화면에서 확인합니다. 월 $10은 적격 비용에 적용하는 크레딧입니다. 설정이 제공되는 프로젝트에서는 실험 기능인 지출 한도를 별도로 설정할 수 있습니다. 한도 반영이 지연되는 동안 사용한 금액은 청구될 수 있습니다. 일반 Google Cloud 신규 가입용 Welcome 크레딧은 현재 Gemini API 비용에 적용되지 않습니다. [결제 FAQ](https://aistudio.google.com/docs/billing#cloud-credits) · [프로젝트 지출 한도](https://aistudio.google.com/docs/billing#project-spend-caps)

## 요청이 막혔을 때 확인할 항목

| 상태 | 먼저 볼 곳 |
| :--- | :--- |
| `403`과 `FREE_TIER_VERIFICATION_REQUIRED` | **프로젝트**에서 기기 인증을 완료합니다. |
| `429 RESOURCE_EXHAUSTED` | **비율 제한**에서 요청에 사용한 프로젝트와 모델의 한도를 확인합니다. |
| `402 Payment Required` | 선불 프로젝트라면 **결제**에서 연결된 계정과 선불 잔액을 확인합니다. |
| API는 응답하지만 비용이 보이지 않음 | **사용량**에서 호출을 확인하고, **결제** 또는 **지출**에서 비용을 확인합니다. Cloud Billing의 비용 반영에는 24시간 이상 걸릴 수 있습니다. |

대시보드에서 보고 있는 프로젝트와 API 키가 발급된 프로젝트가 같은지 먼저 확인합니다. Spring 백엔드에 연결할 때는 키를 환경 변수로 전달하는 방식을 이어서 적용할 수 있습니다. [Gemini API 오류 문서](https://aistudio.google.com/docs/api-errors) · [청구 반영 지연](https://aistudio.google.com/docs/billing#delayed-billing) · [Spring AI에서 Google GenAI ChatClient 사용하기](/posts/spring-ai-google-genai-chat-client/)

## 자주 묻는 질문 (FAQ)

### API 키를 여러 개 발급하면 무료 한도가 늘어나나요?

아니요. 분당 요청 수(RPM), 분당 토큰 수(TPM), 일일 요청 수(RPD)는 **모델과 프로젝트 단위**로 적용됩니다. 같은 프로젝트 안에서 API 키를 추가로 발급해도 한도를 공유합니다. 일일 요청 수(RPD)는 미국 태평양 시간(PT) 자정에 초기화됩니다. [Gemini API 사용량 한도](https://aistudio.google.com/docs/rate-limits)

### Google Cloud 신규 가입 $300 Welcome 크레딧으로 Gemini API를 결제할 수 있나요?

아니요. 일반 Google Cloud 신규 가입 시 제공되는 Welcome 무료 평가판 크레딧은 Gemini API 과금 결제에 적용되지 않습니다. Google AI Pro 구독자에게 Google Developer Program을 통해 지급되는 월 $10 Cloud 크레딧과는 별개 혜택이며, 가족 그룹 구성원과는 공유할 수 없습니다. [결제 FAQ](https://aistudio.google.com/docs/billing#cloud-credits)

### 무료 API 키로 보낸 프롬프트는 모델 학습에 사용되나요?

무료 서비스(Free Tier) 약관에서는 입력과 응답이 제품 개선에 활용될 수 있으므로 실습 시 개인정보나 사내 기밀 대신 공개 문장이나 더미 데이터를 사용합니다(EEA·스위스·영국 거주자는 지역 약관 예외가 적용됩니다). 유료 등급(Paid Tier)에서는 입력과 응답을 제품 개선에 사용하지 않으며, 정책 위반 탐지 등을 위해 제한적으로 로깅합니다. [무료 약관](https://aistudio.google.com/docs/terms#data-use-unpaid) · [유료 약관](https://aistudio.google.com/docs/terms#data-use-paid)

### 응답에 `serviceTier: standard`가 나오면 유료로 과금된 것인가요?

아닙니다. `serviceTier: standard`는 기본 요청 처리 방식을 뜻하며 무료 등급과 유료 등급 가격표가 모두 Standard 항목을 사용합니다. 실제 유료 청구 여부나 크레딧 차감은 응답 필드가 아니라 AI Studio의 **결제** 화면 또는 Cloud Billing Reports에서 확인해야 합니다.

## API 키 운영 주의사항 및 체크리스트

로컬 테스트를 마치고 백엔드 서버나 CI 환경에 Gemini API 키를 연결할 때는 다음 운영 함정을 먼저 막아 두어야 합니다.

> API 키를 브라우저 프런트엔드 코드, 모바일 앱 바이너리, 또는 Git 저장소 커밋 이력에 포함하면 유출 즉시 타인이 해당 키로 호출을 발생시킬 수 있습니다. 특히 결제가 연결된 프로젝트 키가 노출되면 무료 크레딧이 순식간에 소진되거나 선불 잔액·결제 수단으로 과금이 이어지므로, 키는 반드시 백엔드 환경 변수나 시크릿 매니저로만 주입하고 의심 시 AI Studio에서 즉시 폐기·재발급합니다.
{: .prompt-warning }

- **개발·운영 프로젝트 분리**: 로컬 실습용 `Free Tier` 프로젝트와 실제 서비스용 유료 프로젝트는 처음부터 분리해 둡니다. 같은 프로젝트에 결제를 연결하는 순간 그 프로젝트의 기존 키들도 유료 등급으로 전환됩니다.
- **크레딧 적용 계정 사전 확인**: Google AI Pro 월간 크레딧은 한 번 Cloud Billing 계정에 적용하면 다른 계정으로 이전할 수 없습니다. 수령 전 프로젝트가 연결된 결제 계정 ID가 일치하는지 대조합니다.
- **Prepay 잔액 0원 방어**: 선불 계정은 잔액이 0원이 되면 월간 프로모션 크레딧이 남아 있어도 `402 Payment Required`가 발생할 수 있으므로 최소 선불 잔액 유지 여부를 주기적으로 점검합니다.

### 도입 전 체크리스트

- [ ] API 키를 환경 변수(`GEMINI_API_KEY` 또는 `SPRING_AI_GOOGLE_GENAI_API_KEY`)로 주입하고 `.env`·설정 파일이 `.gitignore`에 포함되어 있는가?
- [ ] 실습용 Free Tier 요청에 개인정보나 사내 기밀 데이터가 포함되지 않도록 더미 입력만 사용하고 있는가?
- [ ] AI Studio의 **프로젝트**와 **결제** 화면에서 사용 중인 키가 의도한 프로젝트·결제 계정에 연결되어 있는지 확인했는가?
- [ ] Prepay 계정을 쓰는 경우 선불 잔액이 0보다 크고, 필요 시 프로젝트 지출 한도와 알림을 설정했는가?

공식 문서 참고:

{% linkpreview "https://aistudio.google.com/docs/billing" %}

{% linkpreview "https://aistudio.google.com/docs/rate-limits" %}
