---
title: "Alternatives to JWT with opaque tokens, PASETO, sessions, and BFF"
description: "Compare JWT alternatives including opaque tokens, PASETO v4, server sessions, and BFF with local revocation and size tests to pick the right auth model."
date: 2026-12-16 00:30:00 +0900
tags: [jwt, security, oauth2, redis, architecture]
alt_url: /posts/alternatives-to-jwt-opaque-paseto-session-bff/
mermaid: true
---

> No single drop-in token format fixes all four production limits of JWT: delayed revocation, plaintext payloads, header-driven algorithm negotiation, and browser XSS theft. Separate the alternatives into three layers—token format (opaque tokens and PASETO v4), state model (server sessions), and browser boundary (BFF)—then choose based on how your clients, revocation rules, and infrastructure actually behave.

> The local verification runs below used `Node.js v22.23.3`, `jose 6.3.1`, `jsonwebtoken 9.0.3`, and `paseto-ts 2.0.8`. The Spring Session and Redis configuration snippet is a reference setup based on the `Spring Session 4.2.0` documentation rather than a live Redis benchmark.
{: .prompt-info }

## 1. Four production limits of JWT and three layers of alternatives

JWT (RFC 7519) is the default starting point for many backend APIs. Resource servers verify signatures offline without hitting a database, and almost every OAuth 2.0 or OIDC provider supports it out of the box. In production, though, that stateless design collides with day-to-day security and operational requirements in four recurring ways.

First, **stateless JWTs can't be revoked immediately.** Once a server signs a token, any resource server holding the verification key accepts it until `exp` passes. If a user logs out, gets suspended, or loses an admin role, the previously issued access token keeps working. Most teams respond by adding a Redis blocklist or a token-version lookup on every request, which gives up the main benefit of going stateless. I covered that Redis workaround in [instant revocation for stateless JWTs with Redis token versions](/en/posts/stateless-jwt-instant-revocation-redis/).

Second, **header-driven algorithm negotiation (`alg`) keeps an attack surface open.** A JWT verifier reads the `alg` field from the untrusted JOSE header to decide how to check the signature. As RFC 8725 (JWT Best Current Practices) warns, failing to enforce an explicit algorithm allowlist—or mixing symmetric `HS256` secrets with asymmetric `RS256` public keys—opens the door to `alg: none` bypasses and key-confusion bugs. Current libraries block the worst defaults, but the protocol still forces verifiers to parse untrusted algorithm metadata first.

Third, **standard signed JWTs (JWS) expose their payload in plaintext.** The middle segment of `header.payload.signature` is just Base64url-encoded JSON. Anyone who intercepts the token can decode emails, roles, and internal IDs without holding the signing key. JWE (JSON Web Encryption) solves confidentiality, but its key-management complexity and header overhead make it rare in everyday API authentication.

Fourth, **storing tokens in browser storage exposes them to XSS.** If a single-page application keeps access or refresh tokens in `localStorage` or `sessionStorage`, a single XSS bug or compromised third-party script exfiltrates them. Adding Refresh Token Rotation (RTR) reduces the window, yet it introduces concurrent multi-tab refresh races. I broke down that race condition and its Redis Lua fix in [resolving JWT Refresh Token Rotation race conditions with Redis Lua scripts](/en/posts/jwt-refresh-token-rotation-race-condition/).

Most "alternatives to JWT" discussions go sideways because they lump opaque tokens, PASETO, server sessions, and BFF into one flat list and ask you to pick a single winner. Those four options operate at different layers of your architecture.

| Layer | Alternative | Primary problem solved | Remaining trade-off |
| :--- | :--- | :--- | :--- |
| **Token format & verification** | **PASETO v4** (`v4.local` / `v4.public`) | Removes `alg` negotiation; encrypts payloads by default in `v4.local` | Offline verification still can't revoke immediately; limited OIDC/IdP ecosystem support |
| **Token format & verification** | **Opaque token** (RFC 7662) | Zero plaintext leakage, fixed compact size, instant server-side revocation | Every protected API call needs an introspection or store lookup unless cached |
| **State storage model** | **Server-side session** (Spring Session + Redis) | Instant logout and role revocation with simple browser cookie lifecycle | Requires highly available session storage and explicit CSRF protection |
| **Browser boundary architecture** | **BFF** (RFC 10017) | Keeps OAuth 2.0 tokens completely out of browser JavaScript (mitigates XSS theft) | Adds a proxy layer; you still pick a token strategy between the BFF and downstream APIs |

Once you separate these layers, the design stops feeling like an all-or-nothing choice. Adopting a BFF doesn't mean banning JWTs everywhere; it means putting an `HttpOnly` session cookie between the browser and the BFF while choosing short-lived signed tokens or opaque tokens between the BFF and internal APIs.

## 2. How each alternative works under the hood

Each option moves the trust boundary and lookup cost to a different place. Here is how incoming requests flow across the three patterns before hitting a protected resource.

```mermaid
flowchart TD
    Client["Client (Browser / Mobile / API)"]
    Client -->|"Cookie (HttpOnly)"| BFF["BFF / Session App"]
    Client -->|"Bearer Opaque"| GW["API Gateway / Resource API"]
    Client -->|"Bearer PASETO or JWT"| StatelessAPI["Stateless Resource API"]

    BFF -->|"Session lookup"| Store["Session Store (Redis)"]
    BFF -->|"Inject internal Bearer"| InternalAPI["Downstream API"]
    GW -->|"POST /oauth/introspect"| IdP["Auth Server / Token Store"]
    StatelessAPI -->|"Offline crypto verify (0 hops)"| Done["Protected Resource"]
```

### Opaque tokens and RFC 7662 Token Introspection

An opaque token is a high-entropy random identifier with no embedded claims. Generating 32 bytes from a cryptographically secure random number generator (CSPRNG) and encoding it with Base64url produces a fixed 43-character string. Because no user data or expiration timestamp sits inside the token, leaking it reveals nothing about internal roles, and adding more permissions never bloats HTTP headers.

To validate the token, the resource server sends a `POST /oauth/introspect` request to the authorization server as defined in **RFC 7662**. The authorization server looks up the identifier in its backing store and returns `{"active": true, "sub": "...", "scope": "..."}` when valid, or `{"active": false}` once expired or revoked. Deleting the record on logout blocks the very next API request.

### PASETO v4 (`v4.local` and `v4.public`)

PASETO (Platform-Agnostic Security Tokens) keeps the stateless ergonomics of JWT while stripping out algorithm agility. Every token follows `version.purpose.payload[.footer]`, and version 4 locks each purpose to a single cryptographic suite.

- **`v4.local` (symmetric authenticated encryption)**: Encrypts and authenticates the payload using **XChaCha20** with a 24-byte nonce and **keyed BLAKE2b-MAC**. Many summaries mistakenly cite ChaCha20-Poly1305 here, but the official PASETO v4 specification (`Version4.md`) mandates XChaCha20 plus keyed BLAKE2b-MAC. Without the shared key, the payload is unreadable ciphertext.
- **`v4.public` (asymmetric digital signatures)**: Signs the payload using **Ed25519** only. Like a signed JWT, the payload stays Base64url-encoded plaintext so any service with the public key can verify and inspect it offline.

PASETO v4 also supports an **Implicit Assertion**—context data such as a tenant ID or service name that isn't carried inside the token string, yet must match during authentication tag or signature verification. If someone replays a valid token against another tenant or endpoint, verification fails immediately. Even so, offline PASETO verification still shares JWT's core stateless limit: revoking a token before expiration requires external state.

### Server-side sessions with Spring Session and Redis

For browser-driven web applications, server-side sessions remain the most direct model. The browser carries only an opaque session ID inside an `HttpOnly; Secure; SameSite=Lax` cookie, while the server stores the `SecurityContext` and user authorities in a central store like Redis.

In **Spring Session 4.2.0**, enabling `RedisIndexedSessionRepository` persists session attributes under Redis hashes (`spring:session:sessions:<sessionId>` under the default namespace) alongside a principal-name index. Deleting a session key (`DEL`) immediately invalidates that user across every application instance on the next request.

Because the local test machine had no running Redis instance, the YAML and Kotlin blocks below are a **reference configuration from the Spring Session 4.2.0 documentation**, not a benchmarked Redis deployment.

```yaml
# src/main/resources/application.yml (Spring Session 4.2.0 reference configuration)
spring:
  session:
    redis:
      namespace: app:session
      flush-mode: on_save
  data:
    redis:
      host: ${REDIS_HOST:localhost}
      port: 6379
server:
  servlet:
    session:
      timeout: 30m
      cookie:
        name: APP_SID
        http-only: true
        secure: true
        same-site: lax
```

```kotlin
// SessionSecurityConfig.kt (Spring Session 4.2.0 reference configuration)
@Configuration
@EnableRedisIndexedHttpSession(maxInactiveIntervalInSeconds = 1800)
class SessionSecurityConfig {

    @Bean
    fun securityFilterChain(http: HttpSecurity): SecurityFilterChain =
        http
            .sessionManagement { it.sessionCreationPolicy(SessionCreationPolicy.IF_REQUIRED) }
            .csrf { csrf ->
                csrf.csrfTokenRepository(CookieCsrfTokenRepository.withHttpOnlyFalse())
            }
            .build()
}
```

With this setup, calling `RedisIndexedSessionRepository.findByPrincipalName(username)` lets you revoke every active session for a compromised account in one sweep—without writing custom JWT blocklists or version tables.

### Backend for Frontend (BFF, RFC 10017)

Published by the IETF in August 2026, **RFC 10017 (BCP 212, OAuth 2.0 for Browser-Based Applications)** recommends keeping OAuth 2.0 access and refresh tokens out of the browser entirely by placing a same-origin BFF server in front of your APIs.

The browser authenticates with the BFF using an `HttpOnly; Secure; SameSite=Lax` session cookie. When the SPA requests `/bff/api/me`, the BFF looks up the user's OAuth 2.0 access token in its server-side session store, attaches `Authorization: Bearer <token>`, and proxies the call to the downstream API. Browser JavaScript never touches the raw token, and destroying the BFF session cuts off access immediately. Because the browser now sends cookies automatically, the BFF must enforce CSRF checks on every state-changing request (`POST`, `PUT`, `DELETE`). I walked through the full threat model and implementation details in [RFC 10017 SPA token security and the BFF pattern](/en/posts/rfc-10017-spa-token-security-bff-pattern/).

## 3. Side-by-side local tests with identical claims and logout flows

Comparing specs on paper leaves too much room for guesswork. I ran four local experiments on `Node.js v22.23.3` with `jose 6.3.1`, `jsonwebtoken 9.0.3`, and `paseto-ts 2.0.8` using the same user claims and the same `login -> protected API -> logout -> replay` sequence across all approaches.

![Terminal summary showing local Node.js test results for token size, tampering rejection, post-logout status codes, and BFF cookie/CSRF enforcement](/assets/images/2026-12-16/jwt-alternatives-experiment-summary.png)
_Figure 1. Summary output from local runs on `Node.js v22.23.3`, `jose 6.3.1`, and `paseto-ts 2.0.8` covering token size, tampering checks, post-logout API responses, and BFF cookie/CSRF enforcement._

### Test 1: Token byte size and plaintext visibility

I generated five token formats for the exact same logical claims (`sub: "user-1042"`, `email: "dev@example.com"`, `roles: ["ROLE_USER", "ROLE_BILLING"]`, 15-minute expiry) and checked whether plain Base64url decoding exposed the email and roles without any key.

```javascript
// c1-format-size.mjs (excerpt — jose 6.3.1, paseto-ts 2.0.8)
// nowSec/expSec: 15-min epoch seconds; pasetoClaims: same fields with RFC 3339 ISO iat/exp
const hsSecret = crypto.randomBytes(32);
const jwtHs256 = await new SignJWT({ sub: 'user-1042', email: 'dev@example.com', roles: ['ROLE_USER', 'ROLE_BILLING'] })
  .setProtectedHeader({ alg: 'HS256', typ: 'JWT' })
  .setIssuedAt(nowSec)
  .setExpirationTime(expSec)
  .sign(hsSecret);

const localKey = generateKeys('local');
const pasetoLocal = encrypt(localKey, pasetoClaims, { addIat: false, addExp: false });

const { secretKey: pasetoPriv } = generateKeys('public');
const pasetoPublic = sign(pasetoPriv, pasetoClaims, { addIat: false, addExp: false });

const opaqueToken = crypto.randomBytes(32).toString('base64url');
```

| Token format | Cryptographic primitive | Length (bytes) | Plaintext exposed via Base64url |
| :--- | :--- | ---: | :--- |
| **Opaque token (32B CSPRNG)** | Random 32-byte identifier | **43 B** | **No** (random bytes only) |
| **JWT (HS256)** | HMAC-SHA256 | **236 B** | **Yes** (`dev@example.com`, `ROLE_BILLING` readable) |
| **JWT (EdDSA)** | Ed25519 | **279 B** | **Yes** (`dev@example.com`, `ROLE_BILLING` readable) |
| **PASETO `v4.local`** | XChaCha20 + keyed BLAKE2b-MAC | **292 B** | **No** (authenticated ciphertext) |
| **PASETO `v4.public`** | Ed25519 | **293 B** | **Yes** (`dev@example.com`, `ROLE_BILLING` readable) |

```mermaid
xychart-beta
    title "Token size for identical user claims (Bytes)"
    x-axis ["Opaque", "JWT HS256", "JWT EdDSA", "v4.local", "v4.public"]
    y-axis "Size (Bytes)" 0 --> 320
    bar [43, 236, 279, 292, 293]
```

One spec detail jumped out during this run. JWT (RFC 7519) encodes `iat` and `exp` as integer Unix epochs (`NumericDate`), producing **116 bytes** of raw JSON. PASETO v4 (`paseto-ts@2.0.8`) requires RFC 3339 ISO timestamps (`2026-12-15T...Z`) for registered time claims, pushing the raw JSON to **148 bytes (+32 bytes)**. That accounts for why `PASETO v4.public` (293 B) ran 14 bytes longer than `JWT (EdDSA)` (279 B) despite using the same Ed25519 signature scheme. The opaque token stays flat at 43 bytes regardless of how many claims you attach on the server.

### Test 2: Algorithm confusion and tampering rejection

Next, I tested a forged `alg: none` JWT claiming `ROLE_ADMIN` against both a misconfigured and allowlisted verifier, and then ran six tampering checks against PASETO v4 (`v4.local` and `v4.public`).

```javascript
// c2-tamper-alg-confusion.mjs (excerpt — jsonwebtoken 9.0.3, jose 6.3.1, paseto-ts 2.0.8)
const forgedJwt =
  `${b64u({ alg: 'none', typ: 'JWT' })}.${b64u({ sub: 'user-1042', roles: ['ROLE_ADMIN'] })}.`;

// Vulnerable setup: missing secret (undefined) combined with 'none' in algorithms
jwt.verify(forgedJwt, undefined, { algorithms: ['HS256', 'none'] }); // -> accepted: true (ROLE_ADMIN)

// Hardened setup: explicit secret and algorithm allowlist
jwt.verify(forgedJwt, secretStr, { algorithms: ['HS256'] });          // -> JsonWebTokenError: jwt signature is required
await jwtVerify(forgedJwt, secretBytes, { algorithms: ['HS256'] });   // -> ERR_JOSE_ALG_NOT_ALLOWED

// PASETO v4: prefix swap (v4.local. -> v4.public.), 1-byte body flip, assertion mismatch
decrypt(localKey, prefixTampered, { assertion: 'tenant:acme:web' });  // -> PasetoTokenInvalid
decrypt(localKey, tamperedLocalBody, { assertion: 'tenant:acme:web' }); // -> PasetoDecryptionFailed
decrypt(localKey, validLocal, { assertion: 'tenant:other:web' });     // -> PasetoDecryptionFailed
```

One important nuance showed up here. Current `jsonwebtoken@9.0.3` already rejects `alg: none` by default when you pass a real secret or omit `algorithms`. Reproducing the bypass required two mistakes at once: a missing secret (`undefined`, like an unset environment variable) **and** `'none'` included in the `algorithms` option. Modern JWT libraries do a decent job defending themselves, yet the header-driven `alg` design still leaves room for misconfigurations, older dependencies, and custom parsers to fail open. PASETO v4 eliminated that entire branch: all six tampering cases (prefix swap, 1-byte flip, and implicit assertion mismatch across `v4.local` and `v4.public`) threw explicit exceptions (`PasetoTokenInvalid`, `PasetoDecryptionFailed`, `PasetoSignatureInvalid`).

### Test 3: Post-logout API status codes and lookup hops

For the third test, I spun up two local HTTP processes—an API server and a separate backing store / RFC 7662 introspection server—and executed `login (200) -> protected API (200) -> logout (200) -> replay protected API` for four strategies.

| Authentication mode | Before logout | Immediately after logout | Store / IdP lookups per API call |
| :--- | :---: | :---: | :---: |
| **JWT (HS256, stateless)** | `200 OK` | **`200 OK` (still accepted)** | **0** |
| **PASETO `v4.local` (stateless)** | `200 OK` | **`200 OK` (still accepted)** | **0** |
| **Opaque token + `/oauth/introspect`** | `200 OK` | **`401 Unauthorized` (`{"active":false}`)** | **1** |
| **Server session cookie + store** | `200 OK` | **`401 Unauthorized`** | **1** |

The takeaway is hard to miss: **switching from JWT to PASETO `v4.local` doesn't solve instant revocation.** Because both verify offline with zero network hops, a logged-out token keeps returning `200 OK` until expiration. Opaque tokens and server sessions both flipped to `401 Unauthorized` on the very next request—with `/oauth/introspect` returning `{"active":false}`—at the cost of exactly one network lookup per protected call.

> Because Docker and `redis-server` weren't running on the local machine, this test modeled the state store with a second local `node:http` process backed by an in-memory `Map`. It verifies hop count (0 vs. 1) and immediate `401` revocation, not production Redis network RTT or cluster failover latency.
{: .prompt-warning }

### Test 4: BFF cookie isolation, Bearer injection, and CSRF enforcement

Finally, I ran a local BFF proxy in front of a downstream resource API that only accepted `Authorization: Bearer` tokens:

1. **Cookie-only login**: `POST /bff/login` returned `Set-Cookie: bff_sid=<REDACTED>; HttpOnly; SameSite=Lax; Path=/` and omitted `access_token` from the JSON response body. (Because the test ran over local HTTP on `127.0.0.1`, `Secure` was omitted locally; production HTTPS deployments must always include `Secure`.)
2. **Server-side Bearer injection**: Sending only the session cookie to `GET /bff/api/me` caused the BFF to inject `Authorization: Bearer eyJ...` upstream and return `200 OK` from the downstream API.
3. **CSRF protection**: State-changing `POST /bff/api/orders` returned `403` when `X-CSRF-Token` was missing or mismatched, and `200 OK` only when it matched the session's CSRF token.
4. **Immediate revocation**: Calling `POST /bff/logout` and replaying the same cookie against `GET /bff/api/me` returned `401 Unauthorized` immediately.

## 4. Architecture decision matrix and hybrid patterns

Choosing between JWT and its alternatives comes down to four concrete axes: **client type** (browser SPA, native mobile, or M2M), **revocation strictness**, **service topology** (monolith, single-team microservices, or multi-vendor OAuth 2.0), and **ecosystem compatibility**.

| Scenario | Recommended approach | Why it fits | Operational cost to plan for |
| :--- | :--- | :--- | :--- |
| **Monolith or internal web app** | **Server session (Spring Session + Redis)** | Built-in instant logout and role revocation; zero refresh-token complexity | Redis high availability and CSRF handling |
| **Browser SPA with multiple backend APIs** | **BFF + short-lived internal JWT (or PASETO)** | Removes tokens from browser JS (RFC 10017) while keeping internal APIs stateless | Operating the BFF proxy, session store, and CSRF checks |
| **Native mobile app + internal microservices** | **Opaque token (edge) + Phantom Token (internal)** or **short JWT + RTR** | Keeps external tokens compact and revocable while internal services verify offline | Tuning gateway introspection cache TTL vs. revocation lag |
| **Internal M2M services under one team** | **PASETO `v4.local` / `v4.public`** | Removes `alg` confusion, encrypts payloads by default, binds context via `assertion` | Limited plug-and-play support in third-party IdPs and gateways |
| **Multi-vendor OAuth 2.0 / OIDC (Keycloak, Okta)** | **JWT (RFC 7519/8725) or Opaque + Introspection** | Standard JWKS key rotation and native API gateway integration | Handling post-logout token survival via short TTLs or Back-Channel Logout |

### Two hybrid patterns that scale cleanly

Larger systems rarely force a single token type across every hop. Splitting the external client boundary from the internal service boundary solves both problems at once.

The first is the **Phantom Token pattern**. Your authorization server issues a 43-byte **opaque token** to external clients (mobile apps or third-party consumers). When a request hits the API gateway, the gateway calls `/oauth/introspect`, validates the token, and exchanges it for a short-lived signed JWT (or PASETO) forwarded to internal microservices. External callers never see internal claims and get instant revocation, while dozens of downstream services avoid hammering the identity provider.

The second is **BFF plus internal tokens**. For browser SPAs, the browser-to-BFF hop uses an `HttpOnly; Secure; SameSite=Lax` cookie, while the BFF-to-API hop uses short-lived Bearer tokens (for example, a 5-minute TTL). If your environment also runs centralized OIDC SSO across multiple apps and needs logout events propagated to every BFF session store, pair this with [OIDC Single Logout and Back-Channel Logout in Keycloak](/en/posts/oidc-single-logout-back-channel-logout-keycloak/).

## 5. When not to use each alternative

Picking an alternative for the wrong topology creates more operational drag than sticking with JWT. Four anti-patterns show up repeatedly in production reviews.

**Don't bolt a JWT plus Redis blocklist onto a single-monolith web app.** Teams often pick JWT "just in case we split into microservices later," then end up building Redis blocklists, token-version tables, and RTR concurrency locks to get logout working. Once every request already queries Redis, you've lost statelessness while keeping all the token-refresh machinery. Spring Session + Redis gives you the same instant revocation with far less code.

**Don't force PASETO at a multi-vendor OAuth 2.0 or OIDC boundary.** Identity providers like Keycloak, Auth0, Okta, and AWS Cognito—along with most API gateway plugins—standardize on JWT (JWKS) and opaque tokens (RFC 7662). Pushing PASETO onto external partners forces custom verifier libraries and homegrown key-rotation workflows. Save PASETO for internal service boundaries where your own team controls both issuer and verifier.

**Don't wire uncached opaque introspection directly into high-traffic APIs.** As Test 3 showed, opaque validation adds one network hop to every protected request. If dozens of resource servers synchronously call `/oauth/introspect` at thousands of requests per second, the authorization server becomes your primary latency bottleneck and single point of failure. High-throughput opaque setups need a gateway-level short TTL cache (such as 10–30 seconds), direct Redis lookups, or push-based revocation events.

**Don't force BFF session cookies onto native mobile apps or M2M APIs.** The BFF cookie boundary relies on browser `HttpOnly` isolation and same-origin rules. Native mobile apps belong on OAuth 2.0 Authorization Code + PKCE (S256) backed by OS secure storage (iOS Keychain, Android Keystore), while server-to-server M2M calls belong on `client_credentials` or mTLS.

## 6. Adoption checklist and references

Before keeping JWT or migrating to one of these alternatives, walk through five concrete checks:

- [ ] **Define your revocation SLA**: Do logout, account suspension, and role changes need 0-second enforcement, or is a 5-minute access-token window acceptable? If you need 0-second revocation, rule out standalone stateless JWT and PASETO.
- [ ] **Audit browser exposure**: If a browser SPA is your main client, evaluate a same-origin BFF with `HttpOnly; Secure; SameSite=Lax` cookies before putting any Bearer token in JavaScript memory or storage.
- [ ] **Check payload confidentiality**: Do your tokens carry internal IDs, emails, or attributes that external callers shouldn't decode? If yes, pick opaque tokens or PASETO `v4.local` instead of plain JWS.
- [ ] **Verify IdP and gateway compatibility**: Confirm whether your identity provider and API gateway natively support JWKS, RFC 7662 introspection, or custom token verifiers before committing to PASETO.
- [ ] **Plan for store failures and CSRF**: When adopting server sessions, BFF, or opaque tokens, document Redis/IdP failover behavior and enforce CSRF validation on every cookie-authenticated state-changing endpoint.

### References

{% linkpreview "https://www.rfc-editor.org/rfc/rfc7519" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc8725" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc7662" %}

{% linkpreview "https://www.rfc-editor.org/rfc/rfc10017" %}

{% linkpreview "https://github.com/paseto-standard/paseto-spec/blob/master/docs/01-Protocol-Versions/Version4.md" %}

{% linkpreview "https://docs.spring.io/spring-session/reference/http-session.html" %}
