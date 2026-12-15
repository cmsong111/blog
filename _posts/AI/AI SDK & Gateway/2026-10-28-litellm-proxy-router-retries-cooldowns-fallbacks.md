---
title: "LiteLLM Proxy 라우터 재시도, 쿨다운, 폴백 동작 검증하기"
description: "LiteLLM Proxy v1.112.0에서 num_retries, allowed_fails, cooldown_time, fallbacks의 실행 순서와 x-litellm-* 응답 헤더가 상위 503 로그와 달라지는 지점을 실측으로 정리합니다."
date: 2026-10-28 10:00:00 +0900
tags: [ai, llm, api-gateway, docker, reliability]
alt_url: /en/posts/litellm-proxy-router-retries-cooldowns-fallbacks/
mermaid: true
image:
  path: /assets/images/2026-10-28/litellm-router-cooldown-fallback.webp
  alt: "LiteLLM Proxy v1.112.0 라우터의 같은 그룹 재시도, 15초 쿨다운 격리 및 복귀, 전체 장애 시 백업 그룹 폴백과 응답 헤더 대조 터미널 출력"
redirect_from:
  - /posts/litellm-model-fallback/
---

> 상류 LLM 엔드포인트가 HTTP 503을 반환할 때 LiteLLM Proxy 라우터의 `num_retries`, `allowed_fails`, `cooldown_time`, `fallbacks`는 각기 다른 경계에서 작동합니다. `ghcr.io/berriai/litellm:v1.112.0`과 상태 주입 가능한 로컬 OpenAI 호환 서버로 실측한 결과, `order` 우선순위 사용 여부에 따라 응답 헤더 카운터가 달라졌고 백업 그룹으로 폴백된 최종 응답의 `x-litellm-attempted-retries`는 앞선 503 재시도 4회를 반영하지 않았습니다.

> 이 글의 모든 설정과 수치 결과는 macOS 환경의 Docker Engine `29.9.3`, `ghcr.io/berriai/litellm:v1.112.0`, 그리고 200/503 응답을 동적으로 주입하는 로컬 Python OpenAI 호환 서버에서 비스트리밍 요청으로 직접 실행해 확인했습니다.
{: .prompt-info }

## 재시도, 쿨다운, 폴백의 역할과 선택 기준

주문·결제 알림 요약 API(`order-digest-api`)처럼 고객 안내 문구를 짧은 지연 안에 생성해야 하는 백엔드 서비스에서는 상류 추론 엔드포인트 하나가 503 장애를 내도 요청이 바로 실패하지 않아야 합니다. LiteLLM Proxy는 이 장애 대응을 세 계층으로 나눕니다.

1. **같은 모델 그룹 내 재시도(`num_retries`)**: 동일한 논리 모델명(`primary-chat`) 아래 여러 배포(`primary-a`, `primary-b`)를 묶어 두고, 한 배포가 실패하면 다른 배포로 재시도합니다.
2. **장애 배포 쿨다운(`allowed_fails`, `cooldown_time`)**: 특정 배포가 설정한 횟수 이상 실패하면 지정된 초 동안 라우팅 후보에서 제외해 반복적인 503 지연을 막습니다.
3. **대체 모델 그룹 폴백(`fallbacks`)**: 기본 그룹(`primary-chat`)의 모든 배포가 실패하거나 쿨다운에 걸렸을 때 별도의 백업 그룹(`backup-chat`)으로 요청을 넘깁니다.

```mermaid
flowchart TD
    A["order-digest-api\n(model: primary-chat)"] --> B["LiteLLM Proxy 라우터"]
    B --> C{"primary-chat 배포\n(primary-a / primary-b)"}
    C -->|"503 발생"| D["그룹 내 재시도 &\n실패 배포 쿨다운 격리"]
    D -->|"전체 배포 실패"| E["backup-chat 폴백\n(backup-a)"]
    C -->|"200 성공"| F["응답 + x-litellm-* 헤더"]
    E -->|"200 성공"| F
```

세 기능은 성격이 다르므로 장애 유형에 맞게 조합해야 합니다.

| 설정 항목 | 적용 범위 | 동작 조건 | 기대 효과 | 주로 확인할 신호 |
| :--- | :--- | :--- | :--- | :--- |
| `num_retries` | 같은 모델 그룹 내 배포 | 429·5xx 등 재시도 가능 오류 | 일시적 오류를 클라이언트 노출 없이 복구 | `x-litellm-attempted-retries`, 상위 로그 |
| `allowed_fails` + `cooldown_time` | 개별 배포(`model_info.id`) | 실패 횟수 초과 시 일정 시간 격리 | 죽은 엔드포인트 재호출에 따른 꼬리 지연 제거 | 후속 요청의 `x-litellm-model-id` |
| `fallbacks` | 서로 다른 모델 그룹 | 기본 그룹 전체 실패 또는 쿨다운 | 다른 리전·공급자·경량 모델로 서비스 지속 | `x-litellm-model-group`, `x-litellm-attempted-fallbacks` |

반대로 이 구조를 그대로 쓰면 오히려 장애를 키우는 경우도 있습니다. 애플리케이션 내부의 OpenAI SDK나 Spring AI 클라이언트에서 이미 자체 재시도를 2~3회 켜 둔 상태에서 LiteLLM Proxy의 `num_retries`까지 높게 잡으면 **재시도 증폭**이 발생합니다. 상류가 과부하로 503을 낼 때 클라이언트 3회 × 프록시 2회 × 배포 2개처럼 요청이 곱절로 불어나 복구를 지연시킵니다. 또한 응답 형식이 엄격한 JSON Schema나 특정 공급자 전용 Tool Calling에 의존하는 요청이라면, 스펙이 다른 모델로 자동 폴백했을 때 HTTP 200은 받더라도 애플리케이션 파싱 단계에서 깨질 수 있으므로 폴백 대상 모델의 출력 호환성을 먼저 검증해야 합니다.

## 장애 주입 가능한 로컬 테스트 환경 구성

실제 외부 LLM API는 원하는 시점에 정확히 503을 일으키거나 15초 뒤 복구되는 상황을 재현하기 어렵습니다. 대신 LiteLLM Proxy는 공식 컨테이너(`ghcr.io/berriai/litellm:v1.112.0`)를 그대로 띄우고, 상류 엔드포인트만 상태 코드를 제어할 수 있는 로컬 Python OpenAI 호환 서버로 두면 라우터의 호출 순서와 카운트를 결정적으로 확인할 수 있습니다.

먼저 Docker Compose 파일에서 프록시 컨테이너가 호스트의 로컬 상류 서버(`:18102`)에 접근할 수 있도록 `host.docker.internal`을 연결합니다.

```yaml
# compose.yaml
services:
  litellm:
    image: ghcr.io/berriai/litellm:v1.112.0
    ports:
      - "14002:4000"
    environment:
      LITELLM_MASTER_KEY: ${LITELLM_MASTER_KEY}
    volumes:
      - ./config.yaml:/app/config.yaml:ro
    command: ["--config", "/app/config.yaml", "--port", "4000"]
    extra_hosts:
      - "host.docker.internal:host-gateway"
```

라우터 설정은 `primary-chat` 그룹에 `primary-a`, `primary-b` 두 배포를 등록하고, `backup-chat` 그룹에 `backup-a`를 등록합니다. 이때 각 배포에 `model_info.id`를 명시해 두면 응답 헤더 `x-litellm-model-id`에서 어느 배포가 응답했는지 바로 식별할 수 있습니다.

```yaml
# config.yaml (우선순위 기반 쿨다운·폴백 검증 구성)
model_list:
  - model_name: primary-chat
    litellm_params:
      model: openai/primary-a
      api_base: http://host.docker.internal:18102/primary-a/v1
      api_key: dummy-upstream-key
      order: 1
    model_info:
      id: primary-a

  - model_name: primary-chat
    litellm_params:
      model: openai/primary-b
      api_base: http://host.docker.internal:18102/primary-b/v1
      api_key: dummy-upstream-key
      order: 2
    model_info:
      id: primary-b

  - model_name: backup-chat
    litellm_params:
      model: openai/backup-a
      api_base: http://host.docker.internal:18102/backup-a/v1
      api_key: dummy-upstream-key
    model_info:
      id: backup-a

router_settings:
  routing_strategy: simple-shuffle
  enable_pre_call_checks: true
  num_retries: 1
  allowed_fails: 1
  cooldown_time: 15
  fallbacks:
    - primary-chat:
        - backup-chat

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
```

위 구성에서 `order: 1`, `order: 2`와 `enable_pre_call_checks: true`를 빼면 두 배포가 동등한 우선순위로 동작하는 순수 `simple-shuffle` 구성이 됩니다. 아래 실험에서는 두 구성의 차이를 직접 비교합니다.

로컬 상류 서버(`upstream.py`)는 Python 표준 라이브러리 `ThreadingHTTPServer`만으로 작성했습니다. `/_admin/state`로 배포별 HTTP 상태 코드(`200` 또는 `503`)를 바꾸고, `/_admin/reset`으로 누적 카운트와 이벤트 타임스탬프를 초기화합니다.

```python
# upstream.py (핵심 핸들러 발췌, :18102 실행)
STATUS_MAP = {"primary-a": 200, "primary-b": 200, "backup-a": 200}
COUNTS = {"primary-a": 0, "primary-b": 0, "backup-a": 0}
EVENTS = []

# POST /<target>/v1/chat/completions 처리 핵심
for target in ("primary-a", "primary-b", "backup-a"):
    if self.path.startswith(f"/{target}/v1/chat/completions"):
        with LOCK:
            code = STATUS_MAP[target]
            COUNTS[target] += 1
            EVENTS.append({"ts": round(time.time(), 3), "target": target, "status": code})
        if code != 200:
            self._send_json(code, {"error": {"message": f"Injected {code} from {target}", "code": str(code)}})
            return
        self._send_json(200, {
            "id": f"chatcmpl-{target}-{COUNTS[target]}",
            "object": "chat.completion",
            "model": target,
            "choices": [{"index": 0, "message": {"role": "assistant", "content": f"[{target}] 주문 #88412 배송이 지연되어 내일 오전 중 도착 예정입니다."}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 32, "completion_tokens": 24, "total_tokens": 56},
        })
        return
```

이 서버를 백그라운드에서 실행한 뒤 `docker compose up -d`로 프록시를 띄우고, `POST http://127.0.0.1:14002/v1/chat/completions`에 `model: "primary-chat"` 요청을 보내면서 응답 헤더와 `/_admin/state`의 실제 수신 이벤트를 대조했습니다.

## 같은 그룹 내 재시도와 order 우선순위 차이

먼저 `primary-a`만 503을 반환하고 `primary-b`와 `backup-a`는 200을 반환하도록 주입했습니다. 같은 `primary-chat` 그룹 안에서도 `order`를 지정하지 않은 동등 배포(`simple-shuffle`)와 `order: 1`/`order: 2` 우선순위 라우팅은 실제 호출 횟수와 응답 헤더가 다르게 찍혔습니다.

| 구성 방식 | 실제 상위 호출 순서 | `x-litellm-model-group` | `x-litellm-model-id` | `x-litellm-attempted-retries` | `x-litellm-attempted-fallbacks` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 동등 배포 (`order` 미지정) | `primary-a`(503) → `primary-b`(200) | `primary-chat` | `primary-b` | `1` | `0` |
| 우선순위 (`order: 1`/`2`, `enable_pre_call_checks: true`) | `primary-a`(503) → `primary-a`(503) → `primary-b`(200) | `primary-chat` | `primary-b` | `0` | `1` |

동등 배포 구성에서는 첫 호출이 `primary-a`에서 503을 만나자 곧바로 같은 그룹의 `primary-b`로 1회 재시도해 HTTP 200을 받았습니다. `backup-a` 호출은 0건이었고, 헤더에도 `x-litellm-attempted-retries: 1`, `x-litellm-attempted-fallbacks: 0`이 그대로 기록됐습니다.

반면 `order: 1`/`2`를 지정하면 라우터가 1순위 배포인 `primary-a`에서 `num_retries: 1`을 먼저 소진(초기 1회 + 재시도 1회 = 총 2회 503)한 뒤 2순위 배포인 `primary-b`로 넘어갑니다. 이때 여전히 `primary-chat` 그룹 내부 전환이고 `backup-a`는 한 번도 호출되지 않았지만, 응답 헤더는 `x-litellm-attempted-fallbacks: 1`, `x-litellm-attempted-retries: 0`으로 기록됩니다. `order` 기반 우선순위 전환을 내부적으로 폴백 카운터에 반영하기 때문입니다. 따라서 모니터링 대시보드에서 `x-litellm-attempted-fallbacks > 0`만으로 백업 그룹(`backup-chat`) 전환 여부를 판단하면 오탐이 생길 수 있으며, 반드시 `x-litellm-model-group` 헤더를 함께 확인해야 합니다.

## allowed_fails와 cooldown_time 기반 배포 격리와 복귀

단일 요청이 재시도로 살아났더라도, 1순위 배포(`primary-a`)가 계속 503을 내는 상태라면 매 요청마다 장애 배포를 먼저 두드리고 실패하는 불필요한 지연이 쌓입니다. `allowed_fails: 1`과 `cooldown_time: 15`를 켠 상태에서 `primary-a`가 실패한 직후 15초 창 안에 추가 요청 3건을 연속으로 보내 확인했습니다.

```bash
# 쿨다운 진입 직후 15초 내 3건 연속 요청
for i in 1 2 3; do
  curl -sS -D - -o /dev/null http://127.0.0.1:14002/v1/chat/completions \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
    -H "Content-Type: application/json" \
    -d '{"model":"primary-chat","messages":[{"role":"user","content":"주문 #88412 배송 지연 알림을 요약하세요."}]}' \
    | grep -iE "^HTTP/|x-litellm-(model-id|attempted-)"
done
```

관찰 결과는 다음과 같았습니다.

- **쿨다운 창 내 3건(`+0.25s`, `+0.26s`, `+0.27s`)**: 3건 모두 `HTTP 200`, `x-litellm-model-id: primary-b`, `x-litellm-attempted-retries: 0`, `x-litellm-attempted-fallbacks: 0`으로 직행했습니다. 같은 구간의 상위 서버 카운트는 `primary-a: 0, primary-b: 3, backup-a: 0`으로 `primary-a`에 요청이 전혀 가지 않았습니다.
- **쿨다운 만료 후 복귀(`+17.04s`)**: 15초가 지난 시점에 `primary-a` 상태를 `200`으로 복구하고 다시 요청하자 곧바로 `x-litellm-model-id: primary-a`, 상위 카운트 `primary-a: 1, primary-b: 0`으로 1순위 배포에 트래픽이 복귀했습니다.

즉 쿨다운은 수동 개입 없이 장애 배포를 일시 격리하고, 만료 시점에 자동으로 원래 우선순위 트래픽을 되돌려 놓는 회로 차단기 역할을 합니다.

## 기본 그룹 전체 장애 시 폴백과 응답 헤더의 한계

마지막으로 `primary-a`와 `primary-b` 모두 503을 반환하고 `backup-a`만 200을 반환하도록 설정한 뒤 `primary-chat`을 호출했습니다. 클라이언트는 `HTTP 200`과 함께 `backup-a`가 생성한 응답을 정상 수신했지만, 응답 헤더와 실제 상위 서버 로그 사이에 중요한 차이가 나타났습니다.

```text
# 프록시가 클라이언트에 반환한 최종 응답 헤더
HTTP/1.1 200 OK
x-litellm-model-group: backup-chat
x-litellm-model-id: backup-a
x-litellm-attempted-fallbacks: 1
x-litellm-attempted-retries: 0

# 같은 요청 동안 로컬 상류 서버가 실제 수신한 이벤트
1) primary-a -> 503 (seq 1)
2) primary-a -> 503 (seq 2)
3) primary-b -> 503 (seq 1)
4) primary-b -> 503 (seq 2)
5) backup-a  -> 200 (seq 1)
```

프록시 응답 헤더에는 `x-litellm-attempted-retries: 0`이 찍혔지만, 실제 상류 서버는 `primary-a` 2회와 `primary-b` 2회를 합쳐 **총 4회의 503 요청**을 받았습니다. `x-litellm-attempted-retries`는 전체 요청 생애주기의 누적 재시도 횟수가 아니라 **최종 성공한 배포(`backup-a`)에서 발생한 재시도 횟수**만 보여 주기 때문입니다.

![LiteLLM Proxy v1.112.0 라우터의 같은 그룹 재시도, 15초 쿨다운 격리 및 복귀, 전체 장애 시 백업 그룹 폴백과 응답 헤더 대조 터미널 출력](/assets/images/2026-10-28/litellm-router-cooldown-fallback.webp)
_그림 1. LiteLLM Proxy v1.112.0과 로컬 상태 주입 상류 서버에서 확인한 그룹 내 재시도, 15초 쿨다운 격리·복귀, 전체 장애 폴백 시 응답 헤더와 상위 503 4회 불일치 실행 결과._

이 차이를 모른 채 `x-litellm-attempted-retries`만 수집해 상류 장애율을 집계하면, 백업 그룹이 첫 시도에 성공한 모든 장애 요청이 "재시도 0회"로 묻혀 버립니다. 장애 빈도와 상류 부하를 정확히 보려면 응답 헤더(`x-litellm-model-group`, `x-litellm-attempted-fallbacks`)와 프록시·상류 서버의 오류 로그를 함께 교차 확인해야 합니다.

## 운영 시 주의사항과 점검 체크리스트

로컬 단일 컨테이너에서 검증한 동작을 프로덕션으로 옮길 때는 다음 네 가지를 먼저 점검해야 합니다.

> **주의: 단일 레플리카 인메모리 쿨다운 한계**
> Redis를 연결하지 않은 단일 프록시 구성에서 쿨다운 상태는 프로세스 메모리에만 유지됩니다. 프록시 컨테이너를 2개 이상으로 수평 확장할 때 Redis 기반 공유 상태를 붙이지 않으면, A 인스턴스가 격리한 장애 배포를 B 인스턴스가 계속 호출할 수 있습니다.
{: .prompt-warning }

- **클라이언트 SDK 재시도 중복 차단**: LiteLLM Proxy에 `num_retries`와 `fallbacks`를 맡긴다면 호출 측 애플리케이션(OpenAI SDK, HTTP 클라이언트)의 자동 재시도는 `0` 또는 최소값으로 낮춰 재시도 증폭을 막습니다.
- **그룹 전환 여부는 `x-litellm-model-group`으로 판별**: `order` 우선순위 라우팅을 쓰면 같은 그룹 내 전환도 `x-litellm-attempted-fallbacks: 1`로 잡히므로, 실제 백업 그룹 전환 알림은 `x-litellm-model-group` 값 변화와 함께 조건을 겁니다.
- **상류 5xx 집계는 헤더가 아닌 로그 기준**: 폴백 성공 응답의 `x-litellm-attempted-retries`는 최종 배포 기준 `0`이 될 수 있으므로, 상류 오류율과 재시도 부하는 프록시 액세스 로그나 메트릭 콜백으로 별도 계측합니다.
- **폴백 모델의 계약 호환성 검증**: `backup-chat`에 다른 모델 계열을 둘 때는 JSON Schema, Tool Calling, 최대 컨텍스트 길이, 한국어 요약 품질이 `order-digest-api` 요구사항을 만족하는지 사전에 회귀 테스트를 돌려 둡니다.

## 참고 자료

{% linkpreview "https://docs.litellm.ai/docs/proxy/reliability" %}

{% linkpreview "https://docs.litellm.ai/docs/routing" %}

{% linkpreview "https://docs.litellm.ai/docs/proxy/response_headers" %}
