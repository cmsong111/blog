---
title: "그누보드5 게시판 첨부파일 S3 저장과 권한 기반 Presigned URL 다운로드 설계"
description: "그누보드5 v5.6.58에서 비공개 S3 첨부 저장, headObject 선검증 후 5분 Presigned URL 302 다운로드, 이미지 프록시와 GET_LOCK 참조 카운팅을 SeaweedFS로 검증합니다."
date: 2026-07-25 20:00:00 +0900
tags: [storage, security, architecture, docker-compose, concurrency]
alt_url: /en/posts/gnuboard5-board-s3-presigned-download/
mermaid: true
---

> 그누보드5(`v5.6.58`) 게시판 첨부파일을 비공개 S3 버킷으로 분리하면서도 비밀글 권한, 다운로드 포인트 차감, 기존 로컬 첨부 공존, 게시물 복사·삭제 동기화를 깨뜨리지 않는 플러그인 설계를 정리했습니다. 로컬 SeaweedFS 4.56과 PHP 8.5.13 Docker Compose 환경에서 업로드, 5분 Presigned URL 302 리다이렉트, 이미지 프록시, 참조 카운팅과 단위 테스트까지 검증한 결과와 운영 한계를 함께 다룹니다.

> 이 글의 모든 코드 발췌와 실행 결과는 그누보드5 `v5.6.58`(공개 커밋 `dc228c8f8`)과 Docker Compose(`php:8.5-apache-trixie`, `mariadb:11.8`, `chrislusf/seaweedfs:4.56`) 로컬 환경에서 확인했습니다.
{: .prompt-info }

## 로컬 data/file 첨부를 비공개 S3로 옮길 때 부딪히는 문제

[그누보드5 Docker Compose 개발환경 구성](/posts/gnuboard5-docker-compose-dev-container/)에서는 `gnuboard-data` Named Volume으로 `data/` 권한 문제를 격리했습니다. 하지만 웹 서버를 두 대 이상으로 늘리거나 컨테이너를 Stateless하게 운영하려면 `data/file/<bo_table>/`에 쌓이는 게시판 첨부파일을 공유 오브젝트 스토리지로 빼내야 합니다.

이때 S3 버킷을 퍼블릭으로 열어 직접 URL을 내려주는 흔한 방식은 그누보드5의 핵심 제약을 우회합니다. 비밀글이나 회원 등급 제한 게시판의 파일 주소가 노출되면 권한 검사 없이 누구나 받을 수 있고, 다운로드 포인트 차감과 `bf_download` 집계도 건너뛰게 됩니다. 반대로 버킷을 비공개로 잠그면 Docker 내부/외부 서명 엔드포인트 불일치(`SignatureDoesNotMatch`), 본문 이미지 미리보기, 게시물 복사·삭제 시 객체 정리 경합, 기존 로컬 첨부와의 공존을 모두 풀어야 합니다.

| 방식 | 비공개 게시판 권한·포인트 | 다중 인스턴스 확장 | 주요 트레이드오프 |
| :--- | :--- | :--- | :--- |
| 로컬 `data/file/` | PHP가 직접 검사·스트리밍 | 공유 디스크(NFS/EFS) 필요 | 인스턴스 간 디스크 결합, 백업 부담 |
| 퍼블릭 S3 버킷 | URL 노출 시 권한·포인트 우회 | 높음 | 비밀글·등급 제한 게시판 보호 불가 |
| 비공개 S3 + Presigned URL + 이미지 프록시 | 다운로드·이미지 모두 PHP 권한 선검증 | 높음 | 이중 엔드포인트, 참조 카운팅, 프록시 설계 필요 |

## 7개 훅 기반 무스키마 통합과 Fail-Closed 업로드

커밋 `dc228c8f8`은 코어 테이블 스키마를 건드리지 않고 기존 `g5_board_file.bf_storage`(`VARCHAR(50)`) 컬럼에 `'gnuboard_s3'`를 기록하는 방식을 택했습니다. `extend/board_s3.extend.php`가 코어 업로드·다운로드·이미지·공유·복사·삭제 지점에 7개 훅을 연결합니다.

```php
// extend/board_s3.extend.php
include_once G5_PLUGIN_PATH.'/board-s3/storage.php';

add_replace('store_board_attachment', 'g5_board_s3_upload', G5_HOOK_DEFAULT_PRIORITY, 4);
add_replace('board_attachment_download_url', 'g5_board_s3_download_url', G5_HOOK_DEFAULT_PRIORITY, 2);
add_replace('board_attachment_image_url', 'g5_board_s3_image_url', G5_HOOK_DEFAULT_PRIORITY, 3);
add_event('board_attachment_send_image', 'g5_board_s3_send_image', G5_HOOK_DEFAULT_PRIORITY, 1);
add_replace('board_attachment_shared', 'g5_board_s3_is_shared', G5_HOOK_DEFAULT_PRIORITY, 2);
add_replace('board_attachment_copy_record', 'g5_board_s3_copy_record', G5_HOOK_DEFAULT_PRIORITY, 3);
add_event('board_attachment_unlinked', 'g5_board_s3_remove', G5_HOOK_DEFAULT_PRIORITY, 1);
```

신규 첨부가 들어오면 `g5_board_s3_upload()`는 128비트 CSPRNG 난수로 `<bo_table>/<32hex>[.<ext>]` 상대 키를 만들고, 버킷에는 `<G5_TABLE_PREFIX>attachments/<상대 키>` 경로로 저장합니다. `IfNoneMatch: '*'` 조건부 쓰기를 함께 보내 같은 키가 이미 존재하면 덮어쓰지 않고 실패하도록 막습니다.

```php
// plugin/board-s3/storage.php (발췌)
$relative_key = $board['bo_table'].'/'.bin2hex($bytes);
$extension = strtolower(pathinfo($filename, PATHINFO_EXTENSION));
if (preg_match('/\A[a-z0-9]{1,12}\z/D', $extension)) $relative_key .= '.'.$extension;

g5_board_s3_client()->putObject(g5_board_s3_object($relative_key) + array(
    'SourceFile' => $tmp_file,
    'ContentType' => 'application/octet-stream',
    'IfNoneMatch' => '*',
));
return array('file' => $relative_key, 'storage' => 'gnuboard_s3');
```

`bbs/write_update.php`는 훅 반환값에 `'storage' => 'gnuboard_s3'`가 없거나 S3 업로드가 실패하면 로컬 `data/file/`로 떨어뜨리지 않고 업로드를 거부하는 **Fail-Closed** 정책을 적용합니다. 또한 글 수정으로 첨부를 교체할 때는 `UPDATE ... WHERE ... AND bf_file = '$old_file' AND bf_storage = '$old_storage'` 조건과 `get_sql_affected_rows() > 0`을 확인한 뒤에만 이전 객체를 언링크하고, DB 저장에 실패하면 방금 올린 새 S3 객체를 즉시 정리합니다.

로컬 SeaweedFS 4.56 환경에서 한글 파일명 텍스트(`테스트_첨부파일.txt`)와 PNG 이미지(`샘플_이미지.png`)를 업로드하자 `g5_board_file`에는 `bf_storage='gnuboard_s3'`, `bf_file='free/<32hex>.<ext>'`가 저장되었고 로컬 `data/file/free/`는 비어 있었습니다. 동일 키에 `IfNoneMatch: '*'`로 재업로드하면 SeaweedFS가 `HTTP 412 PreconditionFailed`를 반환했고, `s3` 컨테이너를 중지한 뒤 업로드하면 로컬 파일이나 DB 행 없이 `"실패해야할_파일.txt" 파일을 저장하지 못했습니다. 저장소 설정을 확인해 주십시오.` 오류로 차단되었습니다.

![SeaweedFS Admin UI의 gnuboard-dev 버킷에서 g5_attachments/free 경로 아래 32자리 16진수 난수 키로 저장된 객체 목록](/assets/images/2026-07-25/seaweedfs-admin-bucket.png)
_그림 1. 로컬 Docker Compose(`chrislusf/seaweedfs:4.56` `mini`) 환경의 SeaweedFS Admin UI(`viewer` 계정)에서 `gnuboard-dev/g5_attachments/free` 경로에 32자리 hex 난수 키로 저장된 첨부 객체 목록_

## 권한·headObject 선검증과 이중 엔드포인트 302 다운로드

다운로드는 `bbs/download.php`가 기존 그누보드 권한 검사를 모두 통과한 뒤에만 짧은 유효시간의 Presigned URL을 발급하고 `HTTP 302`로 넘깁니다.

```mermaid
sequenceDiagram
    participant Browser as 브라우저
    participant PHP as bbs/download.php
    participant S3 as S3 / SeaweedFS
    Browser->>PHP: GET download.php (세션·논스)
    PHP->>PHP: 열람·등급·논스 검증
    PHP->>S3: headObject (내부 엔드포인트)
    S3-->>PHP: 200 OK (존재 확인)
    PHP->>PHP: 공개 URL 서명 → 포인트 차감·횟수 증가
    PHP-->>Browser: 302 Found (no-store, no-referrer)
    Browser->>S3: GET Presigned URL (공개 엔드포인트)
    S3-->>Browser: 200 OK (attachment, octet-stream)
```

이 흐름에서 실무적으로 중요한 장치가 두 가지입니다.

첫째, **포인트 차감 전 `headObject` 선검증**입니다. `bbs/download.php`는 `insert_point()`와 `bf_download` 증가 이전에 `board_attachment_download_url` 훅을 호출하고, `g5_board_s3_download_url()`이 내부 엔드포인트로 `headObject`를 먼저 확인합니다. 실제 실험에서 버킷의 객체만 삭제한 뒤 다운로드를 요청하자 `첨부파일을 가져올 수 없습니다.` 오류로 중단되었고, 테스트 회원 포인트(`1080 → 1080`)와 `bf_download`(`0 → 0`)가 변하지 않았습니다.

둘째, **내부 API용과 브라우저 서명용 이중 엔드포인트 분리**입니다. Docker Compose에서 PHP 컨테이너는 `http://s3:8333`으로 통신하지만 호스트 브라우저는 `http://127.0.0.1:8333`으로 접속합니다. AWS Signature Version 4는 `Host` 헤더를 서명에 포함하므로 `http://s3:8333`으로 만든 서명 URL을 브라우저가 열면 `SignatureDoesNotMatch`가 납니다. `g5_board_s3_client($public)`은 `false`일 때 `G5_ATTACHMENT_S3_ENDPOINT`, `true`일 때 `G5_ATTACHMENT_S3_PUBLIC_ENDPOINT`를 사용해 클라이언트를 분리합니다.

```php
// plugin/board-s3/storage.php (발췌)
$object = g5_board_s3_object($file['bf_file']);
g5_board_s3_client()->headObject($object);
$client = g5_board_s3_client(true);
$filename = preg_replace('/[\x00-\x1f\x7f]/', '', $file['bf_source']);
$command = $client->getCommand('GetObject', $object + array(
    'ResponseContentDisposition' => "attachment; filename*=UTF-8''".rawurlencode($filename),
    'ResponseContentType' => 'application/octet-stream',
    'ResponseCacheControl' => 'private, no-store',
));
return (string)$client->createPresignedRequest($command, '+5 minutes')->getUri();
```

로컬 실험에서 한 가지 흥미로운 차이를 관찰했습니다. `putObject`에서 `ContentType`을 `application/octet-stream`으로 넣었더라도, SeaweedFS 4.56 `mini`에서 `headObject`를 조회하면 확장자에 따라 `text/plain; charset=utf-8`이나 `image/png`가 반환되었습니다. 그럼에도 Presigned URL에 `ResponseContentType: application/octet-stream`과 `ResponseContentDisposition`을 명시했기 때문에 브라우저가 실제로 받는 응답은 일관되게 강제 다운로드 헤더로 내려왔습니다. S3 호환 스토리지를 함께 쓸 때 `ResponseContentType` 지정이 필수인 이유입니다.

`bbs/download.php`는 서명 URL이 반환되면 `Cache-Control: private, no-store`, `Referrer-Policy: no-referrer`와 함께 `302`로 리다이렉트합니다. 로컬 테스트(포트 `18333` 격리 환경)에서 확인한 실제 응답 헤더는 다음과 같습니다(서명과 타임스탬프는 마스킹).

```http
HTTP/1.1 302 Found
Cache-Control: private, no-store
Referrer-Policy: no-referrer
Location: http://127.0.0.1:18333/gnuboard-dev/g5_attachments/free/6ccfdce180939cd7f6fec944d33c9c4c.txt?response-content-disposition=attachment%3B%20filename%2A%3DUTF-8%27%27%25ED%2585%258C%25EC%258A%25A4%25ED%258A%25B8_%25EC%25B2%25A8%25EB%25B6%2580%25ED%258C%258C%25EC%259D%25BC.txt&response-content-type=application%2Foctet-stream&response-cache-control=private%2C%20no-store&X-Amz-Content-Sha256=UNSIGNED-PAYLOAD&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=gnuboard-dev%2F<date>%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=<timestamp>&X-Amz-SignedHeaders=host&X-Amz-Expires=300&X-Amz-Signature=<redacted>
```

```http
HTTP/1.1 200 OK
Content-Type: application/octet-stream
Content-Disposition: attachment; filename*=UTF-8''%ED%85%8C%EC%8A%A4%ED%8A%B8_%EC%B2%A8%EB%B6%80%ED%8C%8C%EC%9D%BC.txt
Cache-Control: private, no-store
Content-Length: 78
```

비로그인 상태로 비밀글 다운로드를 요청하면 302 서명 URL 없이 차단되었습니다. 반면 기존 로컬 첨부파일(`bf_storage = ''`)은 `g5_board_s3_is_shared()`가 `false`를 반환하므로 같은 게시판 안에서도 `bbs/download.php`가 302 없이 `200 OK`로 직접 스트리밍하고, 삭제 시 `data/file/<bo_table>/`의 로컬 파일만 정리하며 신규 S3 첨부와 공존합니다.

## 비공개 이미지 미리보기와 동적 썸네일 프록시

첨부 이미지는 본문 미리보기와 갤러리 썸네일에 바로 표시되어야 하므로 다운로드처럼 일회성 302로만 처리하기 어렵습니다. 커밋 `dc228c8f8`은 `lib/common.lib.php`와 `lib/thumbnail.lib.php`에서 S3 이미지 URL을 버킷 주소가 아닌 `bbs/attachment_image.php?bo_table=...&wr_id=...&no=...`로 라우팅합니다.

```php
// bbs/attachment_image.php
http_response_code(404);
header('Cache-Control: private, no-store');
if (!g5_board_visible($board, true) || !g5_can_read_secret($board, $write)) exit;

$no = filter_input(INPUT_GET, 'no', FILTER_VALIDATE_INT, array('options' => array('min_range' => 0)));
if ($no === null || $no === false) exit;

$file = sql_fetch("SELECT * FROM {$g5['board_file_table']}
    WHERE bo_table = '$bo_table' AND wr_id = '".(int)$write['wr_id']."' AND bf_no = $no");
if (empty($file['bf_file'])) exit;

run_event('board_attachment_send_image', $file);
```

기본 응답 코드를 `404`로 두고 `g5_board_visible()`과 `g5_can_read_secret()`을 통과한 경우에만 `g5_board_s3_send_image()`가 `200 OK`로 전환합니다. 권한이 없거나 파일이 존재하지 않아도 동일하게 `404`와 빈 본문을 내려 존재 여부를 유추하기 어렵게 만듭니다.

`g5_board_s3_send_image()`는 안전장치 세 가지를 둡니다.

1. **보안 헤더 3종 강제**: 모든 이미지 응답에 `Cache-Control: private, no-store`, `X-Content-Type-Options: nosniff`, `Content-Security-Policy: default-src 'none'; sandbox`를 붙여 브라우저 MIME 스니핑과 스크립트 실행을 막습니다.
2. **GD 썸네일 픽셀·용량 상한과 임시 디렉터리 정리**: `width` 쿼리가 있고 BMP가 아니며 `bf_width * bf_height <= 16,000,000`(16MP) 및 `bf_filesize <= 16,000,000`(16MB) 이하일 때만 `0700` 임시 디렉터리에서 최대 `1600px` 썸네일을 생성하고 `finally` 블록에서 즉시 삭제합니다.
3. **64KB 스트리밍 폴백**: 원본 요청이거나 상한을 넘는 이미지는 `getObject(['@http' => ['stream' => true]])`로 64KB 청크 단위 스트리밍을 수행해 PHP 메모리 폭증을 피합니다.

로컬 검증에서 확인한 원본(`640x480`), 동적 썸네일(`width=300&height=200&crop=1`), 비로그인 비밀글 요청 결과는 다음과 같습니다. 응답 후 `/tmp/g5-attachment-*` 임시 디렉터리는 하나도 남지 않았습니다.

```text
Original image status=200, dims=640x480, bytes=5078
  Content-Type: image/png
  Cache-Control: private, no-store
  X-Content-Type-Options: nosniff
  Content-Security-Policy: default-src 'none'; sandbox

Thumbnail image status=200, dims=300x200, bytes=10960
  Content-Type: image/png
  Cache-Control: private, no-store
  X-Content-Type-Options: nosniff
  Content-Security-Policy: default-src 'none'; sandbox

Secret image (guest) status=404, Cache-Control=private, no-store, body_len=0
```

![그누보드5 자유게시판 글 상세 화면에서 bbs/attachment_image.php로 렌더링된 640x480 PNG 미리보기와 하단 첨부파일 목록 2건이 함께 표시된 상태](/assets/images/2026-07-25/gnuboard5-s3-post-view.png)
_그림 2. 로컬 Docker Compose 환경에서 비공개 SeaweedFS 버킷의 이미지가 `bbs/attachment_image.php` 프록시로 렌더링되고 하단 첨부파일 목록(`테스트_첨부파일.txt`, `샘플_이미지.png`)이 함께 표시된 화면_

## 공유 객체 참조 카운팅과 MariaDB GET_LOCK 직렬화

그누보드5는 게시물 복사·이동(`bbs/move_update.php`)과 게시판 복사(`adm/board_copy_update.php`) 기능을 기본 제공합니다. 복사할 때마다 S3 객체를 복제하면 대용량 파일에서 지연과 스토리지 비용이 늘어나므로, 이 플러그인은 `bf_file`과 `bf_storage = 'gnuboard_s3'`를 그대로 공유합니다.

대신 공유 객체를 삭제할 때 두 가지 문제가 생깁니다. 원본 글을 지웠는데 복사본이 아직 참조 중인 S3 객체를 지워버리면 복사본이 깨지고, 반대로 복사와 마지막 삭제가 동시에 겹치면 DB 행은 남았는데 S3 객체가 사라지는 경합이 발생합니다. 이를 막기 위해 `g5_board_s3_with_lock()`이 `g5s3:` + `sha256(G5_TABLE_PREFIX . ':' . bf_file)` 앞 56자 키로 MariaDB `GET_LOCK(..., 5)`를 획득해 복사와 삭제를 직렬화합니다.

```mermaid
flowchart TD
    Del["DB 행 DELETE 후 unlinked 이벤트"] --> Lock["GET_LOCK 획득 (5초 타임아웃)"]
    Lock --> Check{"g5_board_file 잔여 참조 0건?"}
    Check -->|"예 (마지막 참조)"| S3Del["S3 deleteObject 실행"]
    Check -->|"아니오 (복사본 존재)"| Keep["S3 객체 유지"]
    S3Del --> Unlock["RELEASE_LOCK 해제"]
    Keep --> Unlock
```

```php
// plugin/board-s3/storage.php (발췌)
function g5_board_s3_with_lock($file, $operation)
{
    $name = 'g5s3:'.substr(hash('sha256', G5_TABLE_PREFIX.':'.$file['bf_file']), 0, 56);
    $result = sql_fetch("SELECT GET_LOCK('$name', 5) AS acquired", false);
    if (empty($result['acquired'])) return false;
    try {
        return $operation();
    } finally {
        sql_query("DO RELEASE_LOCK('$name')", false);
    }
}
```

`g5_board_s3_copy_record()`는 락 안에서 원본 행이 아직 살아 있는지 재확인한 뒤 대상 행을 `INSERT`합니다. 반대로 `g5_board_s3_remove()`는 코어가 DB 행을 먼저 `DELETE`한 뒤 호출되며, 락 안에서 `SELECT 1 FROM g5_board_file WHERE bf_file = ... AND bf_storage = 'gnuboard_s3' LIMIT 1`이 비어 있을 때만 `deleteObject`를 실행합니다. 락 획득이나 삭제 호출이 실패하면 `[g5 board-s3] 객체 정리 필요: <bf_file>` 로그를 남겨 후속 배치가 고아 객체를 회수할 수 있게 합니다.

로컬 실험에서 `free` 게시판 글을 `notice`로 복사(`sw=copy`)하자 두 행이 같은 `bf_file` 키를 가리켰습니다. 원본 글을 삭제한 뒤에도 SeaweedFS 객체는 유지되어 복사본 다운로드(`302 → 200 OK`)가 성공했고, 마지막 참조인 복사본까지 삭제하자 S3 `headObject`가 `404 NotFound`를 반환하며 객체가 제거되었습니다. 게시물 이동(`sw=move`)에서도 원본 행은 지워지고 대상 게시판 참조와 S3 객체가 그대로 유지되었습니다.

## SeaweedFS 4.56 로컬 검증 환경과 운영 전환 체크리스트

로컬에서 별도 AWS 계정 없이 위 흐름을 전부 재현할 수 있도록 `compose.yaml`에는 `chrislusf/seaweedfs:4.56` `mini` 서비스가 추가되었습니다.

```yaml
# compose.yaml (S3 관련 발췌)
services:
  web:
    environment:
      G5_ATTACHMENT_S3_BUCKET: "${GNUBOARD_S3_BUCKET:-gnuboard-dev}"
      G5_ATTACHMENT_S3_ENDPOINT: "http://s3:8333"
      G5_ATTACHMENT_S3_PUBLIC_ENDPOINT: "http://127.0.0.1:${GNUBOARD_S3_PORT:-8333}"
      G5_ATTACHMENT_S3_ACCESS_KEY: "${GNUBOARD_S3_ACCESS_KEY:-gnuboard-dev}"
      G5_ATTACHMENT_S3_SECRET_KEY: "${GNUBOARD_S3_SECRET_KEY:-gnuboard-dev-secret}"
    depends_on:
      s3:
        condition: service_healthy

  s3:
    image: chrislusf/seaweedfs:4.56
    command:
      - mini
      - -dir=/data
      - -admin.allowInsecureBind=false
      - "-s3.allowedOrigins=http://127.0.0.1:${GNUBOARD_WEB_PORT:-8080}"
    ports:
      - "127.0.0.1:${GNUBOARD_S3_PORT:-8333}:8333"
      - "127.0.0.1:${GNUBOARD_S3_ADMIN_PORT:-12535}:12535"
    # environment(AWS_ACCESS_KEY_ID·S3_BUCKET 등)와 volumes(s3-data:/data) 생략
    healthcheck:
      test: ["CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8333/readyz"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 15s
```

`.devcontainer/Dockerfile`은 `composer:2`로 `aws/aws-sdk-php` `3.411.1`을 소스 바인드 마운트 밖의 `/opt/gnuboard/board-s3/`에 설치하고 `G5_ATTACHMENT_S3_AUTOLOAD`로 연결합니다. 호스트 워킹 트리에 `vendor/`가 섞이지 않으면서도 대용량 업로드를 위해 `.devcontainer/uploads.ini`(`upload_max_filesize = 100M`, `post_max_size = 210M`, `memory_limit = 256M`)가 함께 적용됩니다. `plugin/board-s3/.htaccess`(`Require all denied`)도 로컬 `curl` 확인에서 `/plugin/board-s3/storage.php`와 `composer.json` 요청을 `HTTP 403 Forbidden`으로 차단했습니다.

또한 저장소에 포함된 `tests/attachment.php`는 DB나 외부 S3 없이 네임스페이스 스텁으로 난수 실패, 키 충돌, S3 미설정, DB 저장 실패 시 원본 보존과 새 객체 정리까지 결정적으로 검증합니다.

```bash
docker compose exec -T web php tests/attachment.php
```

```text
PASS: 난수 소스, 파일명, 충돌, 저장 실패 및 두 업로드 경로의 교체·삭제
```

> 적용·검증 범위 안내: 이 플러그인은 **게시판 첨부파일**만 대상으로 하며, 에디터 본문 이미지(`data/editor/`), 1:1 문의 첨부(`bbs/qawrite_update.php`), 기존 `data/file/` 로컬 파일의 S3 일괄 이관은 포함하지 않습니다. 또한 로컬 실험은 SeaweedFS 4.56과 PHP 8.5.13 기준이므로 AWS IAM Role/IRSA 기본 자격 증명 체인, PHP 8.3 최소 런타임(`composer.json` 플랫폼 `8.3.0`), 16MP/16MB 초과 초대형 이미지 스트리밍 폴백, 동시 다중 요청 락 경합 부하 테스트는 실제 운영 전 별도 검증이 필요합니다.
{: .prompt-warning }

운영 환경에 적용할 때는 다음 항목을 먼저 확인합니다.

- **비공개 버킷과 접두어 한정 IAM 정책**: 버킷 퍼블릭 액세스를 모두 차단하고, IAM 권한은 `<G5_TABLE_PREFIX>attachments/*` 경로의 `PutObject`·`GetObject`·`DeleteObject`만 허용합니다. AWS EC2/EKS에서는 `G5_ATTACHMENT_S3_ACCESS_KEY`/`SECRET_KEY`를 비워 기본 자격 증명 체인을 사용하도록 설계되어 있습니다.
- **Nginx 등 비-Apache 서버의 플러그인 경로 차단**: `plugin/board-s3/.htaccess`는 Apache 전용이므로 Nginx에서는 `/plugin/board-s3/` 경로에 `deny all;`을 명시합니다.
- **PHP 8.3+ 및 `SimpleXML` 확장 확인**: `storage.php`는 `PHP_VERSION_ID < 80300`에서 실행을 차단하며, AWS SDK for PHP v3의 S3 XML 응답 파싱에는 `SimpleXML` 확장이 필요합니다.
- **고아 객체 정리 로그 모니터링**: `[g5 board-s3] 객체 정리 필요:` 로그가 쌓이면 락 타임아웃이나 일시적 S3 삭제 오류로 남은 객체를 주기적으로 점검합니다.
- **대용량·고트래픽 갤러리 주의**: `bbs/attachment_image.php`는 요청마다 PHP 워커와 S3를 거칩니다. 공개 게시판 비중이 매우 높고 트래픽이 큰 이미지 갤러리라면 PHP 프록시 부하가 커질 수 있으므로 별도 캐시 계층이나 서명 쿠키 기반 CDN을 검토하는 편이 안전합니다.

## 참고 자료

{% linkpreview "https://github.com/gnuboard/gnuboard5" %}

{% linkpreview "https://docs.aws.amazon.com/sdk-for-php/v3/developer-guide/s3-presigned-url.html" %}

{% linkpreview "https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html" %}

{% linkpreview "https://github.com/seaweedfs/seaweedfs" %}
