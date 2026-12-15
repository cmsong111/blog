---
title: "JSR-107 JCache 표준 API와 Spring Cache 추상화 연동 구조"
description: "JSR-107(JCache) 핵심 계층과 EntryProcessor 동작 원리를 Spring Cache 추상화와 비교하고, Caffeine·Ehcache·Redisson 연동 및 2-Tier 캐시 정합성·직렬화·TTL 함정을 정리합니다."
date: 2026-11-07 09:00:00 +0900
tags: [java, jsr, caching, spring, redis]
alt_url: /en/posts/jsr-107-jcache-spring-cache-abstraction/
mermaid: true
---

> Spring Cache 추상화는 메서드에 캐시를 언제 적용할지 결정하고, JSR-107(JCache)은 캐시 저장소의 생명주기·만료·원자적 갱신·통계를 표준화합니다. 이 글에서는 두 계층의 내부 구조와 Caffeine·Ehcache 3·Redisson 연동 방식, 2-Tier 캐시 정합성·직렬화·TTL 함정을 정리합니다.

> 본 문서는 **Spring Boot 3.x / Spring Framework 6.x, Java 17·21, `javax.cache:cache-api:1.1.1`** 기준입니다. JSR-107은 Jakarta EE 네임스페이스 전환 대상이 아니므로 최신 환경에서도 `javax.cache.*` 패키지를 그대로 사용합니다.
{: .prompt-info }

## 1. 벤더 종속을 끊는 JSR-107 JCache의 등장 배경과 위치

단일 서버에서는 Caffeine이나 Ehcache 같은 로컬 캐시로 DB 부하를 쉽게 줄일 수 있습니다. 하지만 서버를 수평 확장하면 인스턴스 간 데이터 불일치 때문에 Redis나 Hazelcast 같은 분산 캐시로 전환하거나 L1/L2 다계층 구조를 도입하게 됩니다. 이때 캐시 엔진마다 생성·TTL·이벤트·통계 API가 제각각이면 엔진 교체만으로 설정과 서비스 코드 전반을 고쳐야 합니다.

JDBC가 DB 접근을, JPA가 ORM을 표준화했듯 **JSR-107(JCache)**은 캐시 저장소 API를 표준화한 스펙입니다. 2001년 제안되어 2014년 최종 확정되었고, 현재 1.1.1 유지보수 릴리스가 표준으로 쓰입니다. Caffeine, Ehcache 3, Hazelcast, Infinispan, Redisson 모두 JSR-107 프로바이더(SPI)를 제공합니다.

실무에서 자주 헷갈리는 지점은 **JSR-107과 Spring Cache 추상화의 역할 차이**입니다. Spring Cache(`org.springframework.cache`)는 `@Cacheable`·`@CacheEvict`와 AOP 프록시로 "어떤 메서드를 어떤 키로 캐싱하고 언제 비울지"라는 애플리케이션 흐름을 다룹니다. 반면 JSR-107은 `CachingProvider`, `CacheManager`, `Cache`, `ExpiryPolicy`, `EntryProcessor`로 "캐시 엔진의 생명주기·만료·원자적 갱신·JMX 통계를 어떻게 제공할지"를 규정합니다. Spring Boot에서는 Spring 어노테이션 뒤에 JCache 프로바이더를 붙일 수도 있고, 벤더 고유 기능이 필요하면 네이티브 `CacheManager`를 직접 선택할 수도 있습니다.

---

## 2. JSR-107 핵심 계층과 ExpiryPolicy·EntryProcessor 동작 원리

JCache는 `CachingProvider` → `CacheManager` → `Cache<K, V>` 3단 계층으로 동작합니다. Spring 어댑터를 통하든 직접 호출하든 모든 연산은 이 계층을 거쳐 하부 구현체로 전달됩니다.

```mermaid
flowchart TD
    App["애플리케이션 코드<br/>(@Cacheable / @CacheResult)"] --> Spring["Spring Cache 어댑터<br/>(JCacheCacheManager)"]
    App -->|"직접 호출"| API["JSR-107 표준 API<br/>(javax.cache)"]
    Spring --> API
    API --> Provider["CachingProvider (SPI)"]
    Provider --> Manager["CacheManager (생명주기 관리)"]
    Manager --> Cache["Cache<K, V><br/>(ExpiryPolicy / EntryProcessor)"]
    Cache -.-> Impl["구현체<br/>(Caffeine / Ehcache 3 / Redisson)"]
```

**`CachingProvider`**는 `ServiceLoader` SPI로 구현체를 찾아 `CacheManager`를 생성합니다. 프로바이더가 둘 이상이면 `Caching.getCachingProvider()`가 `CacheException`을 던지므로 운영에서는 구현체 FQCN을 명시해야 합니다. **`CacheManager`**는 `URI`·`ClassLoader` 단위로 캐시를 격리 관리하고 `close()`로 자원을 회수합니다.

**`Cache<K, V>`**는 `null` 키·값을 금지하며, 기본값 `storeByValue = true`로 객체를 복사·직렬화해 외부 변조를 막습니다. `CacheLoaderWriter`(Read/Write-Through)와 `CacheEntryListener` 이벤트 구독도 표준으로 제공합니다.

수명은 **`ExpiryPolicy`**가 제어합니다. 삽입 기준(`CreatedExpiryPolicy`), 수정 기준(`ModifiedExpiryPolicy`), 읽기 슬라이딩(`AccessedExpiryPolicy`), 읽기·쓰기 연장(`TouchedExpiryPolicy`) 네 가지가 기본이며, 콜백 반환값은 `Duration.ZERO`(즉시 만료)·`Duration.ETERNAL`(영구)·`null`(유지)을 뜻합니다.

동시성 제어의 핵심은 **`EntryProcessor<K, V, T>`**입니다. `get()` 후 `put()`하는 방식은 Lost Update를 유발하지만, `Cache.invoke(key, processor)`는 변경 로직을 해당 키의 락 위치(분산 캐시라면 원격 노드)로 보내 원자적으로 실행합니다.

```java
// src/main/java/com/example/cache/processor/InventoryDecrementProcessor.java
package com.example.cache.processor;

import java.io.Serializable;
import javax.cache.processor.EntryProcessor;
import javax.cache.processor.MutableEntry;

public class InventoryDecrementProcessor implements EntryProcessor<Long, Integer, Boolean>, Serializable {

    private final int quantity;

    public InventoryDecrementProcessor(int quantity) {
        this.quantity = quantity;
    }

    @Override
    public Boolean process(MutableEntry<Long, Integer> entry, Object... arguments) {
        if (!entry.exists()) {
            return false;
        }
        int current = entry.getValue();
        if (current < quantity) {
            return false;
        }
        entry.setValue(current - quantity);
        return true;
    }
}
```

분산 캐시에서 원격 실행하려면 `EntryProcessor`가 `Serializable`이어야 하고 서버 클래스패스에도 같은 클래스가 있어야 합니다. Caffeine JCache 같은 로컬 구현체에서는 직렬화 없이 해당 키의 내부 락 안에서 즉시 실행됩니다.

---

## 3. Spring Cache 추상화 내부 프록시 구조와 JSR-107 어노테이션 비교

`@EnableCaching`을 선언하면 `ProxyCachingConfiguration`이 `AnnotationCacheOperationSource`, `CacheInterceptor`(`CacheAspectSupport`), `BeanFactoryCacheOperationSourceAdvisor`를 등록해 AOP 프록시를 구성합니다. `javax.cache:cache-api`가 있으면 `ProxyJCacheConfiguration`이 함께 등록되어 `JCacheInterceptor`가 JSR-107 어노테이션까지 처리합니다.

> 한 메서드에 `@Cacheable`과 `@CacheResult`를 함께 붙이면 두 어드바이저가 독립 개입해 중복 조회나 의도치 않은 쓰기가 발생합니다. 팀 내에서 한쪽 체계로 통일해야 합니다.
{: .prompt-warning }

| 기능 | Spring Cache | JSR-107 | 핵심 차이 |
| :--- | :--- | :--- | :--- |
| **조회·저장** | `@Cacheable` | `@CacheResult` | Spring은 `condition`·`unless` / JCache는 `exceptionCacheName` |
| **강제 갱신** | `@CachePut` | `@CachePut` | Spring은 반환값 / JCache는 `@CacheValue` 파라미터 저장 |
| **단건 삭제** | `@CacheEvict` | `@CacheRemove` | JCache는 `evictFor`·`noEvictFor` 예외별 삭제 제어 |
| **전체 삭제** | `@CacheEvict(allEntries = true)` | `@CacheRemoveAll` | JCache는 별도 어노테이션으로 분리 |
| **공통 설정** | `@CacheConfig` | `@CacheDefaults` | 클래스 단위 캐시 이름·키 생성기 지정 |
| **키 지정** | SpEL (`#id + ':' + #locale`) | `@CacheKey` | Spring이 복합 키 표현에 유리 |
| **스탬피드 방어** | `sync = true` | 미지원 | 동일 키 동시 미스를 단일 로드로 직렬화 |

실무에서 가장 큰 차이는 **`sync = true`**입니다. 인기 키 만료 시 DB로 요청이 몰리는 캐시 스탬피드를 막기 위해 `cache.get(key, valueLoader)`로 첫 스레드만 로더를 실행합니다. 네이티브 `CaffeineCache`는 `ConcurrentHashMap.compute`로 **키 단위 락**을 잡지만, `JCacheCache`는 `synchronized (this.cache)`로 캐시 단위 경합이 생길 수 있고 `unless`와 병행할 수 없습니다. 분산 스탬피드와 PER 전략은 [캐시 스탬피드·관통·눈사태 방어 전략](/posts/cache-stampede-penetration-avalanche-defense/)에서 다뤘습니다.

---

## 4. Caffeine·Ehcache 3·Redisson 프로바이더 연동과 설정 구조

`spring-boot-starter-cache`와 `javax.cache:cache-api`가 있으면 `JCacheCacheConfiguration`이 `javax.cache.CacheManager`를 `JCacheCacheManager`로 감싸 자동 등록합니다. `build.gradle.kts`에 API와 구현체 하나를 선언합니다.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-cache")
    implementation("org.springframework.boot:spring-boot-starter-actuator")

    // JSR-107 (JCache) 표준 API
    implementation("javax.cache:cache-api:1.1.1")

    // 구현체 1: 로컬 고성능 캐시 (Caffeine JCache)
    implementation("com.github.ben-manes.caffeine:jcache:3.1.8")

    // 구현체 2: 힙/오프힙/디스크 계층 지원 (Ehcache 3 Jakarta)
    // implementation("org.ehcache:ehcache:3.10.8:jakarta")

    // 구현체 3: Redis 분산 JCache (Redisson)
    // implementation("org.redisson:redisson-spring-boot-starter:3.37.0")
}
```

`application.yml`에서는 `type: jcache`와 `provider`를 명시해 다중 프로바이더 충돌을 예방합니다.

```yaml
# src/main/resources/application.yml
spring:
  cache:
    type: jcache
    jcache:
      provider: com.github.benmanes.caffeine.jcache.spi.CaffeineCachingProvider
      # Ehcache 3: org.ehcache.jsr107.EhcacheCachingProvider
      # Redisson: org.redisson.jcache.JCachingProvider
      # config: classpath:ehcache.xml
```

주의할 점은 **JSR-107 `MutableConfiguration`에 `maximumSize`나 퇴거 정책(W-TinyLFU, LRU) 표준 API가 없다는 것**입니다. Caffeine JCache는 `application.conf`(Typesafe Config)에 `caffeine.jcache.default.policy.maximum.size = 10000`을 별도로 두어야 하고, Ehcache 3는 `ehcache.xml`의 `<heap>`·`<offheap>`을, Redisson은 Redis의 `maxmemory-policy`를 따로 설정해야 합니다.

프로그래밍 방식의 캐시 등록과 JMX 통계 활성화는 `JCacheManagerCustomizer`로 처리합니다.

```java
// src/main/java/com/example/cache/config/JCacheConfig.java
package com.example.cache.config;

import java.util.concurrent.TimeUnit;
import javax.cache.configuration.MutableConfiguration;
import javax.cache.expiry.CreatedExpiryPolicy;
import javax.cache.expiry.Duration;
import org.springframework.boot.autoconfigure.cache.JCacheManagerCustomizer;
import org.springframework.cache.annotation.EnableCaching;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration
@EnableCaching
public class JCacheConfig {

    public static final String PRODUCT_CACHE = "products";

    @Bean
    public JCacheManagerCustomizer productCacheCustomizer() {
        return cacheManager -> {
            if (cacheManager.getCache(PRODUCT_CACHE) != null) {
                return;
            }
            MutableConfiguration<Object, Object> config = new MutableConfiguration<>()
                .setExpiryPolicyFactory(
                    CreatedExpiryPolicy.factoryOf(new Duration(TimeUnit.MINUTES, 10))
                )
                .setStoreByValue(false)      // 로컬 캐시 불변 DTO 참조 저장
                .setStatisticsEnabled(true); // JMX/Actuator 메트릭 수집

            cacheManager.createCache(PRODUCT_CACHE, config);
        };
    }
}
```

`setStatisticsEnabled(true)`를 켜면 Actuator와 Micrometer가 `cache_gets_total{result="hit|miss"}` 메트릭을 자동 수집합니다. 서비스 계층에서는 불변 Java `record`(`ProductSnapshot`)를 반환해 `storeByValue = false` 환경에서의 객체 변조를 막습니다.

```java
// src/main/java/com/example/cache/service/ProductService.java
package com.example.cache.service;

import com.example.cache.config.JCacheConfig;
import com.example.cache.domain.ProductSnapshot;
import com.example.cache.repository.ProductRepository;
import javax.cache.annotation.CacheDefaults;
import javax.cache.annotation.CacheKey;
import javax.cache.annotation.CachePut;
import javax.cache.annotation.CacheRemove;
import javax.cache.annotation.CacheResult;
import javax.cache.annotation.CacheValue;
import org.springframework.stereotype.Service;

@Service
@CacheDefaults(cacheName = JCacheConfig.PRODUCT_CACHE)
public class ProductService {

    private final ProductRepository productRepository;

    public ProductService(ProductRepository productRepository) {
        this.productRepository = productRepository;
    }

    @CacheResult
    public ProductSnapshot findById(@CacheKey Long productId) {
        return productRepository.findById(productId)
            .map(ProductSnapshot::from)
            .orElseThrow(() -> new IllegalArgumentException("상품을 찾을 수 없습니다: " + productId));
    }

    @CachePut
    public void saveAndRefresh(@CacheKey Long productId, @CacheValue ProductSnapshot updated) {
        productRepository.save(updated.toEntity());
    }

    @CacheRemove
    public void deleteProduct(@CacheKey Long productId) {
        productRepository.deleteById(productId);
    }
}
```

테스트에서 `new ProductService(...)`로 직접 생성하면 AOP 프록시가 빠지므로, 캐시 히트와 키 생성 검증은 반드시 `@SpringBootTest` 등 컨텍스트가 관리하는 프록시 빈으로 수행해야 합니다.

---

## 5. 2-Tier(L1 로컬 + L2 분산) 캐시 정합성과 직렬화·TTL 설계

로컬 캐시만 쓰면 빠르지만 노드 간 데이터가 어긋나고, 분산 캐시만 쓰면 핫 키 조회가 네트워크와 직렬화 CPU를 포화시킵니다. 이를 절충하기 위해 JVM 힙의 **L1 로컬 캐시(Caffeine)** 뒤에 **L2 분산 캐시(Redis/Redisson)**를 두는 2-Tier 구조를 구성합니다.

```mermaid
flowchart TD
    Req["조회 요청 (productId)"] --> L1["L1 로컬 캐시 (Caffeine)"]
    L1 -->|"Hit"| Res["즉시 응답 (직렬화 없음)"]
    L1 -->|"Miss"| L2["L2 분산 캐시 (Redis / Redisson)"]
    L2 -->|"Hit"| FillL1["L1 채움 후 응답"]
    L2 -->|"Miss"| DB["DB 조회 후 L2·L1 순차 적재"]
    Write["수정 요청"] -->|"DB 커밋 후 L2 삭제 + Pub/Sub 발행"| Invalidate["다른 노드 L1 무효화"]
```

2-Tier에서는 단일 `CacheManager` 밖에서 세 가지를 직접 설계해야 합니다.

**1. 다중 노드 L1 정합성**: 노드 A가 DB와 L2를 갱신해도 노드 B의 L1에는 구 데이터가 남습니다. Redis Pub/Sub으로 무효화 키를 브로드캐스트하되, 유실 가능성에 대비해 **L1 TTL을 L2보다 훨씬 짧게(예: L1 30초~2분, L2 10분~30분)** 잡아 최대 스테일 시간을 제한합니다. 상세 구현은 [Caffeine과 Redis 2-Tier 캐시와 Pub/Sub 무효화 구조](/posts/caffeine-redis-two-tier-cache-pubsub-invalidation/)를 참고할 수 있습니다.

**2. 직렬화와 `storeByValue` 함정**: L1에 `storeByValue = true`를 두면 매 호출마다 깊은 복사가 일어나 GC 부담이 커지므로 불변 DTO + `false`를 씁니다. L2에서는 필드 변경 시 `InvalidClassException`이 나는 Java `Serializable` 대신 Jackson JSON(버전 DTO)이나 Protobuf/Kryo를 선택합니다.

**3. TTL 함정**: L2 만료 직전 L1이 값을 읽으면 총 스테일 시간은 `L2 TTL + L1 TTL`까지 늘어납니다. 인기 키에 `AccessedExpiryPolicy`를 쓰면 구 데이터가 영구 잔존할 수 있고, 배치 적재 시 동일 TTL은 눈사태를 부르므로 ±10~20% 랜덤 지터를 더합니다.

---

## 6. 상황별 선택 기준과 JCache를 도입하지 말아야 할 경우

캐시 추상화는 서비스 전역에 퍼지므로 초기 선택이 중요합니다.

| 구성 조합 | 적합한 상황 | 장점 | 한계 |
| :--- | :--- | :--- | :--- |
| **Spring + 네이티브 매니저** (`Caffeine`, `Redis`) | 일반 Spring Boot 서비스 | 키 단위 `sync = true`, `maximumSize`·`refreshAfterWrite` 제어 | Spring 종속, Hibernate 2차 캐시 별도 |
| **Spring + `JCacheCacheManager`** (절충형) | `hibernate-jcache` 공유·JMX 통계 필요 시 | SpEL·`condition` 유지 + 표준 백엔드 | `JCacheCache` 락 경합, 용량 파일 분리 |
| **JSR-107 + `JCacheCacheManager`** | Quarkus·Micronaut·Jakarta EE 모듈 공유 | 프레임워크 비종속, `exceptionCacheName` | SpEL·`sync = true` 미지원 |
| **네이티브 클라이언트 직접 호출** | 2-Tier, Sorted Set·Lua·분산 락 특화 | 엔진 기능 100% 활용, AOP 함정 없음 | 명시적 캐시 계층 관리 필요 |

**JSR-107 JCache를 도입하지 말아야 할 경우**도 분명합니다. 타 프레임워크 이식 계획 없는 순수 Spring Boot 서비스에서 Caffeine·Redis 위에 JCache를 얹으면 실익이 적습니다. JSR-107은 `maximumSize`·`Weigher`·`refreshAfterWrite`·`AsyncLoadingCache`를 표현하지 못해 결국 벤더 설정 파일을 따로 두면서 어댑터 오버헤드와 락 세분화 손실만 떠안게 됩니다. Redis Sorted Set·Hash·Lua가 핵심이라면 `RedisTemplate`이나 `RedissonClient`를 전용 리포지토리 뒤에 두는 편이 단순합니다.

---

## 7. 운영 함정과 실무 적용 체크리스트

로컬 단위 테스트를 통과한 캐시 코드도 운영 트래픽과 트랜잭션이 겹치면 조용히 깨집니다. 배포 전 아래 네 가지 함정을 반드시 점검합니다.

> **1. 내부 호출(Self-Invocation)**: 기본 프록시 모드에서 `this.findById(id)`를 호출하면 프록시를 우회해 캐시가 건너뛰어집니다. 캐시 메서드를 별도 빈(`ProductCacheReader`)으로 분리해야 합니다.
{: .prompt-warning }

> **2. `@Transactional`과 `@CacheEvict`·`@CachePut` 순서 경합**: DB 커밋 전 삭제하면 다른 스레드가 구 스냅샷으로 캐시를 재오염시키고, `@CachePut` 후 롤백되면 유령 데이터가 남습니다. `TransactionAwareCacheManagerProxy`나 `afterCommit` 콜백으로 커밋 이후에 캐시를 변경해야 합니다.
{: .prompt-warning }

**3. `null` 캐싱과 관통**: 존재하지 않는 ID 요청이 반복되면 DB로 직행합니다. JSR-107은 `null`을 금지하므로 빈 센티널을 짧은 TTL(10~30초)로 캐싱하거나 Spring의 `allowNullValues`를 의도에 맞게 제어합니다.

**4. 용량 상한 누락과 직렬화 충돌**: `MutableConfiguration`만 쓰고 `maximumSize`를 빠뜨리면 힙 OOM이 납니다. 분산 캐시 DTO 변경 시 키 버전 접두사(`v2:product:1001`)로 구 페이로드와 격리합니다.

실무 적용 전 다섯 항목을 최종 확인합니다.

- **프로바이더·용량 고정**: `spring.cache.jcache.provider`와 로컬 `maximumSize`·`<heap>`을 명시했는가?
- **어노테이션 통일·프록시 검증**: 혼용 없이 프록시 빈 통합 테스트로 히트를 확인했는가?
- **커밋 이후 무효화**: 쓰기 트랜잭션의 `afterCommit` 이후 캐시가 변경되는가?
- **불변성·직렬화 격리**: L1 `storeByValue = false`에 불변 DTO를, L2에 버전 키와 안전 코덱을 썼는가?
- **스탬피드·TTL·관측성**: 핫 키 동기화, TTL 지터, `L1 < L2` 규칙과 `cache_gets_total` 메트릭을 갖췄는가?

### 참고 자료

{% linkpreview "https://jcp.org/en/jsr/detail?id=107" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/integration/cache.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/io/caching.html" %}

{% linkpreview "https://github.com/ben-manes/caffeine/wiki/JCache" %}
