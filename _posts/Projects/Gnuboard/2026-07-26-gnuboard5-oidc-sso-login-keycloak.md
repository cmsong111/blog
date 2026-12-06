---
title: "그누보드5 OIDC 통합 로그인 플러그인 설계와 Keycloak PKCE 검증"
description: "그누보드5 v5.6.58에서 iss+sub 명시적 계정 연결, PKCE S256과 JWKS ID 토큰 검증, AES-256-GCM AAD 시크릿 암호화, RP-Initiated Logout을 Keycloak 26.8.2로 검증합니다."
date: 2026-07-26 20:00:00 +0900
tags: [oidc, sso, security, jwt, docker-compose]
alt_url: /en/posts/gnuboard5-oidc-sso-login-keycloak/
mermaid: true
---

> 기존 그누보드5(`v5.6.58`) 회원 권한과 세션을 유지한 채 사내 OIDC IdP 통합 로그인을 붙이려면 이메일 자동 매칭 대신 `iss`+`sub` 명시적 연결, PKCE·JWKS 검증, 암호화된 관리자 설정을 함께 설계해야 합니다. 커밋 `64c083440`의 플러그인 구현을 로컬 Docker Compose(PHP 8.5.13, MariaDB 11.8, Keycloak 26.8.2)와 `tests/oidc.php`로 검증한 결과와 운영 한계를 정리했습니다.

> 이 글의 코드 발췌와 실행 결과는 그누보드5 `v5.6.58`(공개 커밋 `64c083440`), `firebase/php-jwt v7.2.2`, Docker Compose(`php:8.5-apache-trixie`, `mariadb:11.8`, `quay.io/keycloak/keycloak:26.8.2`) 환경에서 확인했습니다.
{: .prompt-info }

## 기존 그누보드5 회원 체계에 OIDC SSO를 붙일 때 부딪히는 문제

[그누보드5 Docker Compose 개발환경 구성](/posts/gnuboard5-docker-compose-dev-container/)과 [게시판 첨부파일 S3 Presigned URL 다운로드 설계](/posts/gnuboard5-board-s3-presigned-download/)에 이어, 사내 포털이나 레거시 그누보드5에 Keycloak 같은 OIDC SSO를 연동할 때 가장 먼저 고민하게 되는 지점은 기존 회원(`g5_member`)과의 매핑 방식입니다.

단순 연동 예제에서는 외부 IdP가 내려준 `email` 클레임으로 `g5_member`를 조회해 `set_session('ss_mb_id', ...)`만 호출하는 경우가 많습니다. 하지만 이 방식에는 세 가지 실무 위험이 따릅니다. 첫째, 이메일은 IdP 쪽에서 변경되거나 미검증 상태일 수 있어 타인의 관리자·게시판 권한을 탈취하는 경로가 됩니다. 둘째, `bbs/login_check.php`가 수행하는 세션 ID 재발급(`session_regenerate_id(true)`), 회원 차단·탈퇴·이메일 인증 검사, 영카트 장바구니 복원 같은 공통 절차를 빠뜨리기 쉽습니다. 셋째, OIDC 연결을 해제하거나 설정을 비활성화해도 기존 SSO 세션이 그대로 남습니다.

| 방식 | 회원 식별 기준 | 기존 권한·세션 일관성 | 주요 트레이드오프 |
| :--- | :--- | :--- | :--- |
| 이메일 자동 매칭 + 세션 직접 대입 | `email` 클레임 | 낮음(공통 로그인 절차 누락 위험) | 이메일 변경·미검증 시 계정 탈취 가능 |
| OIDC 신규 자동 가입(JIT) | `iss` + `sub` | 기존 회원과 별도 계정 생성 | 기존 관리자·게시판 권한 승계 불가 |
| 명시적 계정 연결 + 공통 세션 재사용 | `iss` + `sub` (비밀번호 재확인 후 바인딩) | 높음(`g5_start_member_login_session` 공유) | 최초 1회 기존 회원의 연결 절차 필요 |

반대로 기존 회원이 없고 외부 IdP 계정으로 즉시 신규 가입(JIT Provisioning)만 허용해야 하거나, 여러 OIDC 공급자를 동시에 붙여야 하는 서비스라면 이 플러그인의 단일 공급자·명시적 연결 모델은 맞지 않습니다. 이 설계는 **이미 운영 중인 그누보드5 회원 등급과 게시판 권한을 안전하게 보존하면서 단일 사내 IdP를 연결하는 경우**에 초점을 맞춥니다.

## 단일 마이그레이션과 훅 기반 플러그인 구조

커밋 `64c083440`은 DB 변경을 `migrations/20261203_002_oidc_settings.sql` 한 파일로 묶어 신규 설치(`install/gnuboard5.sql`)와 기존 사이트 업그레이드(`adm/dbupgrade.php`) 모두 멱등하게 적용되도록 구성했습니다. `g5_config`에는 설정 JSON을 담는 `cf_oidc_settings text NULL` 컬럼을 추가하고, 계정 매핑용 `g5_oidc_identity` 테이블을 생성합니다.

```sql
CREATE TABLE `g5_oidc_identity` (
  `identity_id` bigint(20) unsigned NOT NULL AUTO_INCREMENT,
  `issuer` varbinary(255) NOT NULL,
  `subject` varbinary(255) NOT NULL,
  `mb_no` int(11) NOT NULL,
  `linked_at` datetime NOT NULL,
  PRIMARY KEY (`identity_id`),
  UNIQUE KEY `issuer_subject` (`issuer`,`subject`),
  UNIQUE KEY `issuer_member` (`issuer`,`mb_no`),
  KEY `member` (`mb_no`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_uca1400_ai_ci
```

`issuer`와 `subject`를 일반 `varchar`가 아닌 `varbinary(255)`로 선언한 이유는 OIDC 스펙에서 `sub`가 대소문자를 구분하는 불투명(opaque) 식별자이기 때문입니다. 대소문자 구분 없는(case-insensitive) 콜레이션에서 충돌이 나지 않도록 바이트 단위 정확 일치를 강제하고, `UNIQUE(issuer, subject)`와 `UNIQUE(issuer, mb_no)` 두 고유 키로 공급자당 1:1 바인딩을 DB 수준에서 보장합니다.

코어 파일 수정은 최소화하고 `extend/oidc.extend.php`에서 PHP 8.0 이상 환경일 때만 훅을 등록합니다.

```php
// extend/oidc.extend.php
if (PHP_VERSION_ID >= 80000) {
    require_once G5_PLUGIN_PATH . '/oidc/oidc.lib.php';

    if (g5_oidc_enabled()) {
        add_replace('social_login_buttons', 'g5_oidc_add_login_button', G5_HOOK_DEFAULT_PRIORITY, 2);
        add_event('member_login_tail', 'g5_oidc_render_login_button', G5_HOOK_DEFAULT_PRIORITY, 1);
        add_event('outlogin_provider_buttons', 'g5_oidc_render_login_button', G5_HOOK_DEFAULT_PRIORITY, 1);
        add_event('register_form_after', 'g5_oidc_account_button', G5_HOOK_DEFAULT_PRIORITY, 1);
        add_replace('member_logout_provider_url', 'g5_oidc_logout_url', G5_HOOK_DEFAULT_PRIORITY, 2);
    }

    if (get_session('ss_g5_oidc_session')) {
        add_event('common_header', 'g5_oidc_check_login_session');
    }

    add_event('member_leave', 'g5_oidc_member_leave', G5_HOOK_DEFAULT_PRIORITY, 1);
    add_event('member_delete_after', 'g5_oidc_member_delete', G5_HOOK_DEFAULT_PRIORITY, 1);
}
```

관리자 설정이 비활성화되어 있으면 로그인 버튼과 계정 관리 링크를 아예 렌더링하지 않습니다. 실제로 로컬 신규 설치 직후 `/bbs/login.php`를 조회했을 때 OIDC 버튼은 0건이었고, 관리자 화면에서 설정을 활성화한 뒤에야 하단에 `사내 통합인증 로그인` 버튼이 1건 노출되었습니다. 또한 회원 탈퇴(`member_leave`)와 관리자 삭제(`member_delete_after`) 훅은 OIDC 활성화 여부와 무관하게 항상 등록해 `g5_oidc_identity` 고아 행이 남지 않도록 정리합니다(두 탈퇴·삭제 훅은 코드 확인 기준이며, 별도 회원 삭제 실행은 생략했습니다).

![그누보드5 로그인 화면 하단에 표시된 사내 통합인증 로그인 버튼](/assets/images/2026-07-26/oidc-login-button.png)
_그림 1. 로컬 Docker Compose 격리 환경(`127.0.0.1:18080`)의 `/bbs/login.php`에서 OIDC 활성화 후 기본 열쇠 아이콘(`fa-key`)과 `사내 통합인증 로그인` 버튼이 렌더링된 화면_

## Authorization Code + PKCE와 ID 토큰·리다이렉트 검증

인증 흐름은 표준 Authorization Code + PKCE(`S256`)를 따르며, 브라우저를 거치는 모든 파라미터와 백채널 응답에 명시적 검증 계층을 둡니다.

```mermaid
sequenceDiagram
    participant Browser as 브라우저
    participant PHP as 그누보드5 (plugin/oidc)
    participant IdP as OIDC IdP (Keycloak)
    Browser->>PHP: GET /plugin/oidc/login.php
    PHP->>IdP: Discovery 조회 (Backchannel)
    PHP-->>Browser: 302 auth (state, nonce, S256)
    Browser->>IdP: 사용자 로그인
    IdP-->>Browser: 302 callback.php (code, state, iss)
    Browser->>PHP: GET /plugin/oidc/callback.php
    PHP->>IdP: 토큰 교환 + JWKS 조회 (Backchannel)
    PHP->>PHP: RS256 서명·7종 클레임·sub 매핑 검증
    PHP-->>Browser: 302 return_url (세션 재발급)
```

`g5_oidc_start()`는 요청마다 `random_bytes(32)`로 256비트 `state`, `nonce`, PKCE `verifier`를 생성해 600초 TTL과 함께 세션(`ss_g5_oidc_flow`)에 저장합니다. 콜백(`plugin/oidc/callback.php`)에서는 검증 직후 세션을 즉시 `unset`해 1회용으로 소비합니다. Discovery 단계(`G5OidcProvider::discover()`)에서는 메타데이터의 `issuer`가 설정값과 정확히 일치하는지, 그리고 IdP가 `RS256`, PKCE `S256`, `client_secret_basic`을 모두 지원하는지 먼저 확인합니다. Discovery에 `authorization_response_iss_parameter_supported: true`가 선언되어 있으면 콜백 쿼리의 `iss` 파라미터도 RFC 9207 규격대로 일치 검증해 Mix-Up 공격을 막습니다.

ID 토큰 검증은 `firebase/php-jwt v7.2.2`를 사용하되, 라이브러리에 JWKS를 그대로 넘기지 않고 `RSA` + `RS256` + `use=sig` + `key_ops=verify` 조건으로 키를 먼저 필터링합니다. 서명 검증 뒤에는 7가지 클레임 조건을 엄격하게 검사합니다.

```php
// plugin/oidc/provider.php (발췌)
$claims = JWT::decode($idToken, JWK::parseKeySet(array('keys' => $keys), 'RS256'));

if (($claims->iss ?? null) !== $this->issuer || (array) ($claims->aud ?? array()) !== array($this->clientId)
    || (property_exists($claims, 'azp') && $claims->azp !== $this->clientId)
    || !is_int($claims->exp ?? null) || !is_int($claims->iat ?? null)
    || $claims->iat > time() || $claims->iat >= $claims->exp || $claims->exp <= time()
    || !is_string($claims->nonce ?? null) || !hash_equals($nonce, $claims->nonce)
    || !is_string($claims->sub ?? null) || !preg_match('/\A[\x21-\x7e]{1,255}\z/', $claims->sub)) {
    throw new RuntimeException('Invalid OpenID Connect ID token claims');
}
```

로그인 후 복귀 경로(`url` 파라미터)를 처리하는 `g5_oidc_return_url()`은 HTML 엔티티 디코딩 후 최대 4회까지 `rawurldecode()`를 반복하면서 제어 문자, 백슬래시(`\`), 프로토콜 상대 URL(`//`), `user:pass@` 포함 URL, 콜백과 다른 origin(스킴·호스트·포트)을 모두 차단하고 사이트 홈(`G5_URL`)으로 되돌립니다. 덕분에 `%252f%252fother.example.test` 같은 이중 인코딩 Open Redirect도 안전하게 걸러집니다.

## 기존 회원 연결, 공통 로그인 세션, RP-Initiated Logout

미연결 외부 계정으로 SSO 로그인을 시도하면 신규 회원을 만들지 않고 `HTTP 403`으로 차단합니다. 기존 회원이 자기 계정을 연결하려면 로그인 상태에서 `/plugin/oidc/account.php`로 들어가 CSRF 토큰과 로컬 비밀번호를 다시 확인해야 합니다. 비밀번호가 틀리면 `HTTP 403`을 반환하고, 통과하면 `prompt=login` 파라미터를 붙여 IdP 재인증을 강제한 뒤 콜백에서 `g5_oidc_identity`에 바인딩합니다. 이미 다른 회원에게 연결된 외부 계정이면 DB 고유 제약에 걸려 `HTTP 409`로 거부됩니다.

SSO 로그인에 성공하면 `bbs/login_check.php`와 공통으로 추출한 `g5_start_member_login_session($mb, true)`를 호출해 세션을 재발급(`session_regenerate_id(true)`)하고, 영카트 환경이라면 `shop_restore_login_cart()`로 장바구니를 복원합니다(이번 실험은 일반 그누보드 설치 기준이라 장바구니 복원은 소스 확인 범위입니다). 동시에 세션에 `ss_g5_oidc_session`(`member_no`, `issuer`, `client_id`, `identity_id`, `logout_endpoint`)을 기록합니다.

이후 모든 요청의 `common_header` 훅에서 실행되는 `g5_oidc_check_login_session()`이 OIDC 활성 상태, `issuer`/`client_id` 일치, `g5_oidc_member_allowed()`(차단·탈퇴·이메일 인증 여부), 그리고 `g5_oidc_identity.identity_id` 존재 여부를 매번 재확인합니다. 하나라도 어긋나면 즉시 세션을 파기하고 `/bbs/login.php`로 보냅니다.

실제 로컬 E2E 테스트에서도 이 흐름을 전 구간 확인했습니다.

- **미연결 SSO 차단**: Keycloak 로그인 후 콜백에서 `HTTP 403` 반환
- **명시적 계정 연결**: 오입력 비밀번호 `HTTP 403` → 정상 비밀번호 입력 시 `302`(`prompt=login`, `code_challenge_method=S256`) → `g5_oidc_identity` 행 생성(`mb_no=1`)
- **권한 유지 및 실시간 세션 파기**: SSO 로그인으로 `/adm/` 관리자 접근(`HTTP 200`) 확인 후, 다른 세션에서 `action=unlink`로 연결 해제(`g5_oidc_identity` 0건) → 기존 SSO 세션의 다음 `GET /index.php` 요청이 즉시 `HTTP 302 Location: .../bbs/login.php`로 강제 종료

로그아웃은 `bbs/logout.php`의 `member_logout_provider_url` 훅으로 분기됩니다. 일반 로컬 로그인 세션은 기존처럼 사이트 홈(`HTTP 302 Location: http://127.0.0.1:18080`)으로만 이동하지만, OIDC 세션은 로컬 세션을 비운 뒤 Keycloak의 `end_session_endpoint`로 `client_id`와 same-origin 검증을 마친 `post_logout_redirect_uri`를 붙여 리다이렉트합니다(RP-Initiated Logout 1.0).

```http
HTTP/1.1 302 Found
Location: http://127.0.0.1:18081/realms/gnuboard-dev/protocol/openid-connect/logout?client_id=gnuboard&post_logout_redirect_uri=http%3A%2F%2F127.0.0.1%3A18080%2F
```

> 주의: 반대로 Keycloak 관리자 콘솔에서 먼저 세션을 강제 종료하거나 사용자를 차단한 경우에는 **Back-Channel Logout을 구현하지 않았으므로** 이미 발급된 그누보드 PHP 세션이 즉시 끊기지 않습니다. 그누보드 측 세션 만료 또는 회원 차단·연결 해제 시점에 종료된다는 경계를 운영 정책에 반영해야 합니다.
{: .prompt-warning }

## 관리자 OIDC 설정 암호화와 동시성·브랜딩 검증

OIDC 설정은 `G5_OIDC_ISSUER` 같은 환경변수를 의도적으로 무시하고, `adm/config_form.php`의 별도 폼(`#foidcconfig` → `adm/oidc_config_update.php`)에서 저장하는 `g5_config.cf_oidc_settings` JSON을 단일 진실 원천으로 삼습니다.

클라이언트 시크릿은 평문으로 저장하지 않고, 설치 시 생성되는 `G5_TOKEN_ENCRYPTION_KEY`에서 `HKDF-SHA256`으로 32바이트 키를 파생한 뒤 12바이트 랜덤 IV와 `AES-256-GCM`으로 암호화합니다. 이때 `issuer\0client_id\0discovery_url`을 AAD(Additional Authenticated Data)로 바인딩합니다.

```php
// plugin/oidc/settings.php (발췌)
function g5_oidc_secret_context($settings)
{
    $discovery = $settings['discovery_url'] ?: rtrim($settings['issuer'], '/') . '/.well-known/openid-configuration';
    return $settings['issuer'] . "\0" . $settings['client_id'] . "\0" . $discovery;
}

function g5_oidc_encrypt_secret($secret, $settings)
{
    $iv = random_bytes(12);
    $context = g5_oidc_secret_context($settings);
    $ciphertext = openssl_encrypt($secret, 'aes-256-gcm', g5_oidc_secret_key(), OPENSSL_RAW_DATA, $iv, $tag, $context);
    return base64_encode($iv . $tag . $ciphertext);
}
```

이 AAD 설계 덕분에 공급자 컨텍스트(`issuer`, `client_id`, `discovery_url`)가 같다면 관리자가 `display_name`이나 `logo_url`만 바꿀 때 시크릿 입력란을 비워 두어도 기존 암호문이 그대로 유지됩니다. 반대로 DB나 요청에서 `client_id`나 `issuer`가 바뀌면 AAD 불일치로 복호화가 즉시 실패해 시크릿을 다른 공급자 엔드포인트로 오용하는 실수를 원천 차단합니다. 저장 쿼리에는 이전 JSON의 SHA-256 해시(`revision`)와 `WHERE BINARY cf_oidc_settings <=> ...` 조건을 걸어(CAS), 두 관리자가 동시에 설정을 열었을 때 늦게 저장한 요청이 앞선 변경을 덮어쓰지 못하게 막습니다.

브랜딩 기능 역시 **파일 업로드가 아니라 `logo_url` 입력·검증 방식**으로 설계했습니다. `g5_oidc_valid_logo_url()`은 사이트 내 상대 경로(`/img/...`, 단 `//`와 `\` 차단) 또는 `user`/`pass`가 없는 `https://` URL만 허용하며, 비워 두면 기본 열쇠 아이콘(`fa-key`)과 `SSO`(또는 설정한 표시 이름)를 렌더링합니다.

실제 저장 직후 DB의 `cf_oidc_settings`를 조회하면 시크릿은 52바이트 바이너리(12B IV + 16B GCM 태그 + 24B 암호문)의 Base64 문자열로 기록되고, 이전 `revision`으로 재전송하면 `OIDC 설정이 변경되었습니다` 경고로 차단됩니다.

![그누보드5 관리자 기본환경설정의 OIDC 설정 화면](/assets/images/2026-07-26/oidc-admin-config.png)
_그림 2. 로컬 Docker Compose 격리 환경(`127.0.0.1:18080`)의 `adm/config_form.php#anc_cf_oidc` 화면. 표시 이름(`사내 통합인증`), 로고 URL 안내, Frontchannel/Backchannel URL, 그리고 저장 후 평문을 다시 노출하지 않는 클라이언트 시크릿 입력란_

## 로컬 Keycloak 이중 경로 구성과 회귀 테스트 검증

Docker Compose로 PHP 앱과 Keycloak을 함께 띄울 때 가장 자주 겪는 장애는 **브라우저 주소와 컨테이너 내부 주소의 불일치**입니다. 브라우저는 호스트의 `http://127.0.0.1:8081`로 로그인하지만, PHP 컨테이너 내부에서 `127.0.0.1:8081`을 호출하면 PHP 컨테이너 자기 자신을 가리켜 연결이 실패합니다. 반대로 Keycloak 주소를 `http://keycloak:8080`으로 고정하면 브라우저가 로그인 페이지에 접속하지 못합니다.

커밋 `64c083440`의 `compose.yaml`은 Keycloak `26.8.2`의 Hostname v2 옵션인 `KC_HOSTNAME_BACKCHANNEL_DYNAMIC: "true"`와 `--import-realm`으로 이 문제를 해결합니다.

```yaml
# compose.yaml (발췌)
keycloak:
  image: quay.io/keycloak/keycloak:26.8.2
  command: ["start-dev", "--import-realm"]
  environment:
    KC_HOSTNAME: "http://127.0.0.1:${GNUBOARD_KEYCLOAK_PORT:-8081}"
    KC_HOSTNAME_BACKCHANNEL_DYNAMIC: "true"
    KC_HEALTH_ENABLED: "true"
    GNUBOARD_DEV_URL: "http://127.0.0.1:${GNUBOARD_WEB_PORT:-8080}"
  ports:
    - "127.0.0.1:${GNUBOARD_KEYCLOAK_PORT:-8081}:8080"
```

실제로 `web` 컨테이너 내부에서 백채널 주소로 Discovery 문서를 조회해 보면, `issuer`와 브라우저 엔드포인트는 Frontchannel(`127.0.0.1`)을 유지한 채 `token_endpoint`와 `jwks_uri`만 Backchannel(`keycloak:8080`)로 분기됩니다(아래 출력은 포트 충돌 회피를 위해 `18081`로 격리 실행한 결과이며, 기본 Compose 포트는 `8081`입니다).

```json
{
  "issuer": "http://127.0.0.1:18081/realms/gnuboard-dev",
  "authorization_endpoint": "http://127.0.0.1:18081/realms/gnuboard-dev/protocol/openid-connect/auth",
  "token_endpoint": "http://keycloak:8080/realms/gnuboard-dev/protocol/openid-connect/token",
  "jwks_uri": "http://keycloak:8080/realms/gnuboard-dev/protocol/openid-connect/certs",
  "end_session_endpoint": "http://127.0.0.1:18081/realms/gnuboard-dev/protocol/openid-connect/logout",
  "authorization_response_iss_parameter_supported": true,
  "code_challenge_methods_supported": ["plain", "S256"]
}
```

`G5OidcProvider::validateUrl()`은 기본으로 HTTPS만 허용합니다. 로컬 개발용으로 `G5_OIDC_ALLOW_HTTP_DEV=1`을 켠 경우에도 루프백(`127.0.0.1`, `localhost`, `[::1]`)과 백채널 `keycloak:8080`에만 HTTP를 예외 허용합니다. 실험에서 해당 환경변수를 끄거나 `http://evil.example.test` 같은 외부 HTTP URL을 전달하자 모두 `OpenID Connect URLs require HTTPS` 예외로 차단되었습니다. 참고로 로컬 HTTP 개발환경에서는 실제 운영 HTTPS/TLS 인증서 검증(`g5_curl_tls_verify`)은 실행되지 않으므로, 운영 반영 시에는 `G5_OIDC_ALLOW_HTTP_DEV`를 반드시 제거해야 합니다.

회귀 테스트는 컨테이너에 사전 설치된 `/opt/gnuboard/oidc/vendor/autoload.php`를 사용해 명령 한 줄로 실행할 수 있습니다. 로컬 2048-bit RSA 키쌍으로 7종 변조 클레임(`iss`, 다중 `aud`, `azp`, 만료 `exp`, 미래 `iat`, 불일치 `nonce`, 256자 초과 `sub`), 타 RSA 키 서명 거부, 중첩 인코딩 Open Redirect, AES-256-GCM AAD 변조 거부, `logo_url` 검증, 환경변수 무시 동작을 모두 검사합니다.

```bash
$ docker compose exec -T web php tests/oidc.php
OIDC token, return URL and administrator settings tests passed
```

로컬 실험 중 한 가지 실무 팁도 확인했습니다. Keycloak `26.8.2`는 개발용 `sslRequired: "none"`에서도 세션 쿠키(`AUTH_SESSION_ID`, `KC_RESTART`)에 `Secure` 속성을 붙입니다. 일반 브라우저는 `http://127.0.0.1`을 잠재적 신뢰 출처로 취급해 쿠키를 정상 전송하지만, Python `urllib` 같은 비브라우저 HTTP 클라이언트로 자동화 테스트를 짤 때는 루프백 `Secure` 쿠키 전송 처리가 필요합니다.

운영 환경에 이 플러그인을 배포하기 전에 아래 5가지를 점검하면 안전합니다.

1. **HTTPS 강제 확인**: 운영 컨테이너·서버에 `G5_OIDC_ALLOW_HTTP_DEV` 환경변수가 설정되어 있지 않은지 확인하고, 모든 IdP·콜백·로그아웃 URL에 `https://`를 사용합니다.
2. **`G5_TOKEN_ENCRYPTION_KEY` 백업**: 이 키가 바뀌면 `cf_oidc_settings`에 암호화된 클라이언트 시크릿을 복호화할 수 없으므로 배포 환경에서 키를 안전하게 보관합니다.
3. **Keycloak 클라이언트 URI 동기화**: `.env`로 포트를 바꾸거나 운영 도메인으로 전환할 때 콜백 URL(`/plugin/oidc/callback.php`)과 로그아웃 복귀 URL을 IdP 설정과 동일하게 맞춥니다.
4. **로그아웃 경계 인지**: 그누보드 로그아웃은 RP-Initiated Logout으로 IdP까지 연동되지만, IdP 측 선행 로그아웃·차단은 Back-Channel Logout 미구현으로 즉시 반영되지 않음을 운영 정책에 명시합니다.
5. **회귀 테스트 통과**: PHP 버전이나 `firebase/php-jwt` 업데이트 후 `php tests/oidc.php`가 종료 코드 `0`으로 통과하는지 배포 파이프라인에서 확인합니다.

### 참고 자료

{% linkpreview "https://openid.net/specs/openid-connect-core-1_0.html" %}
{% linkpreview "https://www.rfc-editor.org/rfc/rfc9207" %}
{% linkpreview "https://www.keycloak.org/server/hostname" %}
{% linkpreview "https://openid.net/specs/openid-connect-rpinitiated-1_0.html" %}
