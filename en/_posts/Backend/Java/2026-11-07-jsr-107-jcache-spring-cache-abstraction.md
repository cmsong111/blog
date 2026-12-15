---
title: "JSR-107 JCache API internals and Spring Cache integration"
description: "Compare JSR-107 JCache internals with Spring Cache, connect Caffeine, Ehcache, and Redisson, and avoid 2-tier consistency, serialization, and TTL traps."
date: 2026-11-07 09:00:00 +0900
tags: [java, jsr, caching, spring, redis]
alt_url: /posts/jsr-107-jcache-spring-cache-abstraction/
mermaid: true
---

> Spring Cache decides when an application method reads, writes, or evicts a cache, while JSR-107 (JCache) standardizes how the underlying cache engine manages lifecycle, expiration, atomic mutations, and JMX metrics. This post compares JCache internals with Spring's proxy layer, wires Caffeine, Ehcache 3, and Redisson in Spring Boot, and covers the consistency, serialization, and TTL traps that show up in 2-tier caches.

> The examples target **Spring Boot 3.x / Spring Framework 6.x, Java 17 or 21, and `javax.cache:cache-api:1.1.1`**. Because JSR-107 was never part of the Jakarta EE namespace transfer, modern Spring Boot applications still import `javax.cache.*` rather than `jakarta.cache.*`.
{: .prompt-info }

## 1. Why JSR-107 JCache exists alongside Spring Cache

Most backend services start with a simple local cache to take read pressure off the database. A single instance running Caffeine or Ehcache works well until horizontal scaling introduces stale reads across nodes. At that point, teams either move to a distributed cache like Redis or Hazelcast, or stack a local L1 cache in front of a shared L2 store. Without a shared interface, each cache vendor exposes its own way to create named caches, attach expiration rules, listen to eviction events, and publish metrics. Switching engines then ripples straight into configuration classes and service code.

Java solved database vendor lock-in with JDBC and ORM lock-in with JPA. **JSR-107 (JCache)** applies the same idea to caching. First proposed in 2001 and finalized in 2014 after years of negotiation among distributed cache vendors, its 1.1.1 maintenance release remains the standard contract today. Caffeine, Ehcache 3, Hazelcast, Infinispan, and Redisson all ship JSR-107 Service Provider Interface (SPI) implementations.

What trips up many Spring engineers is the boundary between **JSR-107 and Spring Cache**. They aren't competing tools so much as adjacent layers with different responsibilities. Spring Cache (`org.springframework.cache`) sits at the application boundary. Through declarative annotations like `@Cacheable` and `@CacheEvict` backed by AOP proxies, it decides which method call triggers a lookup, how the cache key is computed from arguments, and when entries should be cleared. JSR-107 sits one layer lower at the provider boundary. Its `CachingProvider`, `CacheManager`, `Cache`, `ExpiryPolicy`, and `EntryProcessor` contracts define how a cache store is initialized, how long entries live, how concurrent updates execute atomically, and how hit-rate statistics are exposed through JMX. In a Spring Boot application, you can pair Spring's annotations with a JSR-107 backend, use JSR-107 annotations end to end, or skip JCache altogether and talk to a native provider manager when you need vendor-specific features.

---

## 2. JCache core hierarchy, ExpiryPolicy, and EntryProcessor

JCache organizes cache access into a three-level hierarchy: `CachingProvider` creates `CacheManager`, and `CacheManager` owns named `Cache<K, V>` instances. Whether your service uses Spring's `JCacheCacheManager` adapter or calls `javax.cache` directly, every operation flows down this chain into the backing provider.

```mermaid
flowchart TD
    App["Application code<br/>(@Cacheable / @CacheResult)"] --> Spring["Spring Cache adapter<br/>(JCacheCacheManager)"]
    App -->|"Direct call"| API["JSR-107 standard API<br/>(javax.cache)"]
    Spring --> API
    API --> Provider["CachingProvider (SPI)"]
    Provider --> Manager["CacheManager (lifecycle)"]
    Manager --> Cache["Cache<K, V><br/>(ExpiryPolicy / EntryProcessor)"]
    Cache -.-> Impl["Provider<br/>(Caffeine / Ehcache 3 / Redisson)"]
```

**`CachingProvider`** discovers implementations on the classpath through Java's `ServiceLoader` mechanism (`META-INF/services/javax.cache.spi.CachingProvider`). Calling `Caching.getCachingProvider()` without arguments works only when a single provider JAR is present. As soon as a transitive dependency pulls in a second provider—for example, Caffeine's JCache adapter alongside Redisson—the no-arg lookup throws a `CacheException`. In production, always pin the provider's fully qualified class name.

**`CacheManager`** scopes a group of caches by `URI` and `ClassLoader`. It creates (`createCache`), retrieves (`getCache`), and destroys (`destroyCache`) named caches, and calling `close()` at shutdown releases thread pools, network sockets, and off-heap memory cleanly.

**`Cache<K, V>`** looks similar to `java.util.Map` on the surface, but its contract assumes network hops and serialization. Three behaviors matter immediately. First, both `null` keys and `null` values are forbidden; passing either throws a `NullPointerException`. Second, JSR-107 defaults to `storeByValue = true`, meaning the cache copies or serializes objects on every read and write so a caller can't mutate shared state inside the cache. Third, the interface includes `CacheLoaderWriter` hooks for read-through and write-through integration, plus `CacheEntryListener` callbacks for create, update, expire, and remove events.

Expiration rules live in **`ExpiryPolicy`**. JSR-107 ships four built-in policies: `CreatedExpiryPolicy` sets a fixed TTL from insertion time, `ModifiedExpiryPolicy` resets the timer on creation and updates, `AccessedExpiryPolicy` extends the TTL on every read as a sliding window, and `TouchedExpiryPolicy` extends it on both reads and writes. Each policy callback returns a `Duration`: `Duration.ZERO` expires the entry immediately, `Duration.ETERNAL` keeps it indefinitely, and returning `null` leaves the existing expiry timestamp untouched.

For concurrent updates, the standout primitive in JSR-107 is **`EntryProcessor<K, V, T>`**. A naive `get()`, modify in Java, and `put()` sequence invites lost updates under concurrent traffic and burns two network round trips on a distributed store. `Cache.invoke(key, entryProcessor)` ships the mutation logic to the lock or remote node that owns the key and runs it atomically.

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

When you run an `EntryProcessor` against a distributed cache cluster, the processor class must implement `Serializable` and exist on the remote server's classpath. Inside an in-process provider like Caffeine's JCache adapter, `process()` runs locally under the key's internal lock without serialization overhead, giving you atomic read-modify-write semantics without maintaining separate lock tables.

---

## 3. Spring Cache proxy internals versus JSR-107 annotations

Adding `@EnableCaching` to a Spring Boot configuration triggers `CachingConfigurationSelector`, which imports `ProxyCachingConfiguration` by default. That configuration registers three core beans: `AnnotationCacheOperationSource` parses `@Cacheable`, `@CachePut`, `@CacheEvict`, and `@Caching` metadata from your classes; `CacheInterceptor` (built on `CacheAspectSupport`) intercepts method calls, evaluates SpEL keys, and coordinates cache reads and writes; and `BeanFactoryCacheOperationSourceAdvisor` binds that interceptor to Spring's AOP proxy creation.

When `javax.cache:cache-api` is also on the classpath, `CachingConfigurationSelector` automatically registers a second configuration class: `ProxyJCacheConfiguration`. It wires `AnnotationJCacheOperationSource`, `JCacheInterceptor`, and `BeanFactoryJCacheOperationSourceAdvisor` so JSR-107 annotations (`@CacheResult`, `@CachePut`, `@CacheRemove`, `@CacheRemoveAll`) work through the same proxy infrastructure.

> Don't mix Spring Cache annotations (`@Cacheable`) and JSR-107 annotations (`@CacheResult`) on the same method. Both advisors attach independently to the proxy chain, which can cause duplicate lookups, conflicting keys, or unexpected writes on a single call. Pick one annotation family per codebase and stick to it.
{: .prompt-warning }

Although the two annotation sets look parallel, their runtime capabilities differ in ways that affect production reliability.

| Capability | Spring Cache | JSR-107 (JCache) | Practical difference |
| :--- | :--- | :--- | :--- |
| **Read and cache** | `@Cacheable` | `@CacheResult` | Spring supports `condition` and `unless` SpEL; JCache supports `exceptionCacheName` for negative caching |
| **Force update** | `@CachePut` | `@CachePut` | Spring caches the return value; JCache caches the parameter marked `@CacheValue` |
| **Single eviction** | `@CacheEvict` | `@CacheRemove` | JCache adds `evictFor` and `noEvictFor` to control eviction when specific exceptions occur |
| **Full clear** | `@CacheEvict(allEntries = true)` | `@CacheRemoveAll` | JCache separates full-cache wipes into a distinct annotation |
| **Class defaults** | `@CacheConfig` | `@CacheDefaults` | Shares default cache name and key generator across methods in a class |
| **Key selection** | `key = "#id + ':' + #locale"` (SpEL) | `@CacheKey` / `CacheKeyGenerator` | Spring composes nested properties cleanly; JCache relies on parameter markers or custom classes |
| **Stampede lock** | `sync = true` | Not in standard annotations | Spring collapses concurrent misses for the same key into one loader call |

The feature that tips the scale most often in Spring services is **`sync = true`**. When a hot product key expires under heavy traffic, dozens of threads hit a cache miss at once and hammer the database—a classic cache stampede. Setting `@Cacheable(cacheNames = "products", key = "#productId", sync = true)` instructs `CacheAspectSupport` to call `cache.get(key, valueLoader)` instead of separate `get` and `put` calls, letting one thread load the value while peers wait.

Under the hood, however, lock granularity depends entirely on the `Cache` adapter. Spring's native `CaffeineCache` delegates `get(key, valueLoader)` directly to Caffeine's `ConcurrentHashMap.compute` path, locking **per key** so misses on different IDs never block each other. By contrast, Spring's `JCacheCache` wrapper implements `get(key, valueLoader)` with `synchronized (this.cache)`, which serializes concurrent misses across the entire cache instance rather than per key. Remember too that `sync = true` can't be combined with `unless` or multiple cache names. If you need distributed stampede protection or Probabilistic Early Recomputation (PER) across multiple nodes, see [defending against cache stampede, penetration, and avalanche](/en/posts/cache-stampede-penetration-avalanche-defense/).

---

## 4. Wiring Caffeine, Ehcache 3, and Redisson providers in Spring Boot

When `spring-boot-starter-cache` and `javax.cache:cache-api` are present, Spring Boot's `JCacheCacheConfiguration` discovers the JCache provider, builds a `javax.cache.CacheManager`, and wraps it in Spring's `JCacheCacheManager`. Start by adding the JCache API and exactly one provider in `build.gradle.kts`.

```kotlin
// build.gradle.kts
dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-cache")
    implementation("org.springframework.boot:spring-boot-starter-actuator")

    // JSR-107 (JCache) standard API
    implementation("javax.cache:cache-api:1.1.1")

    // Option 1: In-process cache via Caffeine's JCache adapter
    implementation("com.github.ben-manes.caffeine:jcache:3.1.8")

    // Option 2: Multi-tier heap/off-heap/disk via Ehcache 3 (Jakarta classifier)
    // implementation("org.ehcache:ehcache:3.10.8:jakarta")

    // Option 3: Redis-backed distributed JCache via Redisson
    // implementation("org.redisson:redisson-spring-boot-starter:3.37.0")
}
```

Pin both the cache type and the provider class in `application.yml`. Even if you only intend to ship one provider, test dependencies or Redis starters often bring a second `CachingProvider` onto the classpath, which breaks auto-detection at startup.

```yaml
# src/main/resources/application.yml
spring:
  cache:
    type: jcache
    jcache:
      provider: com.github.benmanes.caffeine.jcache.spi.CaffeineCachingProvider
      # Ehcache 3: org.ehcache.jsr107.EhcacheCachingProvider
      # Redisson: org.redisson.jcache.JCachingProvider
      # config: classpath:ehcache.xml  # Point to a vendor config file when needed
```

Here's a gap in JSR-107 that catches teams off guard: **`MutableConfiguration` has no standard API for maximum entry count (`maximumSize`), memory budgets, or eviction algorithms (W-TinyLFU, LRU).** The spec standardizes *when* entries expire (`ExpiryPolicy`), not *which* entries get evicted when RAM runs low. For Caffeine JCache, you must pair `JCacheConfig` with a Typesafe Config file (`src/main/resources/application.conf`) setting `caffeine.jcache.default.policy.maximum.size = 10000`. For Ehcache 3, define `<heap>` and `<offheap>` limits in `ehcache.xml`. For Redisson, enforce `maxmemory` and `maxmemory-policy` on the Redis server itself.

To register caches programmatically and expose JMX/Micrometer metrics, declare a `JCacheManagerCustomizer` bean.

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
                .setStoreByValue(false)      // Avoid copying immutable DTOs in a local heap cache
                .setStatisticsEnabled(true); // Expose JMX MBeans for Actuator and Micrometer

            cacheManager.createCache(PRODUCT_CACHE, config);
        };
    }
}
```

Enabling `setStatisticsEnabled(true)` allows Spring Boot Actuator and Micrometer to automatically bind `cache_gets_total{result="hit|miss"}` metrics without extra instrumentation. Once the manager is wired, annotate your service methods with either JSR-107 annotations or Spring Cache annotations consistently.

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
            .orElseThrow(() -> new IllegalArgumentException("Product not found: " + productId));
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

Caching an immutable Java `record` like `ProductSnapshot` makes `setStoreByValue(false)` safe in a local cache: no caller can mutate a field on the returned reference and corrupt data for other threads. When writing tests, don't instantiate `new ProductService(...)` directly; verify hits, misses, and evictions through a Spring-managed proxy bean in `@SpringBootTest` or a sliced `@ContextConfiguration` test.

---

## 5. Designing 2-tier L1 and L2 caches for consistency, serialization, and TTL

A single cache tier eventually forces an uncomfortable trade-off. A local Caffeine cache answers in nanoseconds to microseconds, but every application pod holds a different snapshot and suffers a cold start on every deploy. A shared Redis or Redisson cache keeps nodes aligned, but hot keys quickly saturate network bandwidth and spend CPU cycles deserializing the same JSON payload thousands of times per second. That's why high-read services often adopt a **2-tier cache**: a short-lived L1 local heap cache backed by a longer-lived L2 distributed cache.

```mermaid
flowchart TD
    Req["Read request (productId)"] --> L1["L1 local cache (Caffeine)"]
    L1 -->|"Hit"| Res["Return immediately (no serialization)"]
    L1 -->|"Miss"| L2["L2 distributed cache (Redis / Redisson)"]
    L2 -->|"Hit"| FillL1["Populate L1 and return"]
    L2 -->|"Miss"| DB["Query DB and populate L2 + L1"]
    Write["Write request"] -->|"After DB commit: evict L2 + publish Pub/Sub"| Invalidate["Evict L1 on peer nodes"]
```

Stepping into a 2-tier design moves you beyond what a single JSR-107 or Spring `CacheManager` handles out of the box. Three operational problems demand explicit design.

**First, multi-node L1 invalidation.** When Node A updates a product price and evicts the key from L2 Redis, Node B's L1 heap still serves the old price. The standard remedy broadcasts the evicted key over Redis Pub/Sub so every peer clears its own L1 entry within milliseconds. Keep in mind that Redis Pub/Sub is fire-and-forget: if a node reconnects after a brief network blip, missed invalidation messages aren't replayed. Treat Pub/Sub as a latency optimization, not a guaranteed delivery queue, and enforce a **strictly shorter L1 TTL than L2 TTL** (for example, 30–120 seconds for L1 versus 10–30 minutes for L2) so stale entries always have a tight upper bound. For a full implementation of this pattern, see [building a Caffeine and Redis 2-tier cache with Pub/Sub invalidation](/en/posts/caffeine-redis-two-tier-cache-pubsub-invalidation/).

**Second, serialization and `storeByValue` mismatches.** Leaving JSR-107's default `storeByValue = true` on an L1 local cache forces deep copies or JDK serialization on every read and write, inflating allocation rates and GC pauses. Turn `storeByValue` off in L1 and store immutable DTOs. In L2, serialization is unavoidable, and relying on Java's default `Serializable` (`ObjectOutputStream`) creates brittle deployments—renaming a field or moving a package triggers `InvalidClassException` across rolling upgrades, and binary payloads are opaque in `redis-cli`. Use Jackson JSON (with an explicit versioned DTO wrapper) or Protobuf/Kryo with schema evolution rules instead.

**Third, compounding TTL traps.** Combining L1 and L2 stretches worst-case staleness to `L2 TTL + L1 TTL`: if Node B reads a key from L2 one second before L2 expires, Node B caches that value in L1 for a full L1 TTL window after L2 has already dropped it. Similarly, putting `AccessedExpiryPolicy` (sliding expiration) on a popular key keeps stale data alive indefinitely as long as traffic keeps arriving. Finally, when batch jobs warm thousands of keys with identical fixed TTLs, they expire in lockstep and trigger a cache avalanche; add ±10–20% random jitter to every TTL so expirations spread out smoothly.

---

## 6. Choosing between Spring Cache, JCache, and native APIs

Cache annotations spread across service classes quickly, so choosing the right abstraction layer upfront saves painful rewrites later. Match your setup to your framework footprint and engine requirements.

| Stack choice | Best fit | Strengths | Trade-offs |
| :--- | :--- | :--- | :--- |
| **Spring Cache annotations + native manager** (`CaffeineCacheManager`, `RedisCacheManager`) | Standard Spring Boot services | Per-key `sync = true` locking, direct control over `maximumSize`, `refreshAfterWrite`, and Redis codecs | Tied to Spring; configured separately from Hibernate 2nd-level cache |
| **Spring Cache annotations + `JCacheCacheManager`** (hybrid) | Spring Boot apps sharing Hibernate 2nd-level cache (`hibernate-jcache`) or requiring JMX JCache stats | Keeps SpEL, `condition`, and `unless` in service code while standardizing the backend | `JCacheCache` `sync = true` lock contention; size limits still need vendor config files |
| **JSR-107 annotations + `JCacheCacheManager`** | Shared domain modules targeting Quarkus, Micronaut, or Jakarta EE alongside Spring | Framework-portable annotations plus `exceptionCacheName` and `evictFor` | No SpEL keys; no `sync = true` stampede guard in standard annotations |
| **Native clients directly** (`Caffeine`, `RedissonClient`, `RedisTemplate`) | 2-tier caches, partial updates, Sorted Sets, Lua scripts, or distributed locks | Full access to engine features; zero AOP proxy surprises | Cache logic lives explicitly in code; requires disciplined repository boundaries |

**When you shouldn't use JSR-107 JCache:** If you're building a pure Spring Boot service with no plans to share domain modules with Jakarta EE or Quarkus, wrapping Caffeine or Redis inside a JCache adapter usually adds friction without paying rent. JSR-107 can't express `maximumSize`, weight-based eviction (`Weigher`), asynchronous background refresh (`refreshAfterWrite`), or `AsyncLoadingCache`. You end up maintaining a vendor-specific `application.conf` or `ehcache.xml` anyway, while paying for an extra adapter layer and losing per-key `sync = true` lock granularity in Spring's `JCacheCache`. Likewise, if your workload relies on Redis Sorted Sets for leaderboards, Hash field updates, or atomic Lua scripts, forcing those operations behind JCache's key-value contract works against the tool—wrap `StringRedisTemplate` or `RedissonClient` in a dedicated cache repository instead.

---

## 7. Production pitfalls and rollout checklist

Caching bugs rarely show up in isolated unit tests. They surface under concurrent traffic, database rollbacks, and rolling deployments. Watch out for these four failure modes before enabling a cache in production.

> **1. AOP self-invocation silently skips the cache.** Both Spring Cache and JSR-107 annotations default to `AdviceMode.PROXY`. If `ProductService.getDetail()` calls `this.findById(id)` on the same bean, the call bypasses the Spring proxy and hits the repository every time with zero warnings. Move cached reads into a separate component (`ProductCacheReader`), or evaluate `AdviceMode.ASPECTJ` weaving only if you already run AspectJ in your build.
{: .prompt-warning }

> **2. `@Transactional` and `@CacheEvict` / `@CachePut` ordering races.** Evicting a cache key *before* the database transaction commits opens a narrow window where a concurrent reader loads the pre-commit row and writes stale data straight back into the cache. Conversely, running `@CachePut` before commit leaves phantom data in the cache if the transaction rolls back. Wrap your manager in Spring's `TransactionAwareCacheManagerProxy` so cache writes and evictions defer until `afterCommit`, or trigger invalidation explicitly inside `TransactionSynchronizationManager.registerSynchronization()`.
{: .prompt-warning }

**3. `null` caching and cache penetration.** Repeated lookups for non-existent IDs bypass the cache on every request and hammer the database. Because JSR-107 `Cache` forbids `null` values, you need either a short-lived sentinel wrapper (`Optional` or a dedicated empty marker) or a clear understanding of Spring Cache's `allowNullValues = true` (which stores `NullValue.INSTANCE` internally). Keep negative-cache TTLs short—typically 10 to 30 seconds—so legitimate newly created records aren't hidden behind a stale miss.

**4. Unbounded local caches and rolling-deploy serialization breaks.** Creating a local cache through `MutableConfiguration` without a provider-specific size limit invites `OutOfMemoryError` whenever a high-cardinality parameter (search queries, user-scoped filters) feeds the cache key. On the distributed side, include an explicit version prefix in your cache keys (`v2:product:1001`) whenever you change DTO fields so rolling deploys never crash trying to deserialize payloads written by the previous release.

Before shipping a JCache or Spring Cache change to production, run through these five checks:

- **Explicit provider and size bounds:** Pin `spring.cache.jcache.provider` and verify every local cache defines a vendor-level `maximumSize` or `<heap>` limit.
- **Single annotation family and proxy tests:** Confirm no method mixes Spring and JCache annotations, and verify cache hits through a Spring-managed proxy bean in an integration test.
- **Post-commit invalidation:** Ensure cache evictions and updates execute after the database transaction commits, never before.
- **Immutability and codec discipline:** Use immutable DTOs (such as Java `record`s) whenever `storeByValue = false` is set on L1, and use schema-safe serialization with versioned key prefixes on L2.
- **Stampede, TTL, and metrics coverage:** Apply `sync = true` (or distributed locking/PER) on hot keys, add TTL jitter, keep `L1 TTL < L2 TTL` in 2-tier setups, and wire `cache_gets_total` hit/miss ratios into your monitoring dashboard.

### References

{% linkpreview "https://jcp.org/en/jsr/detail?id=107" %}

{% linkpreview "https://docs.spring.io/spring-framework/reference/integration/cache.html" %}

{% linkpreview "https://docs.spring.io/spring-boot/reference/io/caching.html" %}

{% linkpreview "https://github.com/ben-manes/caffeine/wiki/JCache" %}
