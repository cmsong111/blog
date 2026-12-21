---
title: "Comparing JWT claims across ChatGPT, Velog, and OKKY"
description: "Compare JWT headers and claims observed in three services, and use the differences to choose token lifetimes, refresh identifiers, and signing keys."
date: 2025-05-08 12:00:00 +0900
tags: [jwt, security, oauth2]
alt_url: /posts/jwt-payload-compare/
image:
  path: /assets/images/2025-05-07/jwt-thumbnail.png
  alt: Illustration accompanying the JWT payload comparison
---

> I decoded JWTs from ChatGPT, Velog, and OKKY to compare which claims their tokens carried. The differences gave me a better starting point for deciding what to include in a club project's access and refresh tokens.

> These are sample tokens observed in May 2025. Identifiers and personal values are synthetic or masked. The examples show headers and payloads only.
{: .prompt-info }

## Distinguish registered, public, and private claims

JWT calls the values in its payload claims. RFC 7519 describes three ways to name them. Registered claims have standard meanings, public claims use a collision-resistant name, and private claims are agreed by the parties exchanging the token. Registered names are optional at the JWT format level. An application or an authentication protocol can require specific ones. [RFC 7519](https://www.rfc-editor.org/rfc/rfc7519#section-4)

| Registered name | Meaning | Example |
| :--- | :--- | :--- |
| `iss` | Issuer | `https://velog.io` |
| `sub` | Subject | `access_token` in the Velog sample |
| `aud` | Intended audience | `https://api.example.com` |
| `exp` | Expiration time | `1747210103` |
| `nbf` | Earliest acceptable time | `1747210103` |
| `iat` | Issued-at time | `1747123703` |
| `jti` | JWT identifier | `123e4567-e89b-12d3-a456-426614174000` |

JWT date claims are NumericDate values in seconds since the Unix epoch. To avoid clashes between systems, register a public claim name or use a collision-resistant identifier such as a URI under a domain you control.

| Public claim | Example value |
| :--- | :--- |
| `https://example.com/profile` | `{ "email": "user@example.com", "email_verified": true }` |
| `https://example.com/auth` | `{ "user_id": "example-user" }` |

Private names can stay short when the issuer and consumer share a schema. `user_id` and `roles` are examples. Their meanings may differ if tokens from multiple issuers cross the same system boundary.

## ChatGPT access token

The header specifies RS256 and includes a key ID. The payload includes an issuer and audience, a subject, scoped permissions, and namespaced profile and authentication data. These are observations from one sample and may differ in other clients or issuance flows.

```json
{
  "alg": "RS256",
  "kid": "example-signing-key",
  "typ": "JWT"
}
```

```json
{
  "aud": [
    "https://api.openai.com/v1"
  ],
  "client_id": "example-client",
  "exp": 1748022144,
  "https://api.openai.com/auth": {
    "user_id": "example-user"
  },
  "https://api.openai.com/profile": {
    "email": "user@example.com",
    "email_verified": true
  },
  "iat": 1747158143,
  "iss": "https://auth.openai.com",
  "jti": "00000000-0000-4000-8000-000000000001",
  "nbf": 1747158143,
  "pwd_auth_time": 1743693952591,
  "scp": [
    "openid",
    "email",
    "profile",
    "offline_access",
    "model.request",
    "model.read",
    "organization.read",
    "organization.write"
  ],
  "session_id": "example-session",
  "sub": "google-oauth2|000000000000000"
}
```

A key ID helps a verifier choose among public keys it already trusts, such as keys published by a configured issuer via JWKS. The verifier still has to validate the signature and enforce the expected algorithm, issuer, audience, and time bounds for its application. A decoded claim by itself doesn't authenticate the caller. Grouping custom fields like `user_id` and `email` under `https://api.openai.com/...` namespaces also follows RFC 7519's collision-resistant naming guidance, so downstream services don't accidentally confuse them with claims from another identity provider.

## Velog access and refresh tokens

The access token uses HS256 with a short payload. The observed issuer is `velog.io`, and this sample uses `sub` to mark it as an access token rather than storing a user identifier there.

```json
{
  "alg": "HS256",
  "typ": "JWT"
}
```

```json
{
  "user_id": "00000000-0000-4000-8000-000000000002",
  "iat": 1747123703,
  "exp": 1747210103,
  "iss": "velog.io",
  "sub": "access_token"
}
```

The refresh sample uses the same signing algorithm. Its payload identifies the user, carries a separate `token_id`, and has an expiration far beyond that of the access token.

```json
{
  "alg": "HS256",
  "typ": "JWT"
}
```

```json
{
  "user_id": "00000000-0000-4000-8000-000000000002",
  "token_id": "00000000-0000-4000-8000-000000000003",
  "iat": 1746635394,
  "exp": 1749227394,
  "iss": "velog.io",
  "sub": "refresh_token"
}
```

Keeping the access payload limited to a UUID `user_id` keeps every HTTP `Authorization` header small and avoids exposing sequential account counts. Separating the refresh identifier (`token_id`) gives the backend a concrete handle for looking up or revoking a single device session if it maintains a server-side record. Its presence in the JWT doesn't prove how the service stores or revokes tokens, but it's the structural hook you need to support targeted logout or rotation.

## OKKY access and refresh tokens

The access token uses HS512. Its payload contains numeric user, avatar, and person identifiers alongside a `roles` claim, while omitting `iss` and `sub`.

```json
{
  "alg": "HS512"
}
```

```json
{
  "userId": 100000,
  "avatarId": 196433,
  "personId": 210147,
  "roles": "101",
  "iat": 1747206444,
  "exp": 1747210044
}
```

The refresh payload is smaller and carries a separate `tokenId`.

```json
{
  "alg": "HS512"
}
```

```json
{
  "tokenId": "00000000-0000-4000-8000-000000000004",
  "userId": 100000,
  "iat": 1747206444,
  "exp": 1749798444
}
```

Embedding `roles`, `avatarId`, and `personId` directly in the access token saves extra database queries on routine API calls. The flip side is staleness: if a user's role or avatar changes, the old claim stays valid until `exp` passes. And because a signed JWT payload can be Base64URL-decoded by anyone who holds it, internal identifiers—including sequential integers—are visible to the client. I keep sequential IDs and personal data out of payloads unless the consumer has a concrete reason to read them.

## Compare the sample designs

| Feature | ChatGPT | Velog | OKKY |
| :--- | :--- | :--- | :--- |
| Signing algorithm | RS256 | HS256 | HS512 |
| `kid` | Present | Absent | Absent |
| User identifier | `sub` plus namespaced claims | `user_id` UUID | Numeric `userId` |
| Permissions | `scp` array | Absent in the sample | `roles` |
| Token type | Access token from a separate issuance flow | `sub` distinguishes access and refresh in the samples | Refresh sample has `tokenId` |
| `iss` | Present | Present | Absent in the samples |

Comparing the three side by side highlights two practical trade-offs:

- **Symmetric HMAC vs. asymmetric RSA/ECDSA**: If a single monolith both issues and verifies tokens, `HS256` or `HS512` keeps configuration simple and verification fast. Once multiple services or an API gateway validate incoming tokens, sharing a symmetric secret turns every verifier into a potential token issuer. Asymmetric signing with `RS256` (or `ES256`) and a `kid` header lets you publish public keys and rotate signing keys without handing out the private key.
- **Claim richness vs. header bloat and staleness**: Carrying `scp`, `roles`, or profile fields inside the access token avoids a database read per request, but it inflates every HTTP request header and locks in stale permissions until `exp`. Keeping refresh tokens minimal—just a user identifier and a `token_id`—avoids repeating unnecessary data on long-lived credentials.

### When not to use stateless JWTs

Even with a clean claim schema, **stateless JWTs aren't always the right session mechanism**. If your application needs immediate server-side revocation—such as kicking out a compromised account, revoking admin privileges immediately, or enforcing single-device login—a purely stateless access token can't stop a valid signature before `exp`. Once you add a Redis token-version check or denylist on every request (see [instant stateless JWT revocation with Redis](/en/posts/stateless-jwt-instant-revocation-redis/)), you've already reintroduced server-side state on the hot path. For a single-domain web app where instant revocation matters most, standard HTTP-only server sessions are simpler and carry fewer edge cases.

> Signing a JWT protects integrity, not confidentiality. Anyone who can read the token can Base64URL-decode the header and payload, so never place secrets, sensitive personal data, or internal fields you don't want exposed into claims.
{: .prompt-warning }

## Decide what a verifier actually needs

ChatGPT's token structure scales best across independent resource servers because asymmetric keys, `kid`, and `scp` scopes let each service verify tokens without sharing signing secrets. From Velog and OKKY, the takeaway I wanted most for my club project was separating short-lived access tokens from minimal, individually revocable refresh tokens rather than simply stretching the access token's `exp`.

Before finalizing a JWT schema for a new service, I check these four items:

- [ ] **Short access lifetime with refresh rotation**: Is the access token `exp` short enough for your exposure window, paired with a refresh flow?
- [ ] **Individually revocable refresh tokens**: Does the refresh token carry a unique identifier (`jti` or `token_id`) backed by server-side state so a single session can be revoked?
- [ ] **Minimal, non-sensitive claims**: Are personal details, secrets, and sequential internal IDs excluded unless a verifier strictly needs them?
- [ ] **Asymmetric keys and `kid` for multi-service verification**: If more than one service verifies tokens, have you planned public-key verification and key rotation with `kid`?

The exact claims and their current values belong to each issuer. I use these observed shapes as concrete baselines when weighing trade-offs in my own designs.

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc7519" %}

{% linkpreview "https://datatracker.ietf.org/doc/html/rfc9700" %}
