---
title: "Google Antigravity CLI를 Pi와 Orca에서 호출하기"
description: "Google Antigravity 추가 약관 변경으로 Pi와 Orca에서 공식 agy를 호출하는 조건이 명확해졌습니다. ACP와 헤드리스 호출의 차이, Antigravity 접근 정지 범위, 연동별 확인 방법을 정리합니다."
date: 2026-12-03 00:00:00 +0900
tags: [ai, ai-agent, tool-calling, dx]
alt_url: /en/posts/antigravity-cli-pi-orca-integrations/
---

> Google은 2026년 12월 1일 Antigravity의 공식 실행기를 다른 도구에서 호출하는 조건을 명확히 했습니다. Pi의 대화 화면이나 Orca의 작업 트리를 유지하면서, 필요한 작업을 공식 `agy`에 맡길 수 있는 조건을 약관에서 확인할 수 있게 됐습니다. [Google Antigravity 추가 약관](https://antigravity.google/terms) · [변경 발표 기록](https://github.com/stablyai/orca/issues/53895)

## 다른 도구가 Antigravity에 일을 맡기는 범위

추가 약관 제6항은 변경하지 않은 Antigravity 실행기를 Google이 지원하는 방식으로 사용하는 경우를 허용합니다. 제3자 화면에서 Agent Client Protocol(ACP)로 연결하는 방식과, 다른 실행 환경에서 Antigravity를 도구나 하위 에이전트로 호출하는 방식이 포함됩니다. 헤드리스 CLI와 Google이 지원하는 커스텀 에이전트, 스킬, MCP 설정 같은 확장도 명시되어 있습니다. [제6항](https://antigravity.google/terms)

공식 CLI는 1.5.0에서 이미 ACP 실행 경로를 추가했습니다. 이번 변경에서 새로 주목할 지점은 공식 실행기를 바깥 도구에서 사용해도 되는 범위를 약관과 FAQ에 명시했다는 점입니다. [Antigravity 변경 기록](https://antigravity.google/docs/changelog)

공식 FAQ는 다른 에이전트가 `agy -p`를 호출하는 경우를 따로 확인해 줍니다. 예를 들어 변경 계획을 작성한 에이전트가 공식 CLI를 호출해 Antigravity에 한 번의 검토를 맡길 수 있습니다. 이때 검토를 수행하는 쪽은 공식 `agy`입니다. 바깥 도구는 과제를 전달하고 결과를 받습니다. [Antigravity FAQ](https://antigravity.google/docs/faq)

## 대화형 화면은 ACP, 한 번의 과제는 헤드리스 CLI

ACP는 클라이언트와 코딩 에이전트가 대화와 진행 상태를 주고받는 규격입니다. Google 문서는 프로젝트 디렉터리에서 공식 `agy acp`를 시작하는 경로를 설명합니다. 클라이언트는 표준 입출력으로 질문을 전달하고, 도구 호출이나 변경 내역, 사용자 승인 요청을 화면에 표시할 수 있습니다. 대화 없이 한 번의 입력을 주고 결과를 받는 작업에는 `agy -p`를 사용할 수 있습니다. [ACP 연결 문서](https://antigravity.google/docs/ide/extensions/acp/) · [헤드리스 모드](https://antigravity.google/docs/cli/headless/)

| 작업 | 실행 경로 | 사용자가 받는 것 |
| --- | --- | --- |
| 편집기나 도구 안에서 Antigravity와 대화 | 공식 `agy acp` | 대화와 도구 진행 상태, 변경 내역 |
| 다른 에이전트가 한 번의 검토를 위임 | 공식 `agy -p` | 전달한 과제의 실행 결과 |
| 작업 트리에서 직접 프롬프트 입력 | 터미널의 공식 `agy` | Antigravity 대화형 화면 |

macOS에 설치된 Antigravity CLI 1.5.21에서 다음 명령으로 로컬 실행기가 제공하는 인터페이스를 확인했습니다. `agy acp --help`는 표준 입출력 서버를, `agy --help`는 `-p`를 `--print`의 별칭으로 표시했습니다. 확인 범위는 버전과 도움말입니다.

```bash
agy --version
agy acp --help
agy --help
```

## Pi에서는 확장이 어느 프로그램을 실행하는지 확인하기

Pi용 커뮤니티 확장 `pi-antigravity-thin-client` v0.6.0은 공식 바이너리를 자식 프로세스로 실행하고 ACP로 통신합니다. Pi에서 입력한 프롬프트를 이 프로세스에 전달하고 Antigravity의 작업을 Pi 화면에 보여주는 방식입니다. 확장 문서는 Google 로그인을 공식 `agy acp --login`으로 하도록 안내합니다. 확장 문서에는 Pi 1.6 이상, Node.js 22.19 이상, Antigravity CLI 1.5.10 이상이 필요하다고 적혀 있습니다. [확장 v0.6.0 문서](https://github.com/patlux/pi-antigravity-thin-client/blob/v0.6.0/README.md) · [프로세스 실행 코드](https://github.com/patlux/pi-antigravity-thin-client/blob/v0.6.0/src/acp/process-manager.ts#L479-L507)

Pi에서 다른 확장을 고른다면 이름이나 모델 목록에 ‘Antigravity’가 보이는지에 더해 연결 방식을 확인합니다. 설치 문서와 소스에서 어떤 실행 파일을 시작하는지, Google 로그인이 어느 프로그램에서 이루어지는지를 보면 제6항이 설명한 경로인지 판단할 수 있습니다.

## Orca에서는 터미널과 Chat의 실행 경로 확인하기

Orca 작업 트리의 터미널에서 직접 `agy`를 열면 해당 작업 트리에서 Antigravity를 대화형으로 사용할 수 있습니다. Orca v1.4.287의 Antigravity Chat에는 별도의 실행 경로가 있습니다. 이 버전의 소스에는 `agy` 명령에 `acp`를 첫 인자로 넘기는 구성이 있습니다. 어느 화면에서든 작업 디렉터리와 사용하는 계정을 확인하면, 평소 쓰던 Orca 작업 트리 안에서 계획이나 변경 사항 검토를 맡길 수 있습니다. [Orca 저장소](https://github.com/stablyai/orca) · [v1.4.287의 ACP 실행 구성](https://github.com/stablyai/orca/blob/v1.4.287/src/main/antigravity/antigravity-acp-launch-spec.ts#L93-L103)

Orca의 사용량 자동 조회에는 별도의 확인이 남아 있습니다. v1.4.287 릴리스는 사용량 확인이 기본값에서 꺼져 있다고 명시합니다. 공개 이슈는 사용자가 누르는 갱신과 주기적인 백그라운드 조회를 각각 Google에 확인할 항목으로 다룹니다. [Orca 릴리스](https://github.com/stablyai/orca/releases/tag/v1.4.287) · [Orca 이슈 #53895](https://github.com/stablyai/orca/issues/53895)

## 제6항에 적힌 정지 범위 확인하기

제6항은 Antigravity 로그인 토큰이나 사용 권한을 공식 실행기 밖의 제3자 소프트웨어에서 직접 쓰는 경우, 실행기를 개조하거나 우회하는 경우, 외부 에이전트가 모델 응답만 받아 가는 프록시로 전용하는 경우를 금지 예시로 듭니다. 여러 사용자가 개인 사용 권한을 공유하거나 합산하거나 재판매하는 행위도 금지합니다. 이 항을 위반하면 Antigravity 접근이 정지될 수 있으며, 약관은 이의를 신청해 접근 회복을 요청할 수 있는 경로를 안내합니다. 해당 조치가 더 넓은 Google 계정에 영향을 주지 않는다는 문구도 같은 항에 들어 있습니다. [Google Antigravity 추가 약관](https://antigravity.google/terms)

이번 변경으로 도구를 고를 때 볼 지점이 명확해졌습니다. 여러 턴의 검토 과정을 화면에서 보고 싶다면 공식 ACP 연결을, 한 번의 과제를 위임하고 결과를 받고 싶다면 헤드리스 호출을 확인하면 됩니다. Pi와 Orca의 연동을 비교할 때도 실제로 실행되는 명령부터 찾으면 이 차이를 바로 확인할 수 있습니다.
