---
title: "Claude Code·Codex·Antigravity의 컨텍스트 엔지니어링과 에이전트 메모리 아키텍처"
description: "Claude Code, Codex, Antigravity의 Context Rot 대응, Compaction, KV Cache 프리픽스 안정성, Lazy MCP, CoALA 4계층 메모리 설계를 공식 문서와 시뮬레이션으로 분석합니다."
date: 2026-12-25 12:00:00 +0900
tags: [ai-agent, llm, caching, mcp, architecture]
alt_url: /en/posts/context-engineering-agent-memory-coding-agents/
mermaid: true
chart: true
---

> 200K~1M 토큰 컨텍스트 윈도우를 지원하는 코딩 에이전트도 세션이 길어지면 초반 규칙을 놓치고 비용이 급증합니다. Claude Code, OpenAI Codex, Google Antigravity가 이 문제를 다루는 다섯 가지 축(Context Rot 대응, Compaction, Prompt Caching, Progressive Disclosure, 4계층 메모리)을 공식 문서와 10턴 KV 캐시 시뮬레이션으로 정리합니다.

> 본 글의 에이전트 기능·API 캐싱 사양은 **2026-12-20 기준 공식 문서와 엔지니어링 블로그**를 근거로 작성했습니다. 각 제품의 서버 내부 컴팩션 프롬프트 전문, 정확한 기본 임계치 계산식, 내부 라우팅 구현처럼 공개되지 않은 영역은 추측하지 않고 확인 범위와 해석을 구분해 표기합니다.
{: .prompt-info }

---

## 1. 1M 토큰 윈도우에서도 에이전트가 길을 잃는 이유와 Attention 예산

대규모 리팩토링 세션을 30분 이상 이어가다 보면 흔히 겪는 현상이 있습니다. 컨텍스트 윈도우 사용량은 아직 절반도 차지 않았는데, 에이전트가 세션 초반에 합의한 테스트 규칙을 건너뛰거나 방금 수정한 파일을 다시 읽으며 같은 오류를 반복하는 상황입니다. "컨텍스트가 200K~1M 토큰이니 모든 파일과 로그를 다 넣어두면 되지 않을까"라는 직관은 실무에서 빠르게 무너집니다.

Anthropic 엔지니어링 팀은 이 전환점을 **프롬프트 엔지니어링(Prompt Engineering)**에서 **컨텍스트 엔지니어링(Context Engineering)**으로의 이동으로 정의합니다. 핵심은 LLM의 컨텍스트 윈도우를 무제한 RAM이 아니라 **수확 체감(diminishing marginal returns)이 발생하는 유한한 Attention 예산(Attention Budget)**으로 취급하는 데 있습니다. 트랜스포머의 자기 주의(Self-Attention) 구조에서는 시퀀스 길이가 늘어날수록 모든 토큰 쌍의 관계가 경쟁하므로, 불필요한 로그와 오래된 도구 출력이 쌓일수록 정말 중요한 제약 조건에 배분되는 주의력이 희석됩니다. 그래서 컨텍스트 엔지니어링의 목표는 정보를 많이 넣는 것이 아니라, 현재 단계의 목표 달성에 필요한 **최소 집합의 고신호(high-signal) 토큰**만 유지하는 것입니다.

이 현상은 감각적 체감에 그치지 않습니다. Chroma Research가 18개 프론티어 모델을 대상으로 발표한 **Context Rot** 연구는 기존 Needle-in-a-Haystack(NIAH) 벤치마크의 착시를 짚었습니다. 기존 NIAH는 문맥 속에서 특정 문장을 그대로 찾아내는 **단순 어휘 매칭(lexical matching)** 위주라 긴 입력에서도 높은 점수가 나오기 쉽습니다. 반면 질문과 정답 사이의 어휘 유사도를 낮춰 **의미적 추론**을 요구하거나, 정답과 비슷하지만 미세하게 다른 **방해 요소(distractor)**를 섞고, 장기 대화 평가(LongMemEval)를 수행하면 입력 길이가 길어질수록 모델 성능이 **비균일하게 저하**됩니다.

중요한 점은 이 저하가 특정 토큰 수(예: 정확히 100K)에서 계단식으로 뚝 떨어지는 단일 임계치가 아니라, 모델과 과제의 난이도, 방해 요소의 밀도에 따라 200K~1M 상한에 도달하기 한참 전부터 서서히 나타난다는 사실입니다. 코딩 에이전트 세션은 실패한 빌드 로그, 비슷한 이름의 테스트 파일, 이전 시도의 diff가 계속 누적되므로 distractor 밀도가 특히 높습니다. 결국 긴 세션을 버티려면 컨텍스트 윈도우 크기 자체보다 **불필요한 토큰을 덜어내고(Compaction), 바뀌지 않는 앞부분을 재사용하며(Prompt Caching), 필요한 정보만 늦게 꺼내 오는(Progressive Disclosure) 런타임 아키텍처**가 결정적입니다.

---

## 2. Compaction 내부 구조와 요약 후 살아남는 것들

세션이 길어져 컨텍스트 사용량이 일정 수준에 도달하면 코딩 에이전트는 **Compaction(컴팩션)**을 수행합니다. 단순한 앞부분 잘라내기(truncation)와 달리, 지금까지의 작업 목표·수정한 파일·남은 과제를 압축된 상태로 재구성해 새 컨텍스트의 출발점으로 삼는 과정입니다. 세 코딩 에이전트는 이 과정을 각기 다른 방식으로 구현합니다.

### Claude Code: 디스크 기반 영속 규칙 재주입과 조기 컴팩션 제어

Claude Code는 사용자가 직접 실행하는 `/compact [집중 지시]`와 컨텍스트 한도 근접 시 동작하는 자동 컴팩션(auto-compact)을 제공합니다. 공식 문서 기준으로 컴팩션이 끝나면 이전 대화 궤적은 요약본으로 대체되지만, 프로젝트의 `CLAUDE.md`와 자동 메모리(`MEMORY.md` 상단 인덱스)는 **디스크에서 다시 읽어 컨텍스트에 재주입**됩니다. 덕분에 저장소에 문서화된 빌드 명령이나 코딩 컨벤션은 컴팩션 이후에도 그대로 유지됩니다.

반면 대화 도중 채팅으로만 전달한 세부 조건("이번 PR에서는 A 모듈의 public 시그니처는 바꾸지 마세요")이나 오래된 도구 실행의 원시 출력은 요약 과정에서 일반화되거나 누락될 수 있습니다. Claude Code는 `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` 환경 변수를 통해 자동 컴팩션 시점을 기본 안전 버퍼보다 **앞당기는** 설정을 지원합니다. 다만 기본 안전 상한을 초과해 컴팩션을 무작정 늦추는 값은 내부 캡으로 제한되며, 구체적인 기본 트리거 퍼센트와 서버 측 요약 프롬프트는 릴리스별로 달라지거나 비공개 영역입니다.

### OpenAI Codex: Responses API의 암호화된 Compaction 상태

OpenAI Codex 역시 수동 `/compact`와 `auto_compact_limit` 기반 자동 컴팩션을 지원합니다. 특징적인 지점은 구현 경로입니다. OpenAI의 *"Unrolling the Codex agent loop"* 글과 Compaction 가이드에 따르면, Codex는 긴 대화를 텍스트 요약문으로만 줄이는 대신 Responses API의 전용 엔드포인트(`/responses/compact`)를 호출합니다.

이 엔드포인트는 이전 대화 항목을 **불투명하고 암호화된 `compaction` 항목(encrypted state blob)**으로 압축해 반환합니다. 일반 텍스트 요약에 비해 모델이 잠재 문맥(latent context)을 더 조밀하게 유지하도록 설계된 구조이며, 루트에서 하위 디렉터리로 병합되는 `AGENTS.md` 같은 영속 지침은 별도로 유지·재주입됩니다.

### Google Antigravity: 체크포인트 요약과 읽기 상한·아티팩트 오프로딩

Google Antigravity의 `/compact` 역시 이전 대화 궤적을 체크포인트 요약으로 압축해 후속 모델 페이로드를 축소합니다. 공식 문서 기준으로 컴팩션이 실행되어도 워크스페이스의 물리 파일, 활성 규칙(`AGENTS.md`, `GEMINI.md`, `.agents/rules/`), 스킬 정의, UI의 이전 스크롤백 기록은 그대로 유지됩니다. (CLI 실행 경로와 외부 에이전트 연동 구조는 이전 글 [Antigravity CLI와 Pi·Orca 연동 정리](/posts/antigravity-cli-pi-orca-integrations/)에서 별도로 다뤘습니다.)

Antigravity는 컴팩션 이전 단계에서 컨텍스트 오염을 지연시키는 방어선도 함께 둡니다. 대용량 파일을 읽을 때 1회 읽기 상한(행·바이트 제한)을 걸어 수만 줄 로그가 한 번에 컨텍스트를 덮어쓰지 못하게 막고, 장문의 계획서나 분석 결과는 대화 메시지가 아니라 구조화된 **아티팩트(Artifact)**나 스크래치 파일로 분리해 필요할 때만 참조하게 합니다.

> **컴팩션 직후 실무 함정**: 컴팩션 이후 에이전트가 방금 파악했던 디렉터리 구조를 다시 `grep`으로 탐색하거나(재탐색 루프), 대화 중간에 구두로 추가한 예외 조건을 잊고 코드를 덮어쓰는 경우가 잦습니다. 작업 단위가 완전히 바뀔 때는 컴팩션보다 `/clear` 같은 새 세션 리셋이 낫고, 컴팩션을 써야 한다면 반드시 `CLAUDE.md`/`AGENTS.md` 또는 작업 계획 파일에 핵심 제약을 먼저 기록한 뒤 `/compact`에 남길 초점을 명시하는 편이 안전합니다.
{: .prompt-warning }

---

## 3. Prompt Caching(KV Cache)과 프리픽스 안정성 시뮬레이션

긴 세션에서 컴팩션만큼이나 체감 비용과 응답 지연(TTFT)을 좌우하는 메커니즘이 **Prompt Caching(KV Cache)**입니다. 트랜스포머 추론에서 이전 요청과 앞부분 토큰 시퀀스가 완전히 같으면, 서버는 이미 계산해 둔 Key-Value 텐서를 재계산하지 않고 재사용합니다. Anthropic, OpenAI, Google Gemini 세 공급자 모두 **정확한 프리픽스 일치(exact prefix match)**를 전제로 캐싱을 제공합니다.

| 항목 (2026-12-20 공식 문서 기준) | Anthropic (Claude) | OpenAI (GPT / Responses API) | Google Gemini API |
| :--- | :--- | :--- | :--- |
| **활성화 방식** | 명시적 `cache_control` 브레이크포인트(또는 자동 캐시 설정) | 1,024토큰 이상 자동 활성화 (128토큰 단위 증가) | **Implicit Caching** 기본 활성 (일부 모델 Explicit 별도 지원) |
| **프리픽스 평가 순서** | `tools → system → messages` 고정 순서 | 요청 앞부분부터 순차 일치 (Codex는 Append-Only 루프 유지) | 시스템·도구·대화 선두 프리픽스 순차 일치 |
| **최소 캐시 토큰 하한** | 모델별 최소 토큰 하한 존재 | `1,024`토큰 | Implicit: Gemini 2.5 `2,048`토큰 / Gemini 3·4 `4,096`토큰 |
| **TTL / 스토리지 비용** | `ephemeral` TTL `5m` 또는 `1h` (쓰기 할증 존재) | 보통 5~10분(최대 1시간), 별도 스토리지 비용 없음 | Implicit: 별도 스토리지 비용 없음 (Explicit은 TTL·스토리지 과금) |
| **캐시 읽기 할인율** | 최대 90% 절감 | 모델별 50% ~ 최대 90~95% 할인 | Gemini 2.5/3 최대 90% / Gemini 4 최대 95% 할인 |

> 위 요금·할인율·최소 토큰 하한은 **2026-12-20 기준 각 공급자 공식 문서**에서 확인한 수치이며 모델 세대와 요금 정책에 따라 변동될 수 있습니다. 또한 Codex 엔지니어링 블로그에 공개된 Append-Only 설계 외에, 각 코딩 에이전트 런타임이 내부적으로 몇 개의 브레이크포인트를 어느 위치에 배치하는지는 일부 비공개 영역입니다.
{: .prompt-info }

정확한 프리픽스 일치 모델의 물리학은 단순하지만 가혹합니다. 시퀀스 인덱스 `0`에서 단 1바이트(1토큰)라도 바뀌면 그 지점부터 **뒤에 이어지는 수만 토큰 전체가 캐시 미스**가 됩니다. 실무에서 코딩 에이전트나 커스텀 하네스를 짤 때 가장 자주 터지는 캐시 파괴 함정은 세 가지입니다.

1. **프롬프트 상단의 동적 헤더 주입**: 시스템 프롬프트 맨 앞에 초 단위 타임스탬프(`Current time: 14:23:05`)나 매 턴 바뀌는 `git status` 결과를 넣으면 매 요청마다 인덱스 0부터 프리픽스가 깨집니다.
2. **세션 도중 선두 `tools` 배열 변이**: 특정 단계에서 도구 사용을 막으려고 `tools` 배열에서 도구를 빼거나 순서를 바꾸면, 특히 `tools → system → messages` 순서로 평가하는 Anthropic API에서는 시스템 프롬프트와 전체 대화 캐시가 통째로 무효화됩니다. OpenAI Codex가 Append-Only 메시지 전략을 고수하고, Anthropic이 `tools` 배열 수정 대신 `tool_choice` 제어나 후미 지연 로딩(`defer_loading`)을 권장하는 이유가 여기에 있습니다.
3. **잦은 앞부분 히스토리 재작성**: 매 턴 이전 메시지를 요약·편집하면 캐시 프리픽스가 계속 무효화됩니다. 컴팩션은 꼭 필요한 시점에 한 번 수행하고, 그 전까지는 대화 후미에만 덧붙이는(Append-Only) 편이 유리합니다.

```mermaid
flowchart TD
    P["Static Prefix (tools + system + rules)"] --> D{"Prefix Changed?"}
    D -->|"No: Append-Only at Tail"| H["KV Cache Hit (Reuse Prior Turns)"]
    D -->|"Yes: Timestamp or tools Mutated"| M["KV Cache Miss (Recompute All After Diff)"]
    H --> C1["Low Latency & Read Discount"]
    M --> C2["Full Prefill Cost & Latency Spike"]
```

이 차이를 수치로 확인하기 위해, 외부 API 호출 없이 Python 표준 라이브러리(Python 3.10+)만으로 **정확한 프리픽스 일치(exact prefix match) 모델 기반 결정론적 10턴 시뮬레이션**을 작성해 검증했습니다. 핵심 매칭 로직은 다음과 같습니다.

```python
# kv_cache_simulator.py (Python 3.10+ 표준 라이브러리)
from dataclasses import dataclass
from typing import Sequence


@dataclass(frozen=True)
class PromptSegment:
    name: str
    content_hash: str
    tokens: int


class ExactPrefixKVCache:
    """Exact-prefix-match KV cache model (simulation, not live API billing)."""

    def __init__(self, min_cacheable_tokens: int = 1024) -> None:
        self.min_cacheable_tokens = min_cacheable_tokens
        self._cached_sequences: list[tuple[PromptSegment, ...]] = []

    def lookup_and_store(self, segments: Sequence[PromptSegment]) -> int:
        best_match_tokens = 0
        for cached in self._cached_sequences:
            matched = 0
            for cur_seg, prev_seg in zip(segments, cached):
                if cur_seg == prev_seg:
                    matched += cur_seg.tokens
                else:
                    break  # 첫 불일치 지점에서 이후 전체 프리픽스 무효화
            best_match_tokens = max(best_match_tokens, matched)

        if best_match_tokens < self.min_cacheable_tokens:
            best_match_tokens = 0

        self._cached_sequences.append(tuple(segments))
        return best_match_tokens
```

시뮬레이션 조건은 10턴 코딩 에이전트 루프를 가정했습니다. 공통 정적 프리픽스는 `5,500`토큰(`tools` 코어 `1,800` + Lazy MCP 스텁 40개×30토큰 `1,200` + `system` `1,500` + `AGENTS.md` `1,000`)으로 두어 OpenAI(`1,024`), Gemini 2.5(`2,048`), Gemini 3/4(`4,096`) 최소 하한을 모두 넘기도록 맞췄습니다. 1턴 초기 요청은 `500`토큰, 2~10턴은 매 턴 `1,000`토큰을 Append-Only로 누적하고, Lazy 시나리오에서는 5턴째 필요한 MCP 도구 2개의 전체 스키마 `600`토큰을 대화 후미에 추가합니다. 반면 비교군인 **D-Eager**는 Lazy 스텁(`1,200`토큰) 대신 40개 MCP 전체 스키마(`12,000`토큰)를 0턴에 올려 정적 프리픽스가 `16,300`토큰(A 대비 턴당 순증 `+10,800`토큰)이 되며, 5턴 후미 추가(`600`토큰)는 발생하지 않습니다.

> **시뮬레이션 범위 고지**: 아래 수치와 차트는 실제 프로덕션 LLM API 과금 영수증이 아니라 **정확한 프리픽스 일치 모델 기반 결정론적 시뮬레이션(10턴, 캐시 읽기 `0.1x` 90% 할인 기준)** 결과입니다. 실제 API의 128토큰 블록 정렬, 서버 TTL 축출·노드 라우팅 미스, 토크나이저 서브워드 경계는 포함하지 않습니다. 또한 시나리오 B는 프롬프트 선두(인덱스 0)에 동적 헤더가 삽입되는 경우를 모델링했습니다. Anthropic의 `tools → system → messages` 순서에서는 `system` 상단만 바뀔 때 선두 `tools` 블록은 캐시가 유지되고 `system` 이후 전체가 무효화된다는 차이가 있습니다.
{: .prompt-info }

| 시나리오 (10턴 누적, 결정론적 시뮬레이션) | 누적 총 입력 토큰 | 누적 캐시 적중 토큰 | 누적 프리픽스 일치율 | 유효 입력 비용 (`0.1x` 읽기) | A 대비 비용 배수 (`0.1x` 읽기) | A 대비 비용 배수 (`1.25x` 쓰기 할증) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **A. 정적 프리픽스 + Append-Only + Lazy MCP** (기준) | 108,600 | 93,000 | **85.64%** | **24,900.0** | **1.00x** | **1.00x** |
| **B. 매 턴 상단 타임스탬프 / `git status` 주입** | 109,100 | 0 | **0.00%** | **109,100.0** | **4.38x** | **4.74x** |
| **C. 5턴째 선두 `tools` 배열 변경** (무효화 후 재구축) | 108,600 | 84,000 | **77.35%** | **33,000.0** | **1.33x** | **1.36x** |
| **D-Eager. Eager MCP 40개(12,000토큰) 0턴 일괄 로딩** | 213,000 | 187,200 | **87.89%** | **44,520.0** | **1.79x** | **1.77x** |

```json
{
  "type": "bar",
  "data": {
    "labels": [
      "A. 정적 + Lazy (기준)",
      "B. 매 턴 상단 동적 주입",
      "C. 5턴 tools 배열 변경",
      "D-Eager. 40개 일괄 로딩"
    ],
    "datasets": [
      {
        "label": "유효 입력 비용 (0.1x 캐시 읽기, 토큰 환산)",
        "data": [24900, 109100, 33000, 44520],
        "backgroundColor": "#7aa2f7"
      },
      {
        "label": "누적 총 입력 토큰 (Attention 점유량)",
        "data": [108600, 109100, 108600, 213000],
        "backgroundColor": "#9ece6a"
      }
    ]
  },
  "options": {
    "responsive": true,
    "plugins": {
      "title": {
        "display": true,
        "text": "10턴 KV Cache 시뮬레이션: 유효 입력 비용 vs 누적 총 입력 토큰 (정확한 프리픽스 일치 모델)"
      }
    },
    "scales": {
      "y": {
        "beginAtZero": true,
        "title": {
          "display": true,
          "text": "토큰 / 환산 비용 단위"
        }
      }
    }
  }
}
```
{: .chart-js }

결과에서 주목할 지점은 세 가지입니다.

- **시나리오 B (단 50토큰이 만든 4.38배 비용)**: 매 턴 상단에 `50`토큰짜리 타임스탬프와 `git status`를 넣었을 뿐입니다. 10턴 누적 원시 입력 토큰은 `+500`토큰(`+0.46%`) 늘었을 뿐인데, 전 턴 캐시 히트가 `0.00%`로 떨어지면서 유효 입력 비용은 **`4.38x`**(Anthropic 5분 TTL `1.25x` 쓰기 할증 모델 기준 **`4.74x`**)로 뛰었습니다.
- **시나리오 C (단 1회 `tools` 변경의 대가)**: 시나리오 A와 누적 원시 입력 토큰이 `108,600`토큰으로 완전히 같지만, 5턴째 선두 `tools` 배열을 한 번 바꾼 것만으로 5턴 단일 턴 비용이 `2,500`에서 `10,600`(`4.24x`)으로 급등했습니다. 6턴부터 캐시가 재구축되더라도 10턴 누적 유효 비용은 **`1.33x`**(`1.25x` 쓰기 할증 기준 `1.36x`)로 남습니다.
- **시나리오 D-Eager ("높은 캐시 적중률(%)의 착시")**: 가장 흥미로운 결과입니다. Eager MCP 40개(`12,000`토큰)를 0턴에 통째로 올려두면 비대한 정적 프리픽스 덕분에 누적 프리픽스 일치율 자체는 **`87.89%`**로 Lazy(`85.64%`)보다 더 높아 보입니다. 하지만 캐시 히트율(%) 숫자에 속으면 안 됩니다. 실제로는 90% 캐시 할인을 적용해도 누적 유효 입력 비용이 **`44,520.0`(`1.79x`, `1.25x` 쓰기 할증 기준 `1.77x`)**이고, 모델의 Attention 예산을 점유하는 누적 총 입력 토큰은 **`213,000`토큰(`1.96x`)**으로 거의 두 배입니다. 운영 대시보드에서는 **캐시 적중률(%) 단독이 아니라 절대 유효 입력 비용과 총 토큰 점유량을 반드시 함께** 봐야 합니다.

---

## 4. Progressive Disclosure: Skills, Lazy MCP, Subagents가 컨텍스트와 캐시를 지키는 원리

앞선 시나리오 D가 보여주듯, 정적 프리픽스를 무작정 키우는 전략은 KV 캐시 할인을 받더라도 비용과 Attention 예산을 동시에 갉아먹습니다. 최신 코딩 에이전트들이 채택한 공통 해법이 **Progressive Disclosure(점진적 공개)**입니다. 모든 도구 스키마, 절차 문서, 코드베이스 탐색 결과를 첫 턴에 밀어 넣지 않고, 가벼운 목차만 상주시키다가 필요한 순간에만 본문을 꺼내 쓰는 구조입니다.

### Lazy MCP와 Tool Search: 선두는 고정하고 후미에 지연 주입

GitHub, Jira, Slack, DB 등 MCP 서버를 4~5개만 연결해도 노출되는 도구는 금세 40~100개를 넘습니다. 각 도구의 JSON Schema가 평균 300토큰이라면 0턴부터 `12,000~30,000`토큰이 고정 소모되고, 비슷한 이름의 도구가 많아질수록 모델의 도구 선택 정확도도 떨어집니다.

**Claude Code**는 이 문제를 **Tool Search(Deferred Tool Loading)**로 풉니다. 초기 `tools` 프리픽스에는 도구 이름과 짧은 설명 같은 경량 스텁만 유지하고, 작업 도중 특정 외부 도구가 필요해지면 `ToolSearch`로 해당 도구의 전체 스키마만 찾아 **대화 후미(tail)**에 주입합니다. 시나리오 A의 5턴째가 바로 이 동작을 모델링한 것입니다. 5턴에 도구 2개의 전체 스키마 `600`토큰을 대화 후미에 덧붙였을 때, 4턴까지 축적된 `9,000`토큰 프리픽스는 **100% 그대로 캐시에 적중**(`84.91%` 히트율)했습니다. **Google Antigravity** 역시 MCP 서버별 **Lazy / Eager 로딩 정책**을 지원해, 자주 쓰지 않는 서버의 도구 스키마를 0턴 프리픽스에서 분리합니다.

### Skills(`SKILL.md`)와 Subagents: 절차와 탐색 노이즈의 분리

도구 스키마뿐 아니라 도메인 작업 절차도 같은 원칙을 따릅니다. Claude Code(`.claude/skills/`), OpenAI Codex(`.agents/skills/`, `agentskills.io` 표준), Google Antigravity(`.agents/skills/`) 모두 초기 컨텍스트에는 스킬의 이름과 1줄 설명만 노출하고, 작업이 해당 스킬과 일치할 때만 `SKILL.md` 본문과 하위 참조 파일을 읽습니다. (Prompt·Tool·Skill의 3단계 위계와 `SKILL.md` 점진적 로딩 구조는 [Tools, Skills, Prompts 개념 위계 정리](/posts/tools-skills-prompts-conceptual-hierarchy/)에서 상세히 다뤘습니다.)

반면 코드베이스 전체를 훑는 탐색이나 대규모 테스트 검증처럼 **중간 과정의 노이즈가 압도적으로 큰 작업**은 점진적 로딩만으로 해결되지 않습니다. 이때 쓰는 장치가 **Subagent(격리 컨텍스트)**입니다. Claude Code의 내장 `Explore`/`Plan`·커스텀 `.claude/agents/`, Antigravity의 `agents/<name>.md`와 서브에이전트 위임 구조는 수만 토큰짜리 파일 검색과 로그 분석을 독립된 서브에이전트 윈도우 안에서 끝내고, 메인 에이전트에는 압축된 요약 결과만 돌려줍니다. 메인 세션의 Attention 예산과 KV 캐시 프리픽스를 동시에 보호하는 셈입니다.

이 격리 패턴의 오케스트레이션 설계는 [멀티 에이전트 오케스트레이션 패턴과 위임 설계](/posts/multi-agent-orchestration-patterns-and-delegation/)에서 정리했고, 서브에이전트 격리가 로컬 프로세스 경계를 넘어 외부 조직·서비스 간 통신으로 확장될 때의 경계는 [A2A v1 프로토콜과 Stateless MCP·서브에이전트 경계](/posts/a2a-v1-protocol-stateless-mcp-subagent-boundaries/)에서 이어서 확인할 수 있습니다.

---

## 5. CoALA 4계층 에이전트 메모리와 3대 코딩 에이전트 매핑

코딩 에이전트의 컨텍스트 파일을 관리하다 보면 "이 규칙은 `AGENTS.md`에 넣어야 하나, `SKILL.md`에 넣어야 하나, 아니면 자동 메모리에 맡겨도 되나"라는 고민에 부딪힙니다. 이때 기준점이 되는 프레임워크가 Princeton 연구진이 제안한 **CoALA(Cognitive Architectures for Language Agents, TMLR 2024)**의 4계층 메모리 모델입니다. 아래에서 4계층의 정의 자체는 CoALA 논문에 근거하며, 이를 3대 코딩 에이전트의 실제 파일·도구 구조에 대응시킨 것은 아키텍처 해석 및 매핑입니다.

```mermaid
flowchart TD
    WM["Working Memory (Active Context Window)"] -->|"Compaction / Log"| EM["Episodic Memory (Transcripts, MEMORY.md)"]
    SM["Semantic Memory (Code Search, Docs, Rules)"] -->|"On-Demand Read"| WM
    PM["Procedural Memory (SKILL.md, Scripts, Subagents)"] -->|"Lazy Activation"| WM
    EM -->|"Recall / Re-inject"| WM
```

- **Working Memory (작업 메모리)**: 현재 모델 호출에 들어가는 활성 컨텍스트 윈도우입니다. 시스템 프롬프트, 현재 턴 대화, 최근 도구 출력이 여기에 속하며 용량이 차면 컴팩션의 대상이 됩니다.
- **Episodic Memory (일화 메모리)**: 과거 세션에서 무엇을 시도했고 어떤 교정을 받았는지에 대한 경험 기록입니다. Claude Code의 자동 메모리(`MEMORY.md` 상위 200줄/25KB 인덱스)와 세션 트랜스크립트, Antigravity의 대화 트랜스크립트·아티팩트, 백엔드 애플리케이션 기준으로는 Spring AI 2.1의 Append-Only `SessionEvent` 로그와 `SessionRecallTools`가 이 계층에 해당합니다.
- **Semantic Memory (의미 메모리)**: 코드베이스의 구조, 도메인 사실, 라이브러리 API 사양처럼 변하지만 일반화된 사실 지식입니다. 미리 전부 덤프해 두지 않고 `grep`/`glob` 같은 온디맨드 코드 검색, Docs MCP 서버, 프로젝트 개요 파일(`AGENTS.md`/`CLAUDE.md`)로 필요할 때 조회합니다.
- **Procedural Memory (절차 메모리)**: "이 작업을 어떤 순서와 스크립트로 수행하는가"에 대한 실행 절차입니다. `SKILL.md`와 결정론적 보조 스크립트, 워크플로우 규칙, 서브에이전트 정의가 명시적 절차 메모리이며, 암묵적으로는 LLM 가중치 자체가 이 역할을 일부 담당합니다.

이 4계층과 앞선 메커니즘을 3대 코딩 에이전트 공식 문서 기준으로 한눈에 비교하면 다음과 같습니다.

| 아키텍처 축 | Claude Code (Anthropic) | OpenAI Codex | Google Antigravity | 확인 상태 (2026-12-20) |
| :--- | :--- | :--- | :--- | :--- |
| **영속 프로젝트 규칙** | `CLAUDE.md` (계층 탐색, 컴팩션 후 디스크 재주입) | `AGENTS.md` (루트→하위 트리 병합, `~/.codex/AGENTS.md` 전역) | `AGENTS.md`, `GEMINI.md`, `.agents/rules/*.md` | **공식 문서 확인** |
| **컨텍스트 컴팩션** | `/compact [focus]` + 자동 컴팩션 (`CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` 조기화) | `/compact` + `auto_compact_limit` 시 `/responses/compact` 암호화 `compaction` 항목 | `/compact` 체크포인트 요약 (물리 파일·규칙·스킬·UI 스크롤백 유지) | **공식 문서 확인** (내부 요약 프롬프트 비공개) |
| **Prompt Caching** | `cache_control` (`tools → system → messages`, 5m/1h TTL) | 1,024+ 토큰 자동 캐싱(128토큰 증분, Append-Only 루프) | Gemini Implicit Caching 기본 활성(2,048~4,096+ 하한) + 일부 Explicit | **API 스펙 확인** (런타임 내부 배치 세부는 일부 비공개) |
| **지연 도구 로딩 (MCP)** | **Tool Search** (경량 스텁 + `ToolSearch` 후미 지연 주입) | MCP(`~/.codex/config.toml`) + Docs MCP·스킬 결합 | MCP 서버별 **Lazy / Eager** 로딩 정책 지원 | **공식 문서 확인** |
| **스킬 & 서브에이전트** | `.claude/skills/`, 내장 `Explore`/`Plan` 및 `.claude/agents/` | `.agents/skills/` (`agentskills.io` 표준) | `.agents/skills/`, 커스텀 `agents/<name>.md` (통합 토큰 예산) | **공식 문서 확인** |
| **에피소드·장기 메모리** | Auto Memory(`MEMORY.md` 상위 200줄/25KB 인덱스) + 세션 로그 | 세션 히스토리 + 암호화 컴팩션 상태 + `AGENTS.md` 명시 권장 | 대화 트랜스크립트, 구조화된 아티팩트(계획·워크스루), 규칙 파일 | **공식 문서 확인** |

이 패턴은 코딩 에이전트 전용이 아닙니다. 사내 백엔드 애플리케이션에서 직접 AI 에이전트 하네스를 구현할 때도 정확히 같은 4계층 분리가 적용됩니다. 예를 들어 Spring AI 2.1의 `Session API`가 Append-Only `SessionEvent`와 `WindowCompactionStrategy`, `SessionRecallTools`를 분리한 설계는 코딩 에이전트의 Working/Episodic 분리와 맞닿아 있습니다. 실제 Java/Kotlin 프레임워크 수준 구현은 [Spring AI 2.1 Session API와 Stateless MCP 마이그레이션](/posts/spring-ai-2-1-session-api-stateless-mcp-migration/)에서 확인할 수 있습니다.

---

## 6. 실무 배치 기준과 피해야 할 안티패턴

원리를 이해했더라도 실무에서 가장 먼저 부딪히는 질문은 "그래서 내 프로젝트의 이 규칙과 도구를 어디에 두어야 하는가"입니다. 정보의 **변경 빈도**, **적용 범위(모든 턴 vs 특정 작업)**, **노이즈 크기** 세 가지 기준으로 배치하면 의사결정이 명확해집니다.

| 배치 대상 | 적합한 정보 유형 | 컨텍스트·캐시 효과 | 쓰지 말아야 하는 경우 |
| :--- | :--- | :--- | :--- |
| **`AGENTS.md` / `CLAUDE.md`** | 모든 작업에 공통 적용되는 빌드·테스트 명령, 핵심 아키텍처 불변식, Git/보안 수칙 | 정적 프리픽스에 안정적으로 캐싱, 컴팩션 후에도 디스크에서 재주입 | 특정 작업에만 쓰이는 장문의 튜토리얼, 자주 바뀌는 이슈 목록 |
| **`SKILL.md` (+ `scripts/`)** | 배포 절차, QA 검증, 특정 도메인 문서 작성처럼 조건부로 발동하는 다단계 워크플로우 | 0턴에는 이름·1줄 설명만 점유(Progressive Disclosure) | 매 턴 반드시 지켜야 하는 전역 금지 규칙 |
| **Lazy MCP / Tool Search** | GitHub·Jira·DB·브라우저 등 외부 시스템 연동 도구 묶음 | 0턴 스키마 폭탄 방지 + 필요 시 후미 주입으로 KV 캐시 보존 | 매 턴 100% 호출하는 핵심 로컬 파일 읽기/쓰기 도구 |
| **Subagent (격리 컨텍스트)** | 대규모 코드베이스 탐색, 다중 파일 리뷰, 장문의 테스트 로그 진단 | 중간 탐색 노이즈를 메인 윈도우와 KV 캐시에서 완전 격리 | 단순 1~2회 파일 읽기처럼 위임 오버헤드가 더 큰 작업 |
| **Auto Memory / Artifacts** | 세션 간 반복되는 사용자 선호, 작업 계획서·검증 보고서·중간 산출물 | Working Memory를 비워두고 필요할 때만 색인·파일로 회수 | 팀 전체가 Git으로 버전 관리해야 하는 공식 프로젝트 규약 |
| **온디맨드 검색 (`grep`/`glob`)** | 현재 코드베이스의 심볼 정의, 설정값, 최신 파일 내용 | 0턴 점유 0토큰, 항상 디스크의 최신 진실(ground truth) 반영 | 파일 구조 설명 없이 매번 수백 개 파일을 무작정 스캔할 때 |

### 피해야 할 실무 안티패턴 3가지

**1. 모든 규칙과 예제를 `CLAUDE.md`/`AGENTS.md` 한 파일에 1,000줄 몰아넣기**
영속 규칙 파일은 매 세션 0턴부터 무조건 로드됩니다. 여기에 특정 기능의 구현 예제나 한 번 쓰고 끝날 마이그레이션 메모까지 쌓아두면, 시나리오 D-Eager에서 확인한 것처럼 캐시 히트율(%)은 높아 보여도 매 턴 Attention 예산과 유효 비용을 낭비하게 됩니다. 전역 파일은 **모든 작업에 공통되는 최소 불변식**만 남기고, 조건부 절차는 `SKILL.md`로 분리해야 합니다.

**2. 자주 쓰지 않는 MCP 서버를 전역 Eager로 모두 연결해 두기**
MCP 서버가 늘어날수록 0턴 프리픽스가 비대해지고, 비슷한 기능을 가진 도구들이 모델의 도구 선택을 방해합니다. MCP 연결 시에는 기본 Lazy/Deferred 정책을 우선 검토하고, 프로젝트마다 실제로 필요한 서버만 워크스페이스 단위로 제한하는 편이 유리합니다.

**3. 대화 중 구두로 전달한 제약 조건을 영속 규칙으로 착각하기**
장시간 세션에서 채팅으로만 지시한 세부 조건은 컴팩션 과정에서 요약·일반화될 위험이 큽니다. 또 작업 주제가 완전히 바뀌었는데도 기존 대화를 컴팩션으로 억지로 이어가면 이전 작업의 방해 요소(distractor)가 남아 Context Rot를 앞당깁니다. 지켜야 할 제약은 문서 파일(`AGENTS.md`나 작업 계획 아티팩트)에 적고, 독립된 다음 과제로 넘어갈 때는 과감히 새 세션을 여는 것이 정확도와 비용 양면에서 낫습니다.

---

## 7. 컨텍스트 위생 점검 체크리스트와 참고 자료

코딩 에이전트 설정이나 사내 에이전트 하네스를 점검할 때 바로 확인할 수 있는 다섯 가지 항목입니다.

- [ ] **전역 규칙 다이어트**: `AGENTS.md`/`CLAUDE.md`에는 모든 턴에 공통 적용되는 빌드·테스트·안전 불변식만 남기고, 조건부 절차는 `SKILL.md`로 분리했는가?
- [ ] **프리픽스 불변성 확인**: 커스텀 하네스나 시스템 프롬프트 상단에 매 턴 바뀌는 타임스탬프, `git status`, 난수 ID를 넣고 있지 않은가? (동적 상태는 반드시 대화 후미 메시지로 분리)
- [ ] **도구 배열 안정화**: 세션 도중 `tools` 배열을 동적으로 삭제·재정렬하지 않고, Lazy MCP / Tool Search 또는 `tool_choice` 제어를 사용하고 있는가?
- [ ] **메트릭 교차 확인**: Prompt Caching 모니터링 시 캐시 적중률(%)만 보지 않고 **누적 총 입력 토큰과 절대 유효 입력 비용**을 함께 추적하고 있는가?
- [ ] **컴팩션 vs 리셋 기준 수립**: 같은 과제를 이어갈 때는 핵심 제약을 파일에 남긴 뒤 `/compact [집중 지시]`를 쓰고, 과제가 바뀌면 새 세션으로 초기화하고 있는가?

### 참고 자료

{% linkpreview "https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents" %}

{% linkpreview "https://research.trychroma.com/context-rot" %}

{% linkpreview "https://openai.com/index/unrolling-the-codex-agent-loop/" %}

{% linkpreview "https://platform.openai.com/docs/guides/prompt-caching" %}

{% linkpreview "https://ai.google.dev/gemini-api/docs/caching" %}

{% linkpreview "https://arxiv.org/abs/2309.02427" %}
