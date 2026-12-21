---
title: "공공 데이터 연호 변환과 사건번호 정규화 파싱 트러블슈팅"
description: 실제 공공 판례 데이터에 존재하는 '단기 4286년' 선고일 서기 변환, '서울고법 형사1부'의 법원명 표준화, 병합 사건번호 오탐 방지 등 현실적인 비정형 더티 데이터 정제 노하우를 정리합니다.
date: 2026-05-17 12:00:00 +0900
tags: [spring-boot, parsing, rest-api, kotlin]
alt_url: /en/posts/public-data-parsing-troubleshooting-dangi-court/
mermaid: true
image:
  path: /assets/images/2026-05-17/dangi-calendar-conversion-unit-test.png
  alt: 단기 연호 서기 변환 단위 테스트 실행 콘솔
---

> 공공 데이터 포털 및 국가법령정보센터 판례 API를 연동하면서 직면했던 1950~60년대 단기(檀紀) 연호 파싱 실패, 본문과 목록 간 법원 약칭 불일치, 병합 사건번호 오탐(False Positive) 문제를 정규식 경계 검증과 도메인 규칙으로 해결한 실전 트러블슈팅 과정을 공유합니다.
{: .prompt-info }

## 문제 상황: 공공 판례 API의 거친 현실 (Dirty Data)

외부 공공 API를 연동할 때 제공되는 API 스펙 문서를 곧이곧대로 믿었다가 실제 운영 환경에서 예외를 마주한 경험이 많으실 것입니다. 특히 수십 년 치 사법 판례 데이터를 다루는 오픈 API는 데이터베이스화된 시점과 원문 작성 시점의 시대적 격차로 인해 데이터 정합성이 깨져 있는 경우가 빈번합니다.

실제 공공 데이터 백엔드 서비스예제 프로젝트에서 수십만 건의 판례를 적재하던 중 크게 3가지 형태의 비정형 '더티 데이터(Dirty Data)'로 인해 파싱 및 대조 배치가 중단되는 문제가 발생했습니다.

```mermaid
flowchart TD
    Raw["공공 판례 API 응답 (JSON)"] --> Check{"파싱 및 정합성 대조"}
    Check -->|"이슈 1"| Issue1["단기 연호 42880215<br/>(미래 날짜 적재·파싱 실패)"]
    Check -->|"이슈 2"| Issue2["법원명·재판부 혼재<br/>(목록/본문 불일치 보류)"]
    Check -->|"이슈 3"| Issue3["병합 사건번호 범위<br/>(contains 오탐 충돌)"]
```

1. **단기(檀紀) 연호 선고일**: 1961년 이전 선고된 대법원 판례의 선고일자가 `42880215`(단기 4288년 2월 15일 = 서기 1955년 2월 15일) 형태로 내려와 `LocalDate.parse` 호출 시 4천 년대 미래 시점으로 적재되거나 검증 예외가 발생했습니다.
2. **법원 약칭 및 재판부(부서) 혼재**: 판례 목록 API에는 `서울고등법원`으로 내려오지만, 판결문 본문이나 뉴스 인용 데이터에는 `서울고법`, `수원지법 안산지원`, `서울고법 형사1부`처럼 약칭과 재판부가 혼재되어 동일 사건 대조(`listingMismatch`)에서 탈락했습니다.
3. **병합 사건번호의 부분 일치 오탐**: 본문 사건번호가 `4285민상169 내지 177`처럼 범위로 적혀 있을 때, 단순 `contains`로 검사하면 `4285민상1691` 같은 전혀 다른 사건번호까지 일치로 판단해 데이터가 뒤섞이는 결함이 발생했습니다.

이 세 가지 병목을 안전한 정규식과 도메인 검증 로직으로 해결한 과정을 하나씩 짚어보겠습니다.

---

## 트러블슈팅 1: 단기(檀紀) 연호 자동 판별 및 서기 변환

대한민국은 1948년 정부 수립 이후 단군기원(단기)을 공용 연호로 사용하다가, **1961년 12월 31일 법률 제775호(연호에 관한 법률)** 제정으로 1962년 1월 1일부터 서력기원을 공식 채택했습니다. 따라서 1961년 이전에 선고된 고판례 중 일부는 선고일자가 단기로 표기되어 있습니다.

단기는 서기보다 **2,333년** 앞섭니다. 따라서 연도가 4,000 이상인 경우 단기로 판별하여 2,333년을 감산해야 합니다. 단, 환산 결과가 단기 공식 폐지 연도인 1961년을 초과하면 단순 오타나 잘못된 데이터이므로 파싱 예외로 안전하게 기각해야 합니다.

### 날짜 파싱 및 단기 변환 구현

```kotlin
// src/main/kotlin/com/example/server/judgment/application/JudgmentParser.kt
package com.example.server.judgment.application

import org.springframework.stereotype.Component
import java.time.LocalDate
import java.time.format.DateTimeFormatter

@Component
class JudgmentParser {

    companion object {
        const val VERSION = "law-prec-v4"
        private const val DANGI_MIN_YEAR = 4000
        private const val DANGI_OFFSET = 2333L
        /** 단기 연호는 1961년 12월 31일까지 공식 사용했다. */
        private const val DANGI_LAST_YEAR = 1961
        /** 선고일 미상 자료의 자리표시값 (0001년 선고로 저장 방지) */
        const val UNKNOWN_DATE = "00010101"
    }

    fun parseDate(value: String?): LocalDate? {
        if (value == null) return null
        val digits = value.replace(Regex("[. /\\-\\s]"), "")
        if (!digits.matches(Regex("\\d{8}"))) {
            throw JudgmentParseException("원문 선고일 형식을 확인할 수 없습니다.")
        }
        if (digits == UNKNOWN_DATE) return null

        val parsed = try {
            LocalDate.parse(digits, DateTimeFormatter.BASIC_ISO_DATE)
        } catch (e: java.time.DateTimeException) {
            throw JudgmentParseException("원문 선고일이 유효한 날짜가 아닙니다.")
        }

        // 서기 표기 연도인 경우 그대로 반환
        if (parsed.year < DANGI_MIN_YEAR) return parsed

        // 1961년 이전 일부 원문은 선고일을 단기로 적는다 (예: 42880215 -> 1955-02-15)
        return parsed.minusYears(DANGI_OFFSET).takeIf { it.year <= DANGI_LAST_YEAR }
            ?: throw JudgmentParseException("원문 선고일이 유효한 날짜가 아닙니다.")
    }
}
```

- `parsed.year < 4000`: 1955년 등 일반적인 서기 연도는 그대로 통과시킵니다.
- `parsed.minusYears(2333L)`: 4288년은 정확히 `1955-02-15`로 환산됩니다.
- `.takeIf { it.year <= 1961 }`: 만약 `43000101`(환산 시 서기 1967년)과 같이 단기 폐지 이후의 가공 연도가 들어오면 예외를 발생시켜 비정상 적재를 차단합니다.

![단기 연호 서기 변환 단위 테스트 실행 콘솔](/assets/images/2026-05-17/dangi-calendar-conversion-unit-test.png)
_단기 4288년 서기 환산 및 1961년 초과 비정상 연도 기각 단위 테스트 결과_

---

## 트러블슈팅 2: 법원 약칭 및 재판부 표기 표준화

판례 원문과 뉴스 기사 데이터에서는 사법기관을 표현하는 방식이 제각각입니다.
- **약칭 표기**: `서울고법` ➔ `서울고등법원`, `수원지법` ➔ `지방법원`
- **재판부 혼재**: `서울고법 형사1부`, `부산고등법원 제2민사부`
- **지원(Branch) 표기**: `수원지법 안산지원` ➔ `수원지방법원 안산지원`

이러한 비표준 표기를 방치하면 목록 대조 실패뿐 아니라, **동일한 판사(Judge)가 '서울고법'과 '서울고등법원'으로 쪼개져 소속 이력이 분리되는 심각한 데이터 파편화**가 발생합니다.

| 비정형 입력 패턴 | 표준 공식 명칭 | 적용된 정규화 규칙 |
| :--- | :--- | :--- |
| `서울고법` | `서울고등법원` | 한글 지명 뒤 `고법` 접미사 확장 |
| `수원지법 안산지원` | `수원지방법원 안산지원` | `지법` 접미사 확장 및 지원명 보존 |
| `서울고법 형사1부` | `서울고등법원` | 접미사 확장 후 재판부(`형사1부`) 절삭 |

### 정규식 기반 법원명 정규화 구현

```kotlin
// src/main/kotlin/com/example/server/judgment/application/JudgmentParser.kt
companion object {
    /** 본문의 고법·지법 약칭을 목록과 같은 정식 명칭으로 푼다. */
    fun courtName(value: String): String = value
        .replace(Regex("(?<=[가-힣])고법(?=$|\\s)"), "고등법원")
        .replace(Regex("(?<=[가-힣])지법(?=$|\\s)"), "지방법원")
}
```

정규식 전후방 탐색(`(?<=[가-힣])`와 `(?=$|\\s)`)을 사용하여, 한글 지명 뒤에 위치하고 공백이나 문자열 끝으로 끝나는 '고법', '지법'만 정확하게 치환합니다.

또한 검색 기사나 판결문 헤더에서 '형사1부'와 같은 재판부까지 붙어 들어오는 경우에는 다음과 같이 정규식을 활용해 순수 법원명만 추출합니다:

```kotlin
// src/main/kotlin/com/example/server/discovery/application/DiscoveryRules.kt
fun court(value: String, compactBody: String): String? {
    val expanded = compact(value).replace("고법", "고등법원").replace("지법", "지방법원")
    // '법원' 또는 '지원'으로 끝나는 접두 영역만 추출하여 재판부(형사1부 등)를 절삭
    val name = Regex("^(.*(?:법원|지원))").find(expanded)?.groupValues?.get(1) ?: return null
    val abbreviated = name.replace("고등법원", "고법").replace("지방법원", "지법")
    val branch = Regex("([가-힣]+지원)$").find(name)?.groupValues?.get(1)?.takeIf { name.contains("법원") }
        ?.let { it.substring(maxOf(0, it.lastIndexOf("법원") + 2)) }

    if (name !in compactBody && abbreviated !in compactBody && (branch == null || branch !in compactBody)) {
        return null
    }
    return name.replace(Regex("법원(?=[가-힣]+지원$)"), "법원 ").take(100)
}
```

![법원 약칭 및 재판부 정규화 표준 매핑 규칙 UI](/assets/images/2026-05-17/court-name-standard-mapping-table.png)
_법원 약칭 확장 및 재판부 독립 분리를 통한 표준 매핑 테이블_

이 정규화를 판례 저장 단계(`JudgmentParser`)와 목록 대조 단계(`JudgmentImportService`)에 양방향으로 적용함으로써 법원명 불일치로 인한 오탐 보류율을 완전히 해소했습니다.

---

## 트러블슈팅 3: 병합·범위 사건번호 대조와 Negative Lookaround 숫자 경계 방어

판례 목록에는 대표 사건번호인 `4285민상169`만 적혀 있지만, 판결문 본문 원문에는 병합된 사건들이 묶여 `4285민상169 내지 177` 또는 `2020도1234, 1235 (병합)` 형태로 기재되는 경우가 흔합니다.

처음에는 단순히 `compact(parsed.caseNumber).contains(compact(raw.listCaseNumber))` 형태로 포함 여부를 검사했습니다. 하지만 이는 매우 위험한 **오탐(False Positive)**을 유발했습니다.

> **단순 `contains` 검사의 치명적 결함**  
> 목록 사건번호가 `4285민상169`일 때, 본문 사건번호가 `4285민상1691`인 전혀 다른 사건임에도 `contains` 조건이 참(true)이 되어 다른 사건의 판결문이 덮어씌워지는 대형 사고가 발생할 수 있습니다.
{: .prompt-warning }

### 부정형 전후방 탐색(Negative Lookaround)을 이용한 숫자 경계 검증

이 문제를 해결하려면 사건번호 앞뒤에 **숫자가 이어지지 않는 경계(Digit Boundary)**를 검증해야 합니다. 정규식의 부정형 후방 탐색 `(?<!\d)`과 부정형 전방 탐색 `(?!\d)`을 결합한 패턴을 적용했습니다.

```kotlin
// src/main/kotlin/com/example/server/judgment/application/JudgmentImportService.kt
package com.example.server.judgment.application

class JudgmentImportService {

    private fun listingMismatch(raw: RawJudgment, parsed: ParsedJudgment): String? {
        fun compact(value: String?) = value?.replace(Regex("\\s+"), "")?.ifEmpty { null }

        val case = compact(raw.listCaseNumber)
        // 본문이 "4285민상169 내지 177"처럼 범위·병합을 덧붙여도 목록 사건번호를 숫자 경계로 포함하면 같은 사건이다.
        if (case != null && !Regex("(?<!\\d)${Regex.escape(case)}(?!\\d)").containsMatchIn(compact(parsed.caseNumber).orEmpty())) {
            return "목록 사건번호(${raw.listCaseNumber})와 본문 사건번호(${parsed.caseNumber})가 다릅니다."
        }

        // 법원명 역시 약칭 정규화를 거쳐 대조
        val court = compact(raw.listCourtName?.let(JudgmentParser::courtName))
        if (court != null && parsed.courtName != null && court != compact(parsed.courtName)) {
            return "목록 법원(${raw.listCourtName})과 본문 법원(${parsed.courtName})이 다릅니다."
        }

        return null
    }
}
```

### 정규식 대조 결과 비교

| 목록 사건번호 | 본문 사건번호 | 단순 `contains` | 정규식 `(?<!\d)...(?!\d)` | 판정 결과 |
| :--- | :--- | :---: | :---: | :--- |
| `4285민상169` | `4285민상169 내지 177` | 일치 (true) | **일치 (true)** | 정상 인정 (병합 범위) |
| `4285민상169` | `4285민상1691` | **오탐 일치 (true)** | **불일치 (false)** | **오탐 차단 (다른 사건)** |
| `2020도1234` | `2020도1234, 1235` | 일치 (true) | **일치 (true)** | 정상 인정 (쉼표 구분) |

![병합 사건번호 정규식 경계 매칭 검증 콘솔 로그](/assets/images/2026-05-17/merged-case-numbers-regex-parsing-log.png)
_단위 테스트를 통해 범위 사건번호는 승인하고 뒤이어 숫자가 붙은 다른 사건번호는 정확히 기각하는 모습_

### 언제 과도한 정규화를 피해야 하는가

정규식 기반 정제에는 명확한 경계선이 있습니다. **원문 자체가 본질적으로 모호할 때는 절대 추측해서 보정하지 않아야 합니다.** 단기 환산 결과가 1967년처럼 폐지 이후 연도로 나오거나, 법원명 문자열에 `법원`·`지원` 접미사 자체가 없다면 임의의 기본값으로 덮어쓰지 말고 적용 보류 큐(`parseError`)로 보내야 합니다. 조용히 잘못 변환된 레코드는 명시적인 파싱 실패보다 나중에 찾아내기가 훨씬 어렵습니다.

---

## 파서 버전 관리(law-prec-v4)와 원문 무중단 재파싱(Reparse) 연계

데이터 정제 규칙을 고쳤다고 해서 이미 잘못 적재되거나 수집이 보류된 수만 건의 데이터를 방치할 수는 없습니다. 그렇다고 외부 공공 API를 다시 호출하는 것은 **일일 호출 쿼터 낭비**이자 비효율적인 네트워크 비용을 발생시킵니다.

이 파이프라인은 수집 시점의 API 원본 JSON 응답을 `raw_judgments` 테이블에 불변(Immutable) 상태로 저장하고 있습니다([외부 데이터 수집 파이프라인의 원문 불변 보존과 재파싱 아키텍처](/posts/raw-data-immutability-and-reparsing/) 참고). 따라서 파서의 정규화 규칙을 수정한 후, 파서 버전을 `law-prec-v3`에서 `law-prec-v4`로 올리고 내부 재파싱 배치를 실행했습니다.

```mermaid
sequenceDiagram
    autonumber
    actor Admin as 관리자 / 정기 배치
    participant DB as PostgreSQL (raw_judgments)
    participant Parser as JudgmentParser (v4)
    participant Core as judgments (도메인 엔티티)
    Admin->>DB: WHERE parser_version < 'law-prec-v4' 원문 조회
    DB-->>Parser: 저장되어 있던 불변 원본 JSON 전달
    Note over Parser: 1. 단기 연호 서기 변환<br/>2. 법원 약칭 고법/지법 해소<br/>3. 숫자 경계 정규식 대조
    Parser->>Core: 정규화 완료된 깔끔한 도메인 엔티티 갱신
    Core-->>Admin: 외부 API 쿼터 소모 0건으로 전체 재파싱 완료
```

외부 API를 단 1회도 재호출하지 않고, 로컬 DB 트랜잭션만으로 단기 선고일 판례와 고법 약칭 판례 1,200여 건의 보류 상태를 일괄 해결하고 클린 데이터로 복구할 수 있었습니다.

---

## 정리 및 실무 체크리스트

공공 데이터 파이프라인은 단순히 HTTP 클라이언트로 JSON을 역직렬화하는 수준으로 끝나지 않습니다. 1961년 단기 연호 폐지 같은 도메인 역사, 대칭적인 법원명 정규화, 그리고 숫자 경계를 지키는 정규식이 맞물려야 대량 적재 중 데이터 오염을 막을 수 있습니다.

> **운영 함정: 반복 루프 내 정규식 컴파일과 탐욕적 수량자(ReDoS)**  
> 수만 건을 재파싱하는 배치에서 `Regex(...)`를 레코드마다 새로 생성하면 불필요한 패턴 컴파일 오버헤드가 누적되므로, 고정 패턴은 `companion object` 상수로 컴파일해 재사용해야 합니다. 또한 `^(.*(?:법원|지원))`처럼 긴 본문에 `.*`를 적용할 때는 입력 길이를 먼저 제한하거나 비탐욕(`.*?`)·단일 라인 헤더로 범위를 좁혀 예기치 않은 백트래킹 지연을 예방해야 합니다.
{: .prompt-warning }

### 프로덕션 배포 전 체크리스트

- [ ] **역사적 날짜 경계 검증**: 단기 환산 연도의 유효 상한(`<= 1961`)을 강제하고, `00010101` 같은 미상 자리표시값은 `null`로 안전하게 매핑했는가?
- [ ] **목록-본문 대칭 정규화**: 목록 API 메타데이터와 본문 추출 결과 양쪽에 동일한 `courtName()` 정규화 함수를 적용한 뒤 대조하는가?
- [ ] **명시적 숫자 경계 정규식**: 사건번호 같은 숫자 식별자 비교에서 단순 `contains`를 제거하고 `(?<!\d)${Regex.escape(case)}(?!\d)` 패턴으로 교체했는가?
- [ ] **버전 관리형 불변 원문 보관**: 원문 JSON과 `parser_version`을 함께 저장해 정규화 규칙이 바뀔 때 외부 API 재호출 없이 로컬에서 재파싱할 수 있는가?

### 참고 자료

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/util/regex/Pattern.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/time/LocalDate.html" %}

- [대한민국 법률 제775호: 연호에 관한 법률 (국가법령정보센터)](https://www.law.go.kr/LSW/lsInfoP.do?lsiSeq=5489)

