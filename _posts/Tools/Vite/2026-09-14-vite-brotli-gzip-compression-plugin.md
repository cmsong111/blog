---
title: "vite-plugin-compression을 활용한 프로덕션 Gzip 및 Brotli 사전 압축 파이프라인"
description: "Vite 빌드 단계에서 vite-plugin-compression을 활용하여 정적 에셋(.js, .css, .html)을 Gzip 및 Brotli로 미리 압축하고, 웹 서버(Nginx)의 정적 모듈과 연동하여 CPU 낭비 없이 최고 압축률로 서빙하는 아키텍처를 구축합니다."
date: 2026-09-14 12:00:00 +0900
tags: [vite, compression, performance, build-tools]
alt_url: /en/posts/vite-brotli-gzip-compression-plugin/
mermaid: true
---

> 웹 서버가 클라이언트 요청마다 텍스트 에셋을 실시간 압축(On-the-fly Compression)하면 트래픽 급증 구간에서 CPU 병목과 첫 바이트 수신 시간(TTFB) 지연이 함께 커집니다. 이 글에서는 Vite 빌드 파이프라인에 `vite-plugin-compression`을 연결해 `.gz`와 `.br` 파일을 미리 생성하고, Nginx의 `gzip_static`·`brotli_static` 모듈로 서빙하는 구조와 트레이드오프를 정리합니다.

---

## 1. 런타임 실시간 압축 vs 빌드 타임 사전 압축

웹 성능 최적화에서 Gzip과 Brotli는 HTML, CSS, JavaScript 같은 텍스트 자산의 전송량을 크게 줄여 주는 기본 수단입니다. 다만 압축 자체보다 **어느 계층에서, 어느 시점에 CPU를 쓸 것인가**가 인프라 비용과 응답 지연에 직접적인 차이를 만듭니다.

| 비교 항목 | 런타임 실시간 압축 (Nginx·CDN 동적 압축) | 빌드 타임 사전 압축 (`vite-plugin-compression`) |
| :--- | :--- | :--- |
| **압축 시점** | HTTP 요청 처리 또는 CDN 캐시 미스 시점마다 수행 | CI/CD 빌드 단계에서 해시된 파일당 단 한 번 수행 |
| **오리진 CPU 부하** | 동시 요청 증가 시 압축 연산으로 CPU 사용량 상승 | 온라인 인코딩 연산 없음 (디스크 I/O와 전송만 수행) |
| **적용 가능 압축 레벨** | 응답 지연을 막기 위해 낮은 레벨(Brotli 4~5 수준)로 타협 | 빌드 예산이 허용하면 높은 레벨(Brotli 11 등) 적용 가능 |
| **TTFB 영향** | 압축 연산과 버퍼링 시간만큼 초기 응답 지연 가능 | 원본 정적 파일 서빙과 동일한 속도로 즉시 스트리밍 |
| **적용 대상** | 동적 API 응답, SSR HTML, 요청마다 달라지는 콘텐츠 | 내용이 고정된 정적 빌드 산출물(`.js`, `.css`, `.svg`) |

사전 압축을 도입하면 웹 서버는 요청 헤더의 `Accept-Encoding`만 확인한 뒤 디스크에 준비된 `.br` 또는 `.gz` 파일을 그대로 스트리밍합니다. 트래픽이 몰리는 배포 직후에도 오리진 서버가 같은 번들을 반복 압축하느라 CPU를 낭비하지 않습니다.

### 언제 빌드 타임 사전 압축을 쓰지 말아야 하는가

모든 프로젝트에 빌드 타임 사전 압축이 정답은 아닙니다. 다음과 같은 환경에서는 오히려 복잡도와 빌드 시간만 늘어날 수 있습니다.

- **앞단 CDN이 엣지 압축과 캐싱을 전담하는 경우**: Cloudflare, CloudFront, Fastly 같은 매니지드 CDN은 오리진에서 받은 텍스트를 엣지에서 Brotli·Gzip으로 변환해 캐시합니다. 오리진에서 `.br` 파일을 미리 구워 올려도 CDN 설정에 따라 재압축되거나 `Accept-Encoding` 전달 정책 때문에 무시될 수 있으므로, 실제 사용자가 거치는 경로의 응답 헤더부터 확인해야 합니다.
- **이미 압축된 바이너리 비중이 큰 경우**: PNG, JPEG, WebP, AVIF, WOFF2, MP4 파일은 이미 포맷 자체에 압축이 적용되어 있습니다. 이런 파일을 다시 Gzip·Brotli로 감싸면 CPU와 디스크만 소비하고 용량은 거의 줄지 않거나 오히려 커집니다.
- **CI 빌드 시간과 아티팩트 저장 공간이 빠듯한 경우**: Brotli 최고 레벨(11)은 Gzip보다 훨씬 느립니다. 번들 파일이 수백 개에 달하는 모노레포라면 압축 단계가 빌드 시간을 눈에 띄게 늘리고, 원본·`.gz`·`.br` 세 벌을 함께 배포해야 하므로 스토리지와 전송 용량도 증가합니다.

---

## 2. 정적 사전 압축 서빙 아키텍처

브라우저는 요청 시 자신이 디코딩할 수 있는 인코딩 목록을 `Accept-Encoding: br, gzip` 형태로 보냅니다. Nginx는 요청된 URL과 파일 경로는 그대로 유지하면서, 디스크에 같은 이름의 `.br` 또는 `.gz` 파일이 있는지 순서대로 확인해 가장 효율적인 파일을 선택합니다.

```mermaid
flowchart TD
    Client["브라우저 (Accept-Encoding: br, gzip)"] --> Nginx["Nginx 정적 서빙"]
    Nginx --> Check{"사전 압축 파일 확인"}
    Check -->|"br 지원 + .br 존재"| ServeBr["index.js.br 서빙 (Content-Encoding: br)"]
    Check -->|"gzip 지원 + .gz 존재"| ServeGz["index.js.gz 서빙 (Content-Encoding: gzip)"]
    Check -->|"미지원 또는 파일 없음"| ServeRaw["index.js 원본 서빙"]
    ServeBr --> Done["Vary: Accept-Encoding 응답"]
    ServeGz --> Done
    ServeRaw --> Done
```

여기서 핵심은 **공개 URL과 `Content-Type`이 변하지 않는다는 점**입니다. 브라우저는 `/assets/index-D7a2.js`를 요청했고, 서버는 실제 본문만 `index-D7a2.js.br`에서 읽어 보내면서 응답 헤더에 `Content-Encoding: br`과 `Content-Type: application/javascript`를 함께 내려줍니다. 덕분에 프론트엔드 코드나 HTML `<script>` 태그를 수정할 필요가 전혀 없습니다.

---

## 3. `vite-plugin-compression` 설정

`vite-plugin-compression`을 사용하면 Vite 빌드 마지막 단계(`closeBundle`)에서 출력 디렉토리의 정적 파일을 순회하며 Gzip과 Brotli 사본을 자동으로 생성합니다.

### 3.1 플러그인 설치

```bash
# 터미널에서 패키지 설치
pnpm add -D vite-plugin-compression
```

### 3.2 `vite.config.ts` 파이프라인 구성

Brotli를 지원하는 최신 브라우저와 Gzip만 지원하는 구형 환경·사내 프록시를 모두 대응하려면 플러그인을 두 번 등록해 `.gz`와 `.br` 산출물을 함께 생성합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import compression from 'vite-plugin-compression';

export default defineConfig({
  plugins: [
    react(),

    // 1. Gzip 압축 파일 생성 (.gz)
    compression({
      algorithm: 'gzip',
      ext: '.gz',
      threshold: 1024, // 1kB 이상의 파일만 압축
      deleteOriginFile: false, // 원본 파일 유지 (구형 브라우저 fallback)
      verbose: true, // 빌드 콘솔에 압축 결과 출력
    }),

    // 2. Brotli 압축 파일 생성 (.br)
    compression({
      algorithm: 'brotliCompress',
      ext: '.br',
      threshold: 1024,
      deleteOriginFile: false,
      verbose: true,
    }),
  ],
  build: {
    reportCompressedSize: false, // 기본 압축 리포트는 비활성화하여 빌드 속도 개선
  },
});
```

각 옵션이 실무에서 갖는 의미는 다음과 같습니다.

- `threshold: 1024`: 1kB 미만의 작은 파일은 압축 헤더 오버헤드 때문에 용량 절감 효과가 미미하거나 오히려 커질 수 있어 제외합니다.
- `deleteOriginFile: false`: 압축을 지원하지 않는 클라이언트, 사내 보안 프록시, 혹은 `Accept-Encoding: identity`로 요청하는 헬스체크 도구가 원본 파일을 받을 수 있도록 반드시 `false`로 유지합니다.
- `build.reportCompressedSize: false`: Vite가 빌드 후 자체적으로 gzip 크기를 한 번 더 계산해 출력하는 과정을 생략해 중복 연산을 줄입니다.

---

## 4. Nginx 웹 서버 연동 설정

Vite가 생성한 `.gz`와 `.br` 파일을 Nginx가 런타임 압축 없이 디스크에서 바로 읽도록 `nginx.conf`를 구성합니다.

```nginx
# /etc/nginx/conf.d/default.conf
server {
    listen 80;
    server_name portal.namju.kim;
    root /usr/share/nginx/html;
    index index.html;

    # 1. 정적 사전 압축 모듈 활성화
    gzip_static on;     # .gz 파일이 존재하면 즉시 사용
    brotli_static on;   # .br 파일이 존재하면 즉시 사용 (ngx_brotli 필요)

    # 2. 캐시 및 헤더 설정
    location ~* \.(?:css|js|mjs|svg|woff2)$ {
        expires 1y;
        add_header Cache-Control "public, max-age=31536000, immutable";
        add_header Vary "Accept-Encoding";
        access_log off;
    }

    location / {
        try_files $uri $uri/ /index.html;
    }
}
```

> `brotli_static`을 활성화하려면 Nginx 바이너리에 `ngx_brotli` 모듈이 포함되어 있어야 합니다. 기본 공식 Nginx 이미지에는 `gzip_static`만 내장된 경우가 많으므로, 배포 전 `nginx -V`와 `nginx -t`로 모듈 로드 여부와 설정 문법을 반드시 검증해야 합니다.
{: .prompt-info }

> **캐시 오염 및 `immutable` 적용 주의**: `Vary: Accept-Encoding` 헤더가 빠지면 중간 프록시나 CDN이 Brotli로 압축된 응답을 단일 키로 캐시해 Gzip 전용 클라이언트에 그대로 내려주는 장애가 발생할 수 있습니다. 또한 `Cache-Control: immutable`과 1년 만료 정책은 파일명에 콘텐츠 해시가 포함된 빌드 에셋 디렉토리(`/assets/`)에만 한정해야 하며, 덮어쓰기 배포되는 정적 파일에 적용하면 사용자가 갱신된 파일을 받지 못합니다.
{: .prompt-warning }

---

## 5. 프로덕션 빌드 및 HTTP 서빙 검증

압축 파이프라인은 빌드 로그와 실제 HTTP 응답 헤더 두 단계를 모두 확인해야 설정 누락을 잡을 수 있습니다.

### 5.1 빌드 콘솔 압축률 확인

`pnpm build`를 실행해 Vite 빌드 파이프라인이 생성한 원본·`.gz`·`.br` 파일 크기를 비교합니다.

![vite-plugin-compression 빌드 산출물 압축 화면](/assets/images/2026-09-14/vite-compression-build-output-log.png)
_그림 1. Gzip 및 Brotli 사전 압축을 통해 원본 대비 최대 77.9% 용량이 절감된 빌드 콘솔 화면._

| 에셋 파일 | 원본 크기 | Gzip (`.gz`) | Brotli (`.br`) |
| :--- | :--- | :--- | :--- |
| `vendor-core-A1.js` | 284.10 kB | 78.20 kB (72.4% 절감) | 64.50 kB (77.3% 절감) |
| `index-D7a2.js` | 112.40 kB | 29.10 kB (74.1% 절감) | 24.80 kB (77.9% 절감) |

두 번들 모두 Brotli가 Gzip 대비 3.8~4.9%p 추가 절감 효과를 보였고, 원본 대비 전송량이 1/4 이하로 줄어들었습니다. 압축으로 전송 바이트를 줄이기 전에 [번들 시각화 분석으로 트리 쉐이킹 감사하기](/posts/vite-bundle-visualizer-tree-shaking-audit/)처럼 불필요한 의존성 자체를 먼저 제거하면 두 단계의 개선 폭이 깔끔하게 누적됩니다.

### 5.2 `curl` 명령을 통한 Brotli 서빙 검증

Nginx에 배포한 뒤 `Accept-Encoding: br, gzip` 헤더를 포함해 요청을 보내 실제 응답 헤더와 바이트 크기를 확인합니다.

![curl을 통한 Content-Encoding: br 응답 확인 콘솔](/assets/images/2026-09-14/curl-content-encoding-brotli-response.png)
_그림 2. `curl` 요청을 통해 서버가 사전 압축된 Brotli 파일(`Content-Encoding: br`)을 반환하는 확인 화면._

- `content-encoding: br`: Nginx가 사전 생성된 `index-D7a2.js.br` 파일을 인식해 그대로 전송했습니다.
- `vary: Accept-Encoding`: 프록시와 CDN이 클라이언트의 지원 인코딩별로 응답을 구분해 캐시하도록 지시합니다.
- `content-length: 25395`: 약 24.8 kB 크기만 네트워크로 전송되었습니다.

실무 배포 전에는 `Accept-Encoding: br, gzip`뿐 아니라 `Accept-Encoding: gzip` 단독 요청과 `Accept-Encoding: identity` 요청도 각각 보내 `.gz` 폴백과 원본 파일 응답이 정상 동작하는지 확인해야 합니다.

---

## 6. 운영 함정과 적용 체크리스트

빌드 타임 사전 압축은 프론트엔드 빌드와 웹 서버 설정이 맞물려 동작하기 때문에, 어느 한쪽의 규칙이 어긋나면 원본 파일이 그대로 나가거나 캐시 오염이 발생합니다. 배포 전 아래 항목을 순서대로 점검합니다.

- [ ] `deleteOriginFile: false`를 유지해 원본·`.gz`·`.br` 세 파일이 동일한 해시 버전으로 함께 배포되는지 확인했습니다.
- [ ] 운영 Nginx 바이너리에 `gzip_static`과 `ngx_brotli`(`brotli_static`) 모듈이 로드되어 있고 `nginx -t` 검증을 통과했습니다.
- [ ] `curl`로 `Accept-Encoding`을 `br, gzip`, `gzip`, `identity` 세 가지로 바꿔 요청해 `Content-Encoding`, `Vary: Accept-Encoding`, `Content-Length`가 기대대로 내려오는지 확인했습니다.
- [ ] `Cache-Control: immutable` 규칙이 콘텐츠 해시가 붙은 에셋 경로에만 적용되어 있고, 앞단 CDN이 오리진의 사전 압축 헤더를 덮어쓰지 않는지 확인했습니다.

{% linkpreview "https://github.com/vbenjs/vite-plugin-compression" %}

{% linkpreview "https://nginx.org/en/docs/http/ngx_http_gzip_static_module.html" %}
