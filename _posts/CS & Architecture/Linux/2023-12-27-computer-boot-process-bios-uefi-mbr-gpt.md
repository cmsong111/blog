---
title: "BIOS·UEFI와 MBR·GPT로 이해하는 컴퓨터 부팅 과정"
description: "전원 인가 후 CPU Reset Vector와 POST, Legacy BIOS·MBR 512바이트 제약과 UEFI·GPT·ESP·Secure Boot 구조, ExitBootServices 이후 리눅스 커널 진입 과정을 정리합니다."
date: 2023-12-27 12:00:00 +0900
tags: [linux, architecture, storage, troubleshooting]
alt_url: /en/posts/computer-boot-process-bios-uefi-mbr-gpt/
mermaid: true
---

> 전원 버튼을 눌렀을 때 RAM은 완전히 비어 있는데 컴퓨터는 어떻게 디스크에서 운영체제를 찾아 실행할까요? 이 글은 CPU Reset Vector와 POST, Legacy BIOS + MBR과 UEFI + GPT의 구조적 차이, Secure Boot 검증 체인, 그리고 `ExitBootServices()` 이후 리눅스 커널로 제어권이 넘어가는 전체 부팅 흐름을 정리합니다.

> 본 문서는 x86-64 아키텍처, UEFI Specification 2.10, GNU GRUB2, Linux Kernel 6.x 기준으로 작성했습니다.
{: .prompt-info }

## 1. 전원 버튼을 누른 직후: CPU Reset Vector와 POST

컴퓨터의 전원이 꺼져 있으면 휘발성 메모리인 RAM에는 아무 데이터도 남아 있지 않습니다. 운영체제(리눅스·윈도우)는 SSD나 NVMe 같은 비휘발성 스토리지에 파일 형태로 저장되어 있지만, 막 전원이 켜진 CPU는 아직 파일시스템도 디스크 드라이버도 알지 못합니다.

이 빈틈을 메우는 첫 단계가 **Reset Vector**와 **메인보드 펌웨어(BIOS / UEFI)**입니다.

1. **전원 안정화와 Reset Vector 점프**: 전원 공급 장치(PSU)가 전압을 안정화하고 `Power Good` 신호를 보내면, x86 CPU는 하드웨어에 고정된 첫 번째 명령어 주소(**Reset Vector**)로 점프합니다. 이 주소는 메인보드에 납땜된 비휘발성 SPI Flash ROM에 매핑되어 있습니다.
2. **POST(Power-On Self-Test)**: ROM에서 깨어난 펌웨어는 CPU 레지스터, 메모리 컨트롤러(RAM 초기화), PCIe 버스, 키보드·디스플레이·스토리지 컨트롤러를 차례로 점검하고 초기화합니다. RAM이 초기화되기 전까지는 CPU 내부 캐시를 임시 메모리(Cache-as-RAM)처럼 활용합니다.
3. **부팅 장치 탐색**: 하드웨어 준비가 끝나면 펌웨어는 설정된 부팅 순서에 따라 운영체제를 불러올 부트로더를 찾습니다. 바로 이 지점에서 과거의 **Legacy BIOS + MBR** 방식과 현대의 **UEFI + GPT** 방식이 완전히 갈라집니다.

```mermaid
flowchart TD
    A["전원 인가 · CPU Reset Vector"] --> B["펌웨어 POST (RAM · PCIe 초기화)"]
    B -->|"Legacy BIOS"| C["MBR (LBA 0, 512B) → 다단계 부트로더"]
    B -->|"UEFI"| D["GPT + ESP (FAT32) → .efi 부트로더"]
    C --> E["OS 커널 적재 (vmlinuz + initramfs)"]
    D -->|"ExitBootServices()"| E
```

## 2. Legacy BIOS + MBR 부팅: 512바이트의 제약과 다단계 부트로더

오랫동안 PC의 표준이었던 **Legacy BIOS**는 1980년대 16비트 Real Mode 호환성을 유지한 채 발전했습니다. BIOS는 디스크의 파일시스템(ext4, XFS, NTFS 등)을 전혀 이해하지 못하며, 단지 첫 번째 물리 섹터인 **LBA 0(512바이트)**을 통째로 메모리(`0x7C00`)에 올리고 마지막 2바이트가 부팅 시그니처 **`0x55AA`**인지 확인한 뒤 그대로 실행합니다.

이 512바이트 블록이 바로 **MBR(Master Boot Record)**입니다.

| 오프셋 | 크기 | 역할 | 제약 사항 |
| :--- | :---: | :--- | :--- |
| `0x000`~`0x1BD` | **446바이트** | 부트스트랩 코드 (`boot.img`) | 파일시스템 드라이버를 담기엔 턱없이 작음 |
| `0x1BE`~`0x1FD` | **64바이트** | 파티션 테이블 (16바이트 × 4개) | 주 파티션 최대 4개, 32비트 LBA로 최대 **2 TiB** |
| `0x1FE`~`0x1FF` | **2바이트** | 부팅 시그니처 (`0x55AA`) | 시그니처 불일치 시 부팅 불가 판정 |

실제로 512바이트 섹터 기준 32비트 LBA로 표현할 수 있는 최대 용량은 `(2^32 - 1) × 512 B ≈ 2.00 TiB`입니다. 4 TB나 8 TB 디스크를 MBR로 초기화하면 2 TiB 이후 공간은 파티션으로 할당조차 할 수 없습니다.

더 큰 구조적 한계는 **446바이트 부트 코드**입니다. 446바이트 안에는 ext4 파일시스템을 읽어 `/boot/vmlinuz`를 찾는 코드를 도저히 넣을 수 없습니다. 그래서 Legacy BIOS 환경의 GRUB2는 부팅 이미지를 여러 단계로 쪼개 적재합니다(구 GRUB Legacy의 Stage 1 → Stage 1.5 → Stage 2 구조에 대응합니다).

- **`boot.img` (446B, 구 Stage 1)**: MBR에 들어가며, 오직 다음 단계 이미지의 첫 섹터(`diskboot.img`)를 읽어 메모리에 올리는 역할만 합니다.
- **`core.img` (구 Stage 1.5 역할)**: MBR 직후와 첫 번째 파티션 사이의 빈 공간(MBR Gap, 보통 1 MiB 미만)에 저장되어 ext4/XFS/LVM 같은 최소 파일시스템 드라이버를 제공합니다.
- **`/boot/grub/` 런타임 모듈 (구 Stage 2 대체)**: 파일시스템을 읽을 수 있게 된 뒤에야 동적 모듈(`.mod`)과 `grub.cfg` 메뉴를 로드해 실제 리눅스 커널과 `initramfs`를 메모리에 올립니다.

또한 MBR은 파티션 테이블이 디스크 맨 앞(LBA 0) 한 곳에만 존재하고 체크섬(CRC)도 없어, 섹터가 손상되면 복구가 까다롭고 듀얼부팅 시 다른 OS가 MBR 446바이트를 덮어쓰는 충돌이 잦았습니다.

## 3. UEFI + GPT 부팅: ESP, NVRAM, 그리고 Secure Boot 검증 체인

현대 서버, 클라우드 VM(AWS Nitro, GCP Shielded VM), 데스크톱의 표준인 **UEFI(Unified Extensible Firmware Interface)**는 16비트 Real Mode 제약을 벗고 32/64비트 환경에서 직접 동작합니다. 펌웨어 자체가 **GPT(GUID Partition Table)**와 **FAT32 파일시스템** 드라이버를 내장하고 있어, 446바이트 꼼수 없이 일반 실행 파일(`.efi`, PE/COFF 포맷)을 직접 불러옵니다.

### GPT와 ESP(EFI System Partition) 구조

| 항목 | Legacy BIOS + MBR | UEFI + GPT |
| :--- | :--- | :--- |
| **디스크 최대 용량** | 2 TiB (32비트 LBA) | 사실상 무제한 (64비트 LBA, 약 8 ZiB) |
| **최대 파티션 수** | 주 파티션 4개 (확장 파티션 필요) | 기본 **128개** (128B × 128 = 16 KiB) |
| **무결성·백업** | 체크섬 없음, 단일 복사본 | **CRC32 체크섬** + 디스크 끝에 백업 GPT 헤더 보관 |
| **부트로더 저장 위치** | MBR 446B + MBR Gap 숨은 섹터 | **ESP(FAT32 파티션)** 안의 일반 파일(`/EFI/.../*.efi`) |
| **보안 부팅** | 미지원 | **Secure Boot** 암호화 서명 검증 지원 |

GPT 디스크도 LBA 0에는 **Protective MBR**을 남겨 둡니다. 구형 MBR 전용 도구가 GPT 디스크를 "빈 디스크"로 오인해 덮어쓰지 못하도록, 디스크 전체를 덮는 단일 보호 파티션(타입 `0xEE`)을 선언해 두는 안전장치입니다. 실제 GPT 헤더(`EFI PART` 시그니처)는 LBA 1에, 128개 파티션 엔트리는 LBA 2~33에 기록됩니다.

### NVRAM `BootOrder`와 Secure Boot 검증 체인

UEFI 메인보드는 비휘발성 **NVRAM**에 어떤 OS의 `.efi` 파일을 어떤 순서로 실행할지(`BootOrder`, `Boot0001`, `Boot0002`...) 저장합니다. 전원이 켜지면 UEFI는 FAT32로 포맷된 **ESP**(리눅스에서는 보통 `/boot/efi`에 마운트)에서 지정된 `.efi` 바이너리를 바로 실행합니다.

**Secure Boot**가 켜져 있으면 펌웨어는 서명되지 않은 부트로더 실행을 차단합니다. 리눅스 배포판(Debian, Ubuntu, RHEL 등)은 다음과 같은 **신뢰 사슬(Chain of Trust)**을 거칩니다.

1. **UEFI 펌웨어**: 메인보드에 내장된 공개키(`PK`, `KEK`, `db`)로 Microsoft UEFI CA 서명이 포함된 **`shimx64.efi`**를 검증해 실행합니다.
2. **`shimx64.efi`**: 배포판 자체 인증서(및 사용자가 등록한 MOK, Machine Owner Key)로 **`grubx64.efi`**의 서명을 검증합니다.
3. **`grubx64.efi`**: 커널 이미지(`vmlinuz`)의 서명을 확인한 뒤 메모리에 적재합니다.

이 구조 덕분에 부트킷이나 변조된 커널이 OS 실행 전에 개입하는 것을 하드웨어·펌웨어 단계에서 차단할 수 있습니다.

## 4. 부트로더에서 OS 커널로: `ExitBootServices()`와 리눅스·윈도우 진입점

ESP에 있는 `.efi` 부트로더가 실행되었다고 해서 바로 리눅스나 윈도우가 켜진 것은 아닙니다. 이 시점까지는 여전히 **UEFI Boot Services**(펌웨어가 제공하는 메모리 할당, 디스크 I/O, 화면 출력 API) 위에서 돌아가는 UEFI 애플리케이션일 뿐입니다.

운영체제 커널이 하드웨어의 진짜 주인이 되는 결정적 경계가 바로 **`ExitBootServices()`** 호출입니다.

1. **커널과 초기 램디스크 적재**: **GRUB2**는 자체 파일시스템 드라이버로 `/boot`(ext4/XFS 등)에서 압축된 리눅스 커널(`vmlinuz-*`)과 `initramfs`(`initrd.img-*`)를 읽어 RAM에 올립니다. 반면 **`systemd-boot`**는 UEFI의 FAT32 드라이버만 활용하는 경량 부트 매니저이므로, FAT32로 포맷된 ESP(또는 별도의 XBOOTLDR 파티션)에 복사된 커널과 `initramfs`를 직접 적재하며 커널 커맨드라인(`root=UUID=... ro quiet`)을 준비합니다. (`CONFIG_EFI_STUB` 옵션이 켜진 리눅스 커널은 커널 자체가 PE/COFF `.efi` 헤더를 품고 있어 GRUB 없이 UEFI가 커널을 직접 실행할 수도 있습니다.)
2. **메모리 맵 획득과 `ExitBootServices()` 호출**: 부트로더(또는 리눅스 EFI Stub)가 UEFI에 현재 물리 메모리 지도를 요청한 뒤 `ExitBootServices()`를 호출합니다. 이 순간 UEFI Boot Services는 영구 종료되고, 펌웨어 부트용 메모리는 OS가 회수할 수 있는 일반 RAM으로 바뀝니다. (시간 조회나 NVRAM 변수 수정에 쓰이는 최소한의 **Runtime Services**만 남습니다.)
3. **OS 커널 진입**: 제어권이 커널 엔트리포인트로 넘어가며, 리눅스 커널은 자체 페이지 테이블·인터럽트 테이블(IDT)·스케줄러를 세우고 `initramfs`를 풀어 실제 루트 파일시스템(`/`)을 마운트한 뒤 **`PID 1`(`systemd`)**을 띄웁니다.

UEFI + ESP 구조에서는 하나의 디스크에 여러 OS가 깔끔하게 공존합니다. 예를 들어 듀얼부팅 PC의 `/boot/efi/EFI/` 안에는 다음처럼 각 OS의 로더가 독립 디렉터리로 들어갑니다.

- **Ubuntu / Debian**: `/boot/efi/EFI/ubuntu/shimx64.efi` → `grubx64.efi` → Linux `vmlinuz`
- **Windows**: `/boot/efi/EFI/Microsoft/Boot/bootmgfw.efi` → `winload.efi` → `ntoskrnl.exe`

Legacy MBR 시절처럼 윈도우 업데이트가 리눅스 GRUB의 446바이트 부트 코드를 덮어쓰는 참사가 사라지고, 펌웨어 부트 메뉴(`BootOrder`)에서 원하는 로더만 선택하면 됩니다.

커널이 `ExitBootServices()` 이후 사용자 공간과 커널 공간의 권한 경계(Ring 3 / Ring 0)를 나누고 `initramfs`와 `systemd`(PID 1)를 거쳐 애플리케이션 서비스를 띄우는 다음 단계는 [리눅스 사용자 공간과 커널 공간의 경계, 시스템 콜, 부팅 흐름](/posts/linux-architecture-syscall-and-boot-flow/)에서 이어서 확인할 수 있습니다.

## 5. 운영 중인 리눅스에서 부팅 방식과 파티션 구조 확인하기

실제 VM이나 베어메탈 리눅스 서버에 접속했을 때 현재 머신이 UEFI로 부팅되었는지, GPT와 ESP가 어디에 마운트되어 있는지는 4개 명령으로 바로 확인할 수 있습니다.

```bash
# 1. UEFI 부팅 여부 확인 (디렉터리가 있으면 UEFI, 없으면 Legacy BIOS)
[ -d /sys/firmware/efi ] && echo "UEFI" || echo "Legacy BIOS"

# 2. 디스크 파티션 테이블(gpt/dos)과 ESP(vfat, /boot/efi) 마운트 확인
lsblk -o NAME,SIZE,PTTYPE,FSTYPE,MOUNTPOINT

# 3. UEFI NVRAM에 등록된 부트 순서(BootOrder)와 .efi 경로 조회
efibootmgr -v

# 4. Secure Boot 활성화 상태 확인
mokutil --sb-state
```

UEFI로 정상 부팅된 Ubuntu/Debian 서버에서는 다음과 같은 형식의 구조가 출력됩니다(예시 출력).

```text
UEFI

NAME        SIZE PTTYPE FSTYPE MOUNTPOINT
nvme0n1     100G gpt
├─nvme0n1p1 512M gpt    vfat   /boot/efi
└─nvme0n1p2 99.5G gpt   ext4   /

BootCurrent: 0001
BootOrder: 0001,0002
Boot0001* ubuntu   HD(1,GPT,...)/File(\EFI\ubuntu\shimx64.efi)
Boot0002* Windows  HD(1,GPT,...)/File(\EFI\Microsoft\Boot\bootmgfw.efi)
```

> Docker 컨테이너나 비특권 샌드박스 내부에서는 호스트의 `/sys/firmware/efi`와 물리 블록 장치가 노출되지 않아 `[ -d /sys/firmware/efi ]`가 `Legacy BIOS`로 출력되거나 `efibootmgr`가 실행되지 않습니다. 반드시 호스트 VM이나 베어메탈 서버에서 확인해야 합니다.
{: .prompt-info }

## 6. 클라우드 VM·듀얼부팅·장애 복구 시 주의할 점과 점검 체크리스트

| 상황 | 자주 겪는 문제 | 원인 | 대응 방법 |
| :--- | :--- | :--- | :--- |
| **클라우드 VM 이미지 이관** | 커스텀 이미지를 새 인스턴스에 올렸는데 부팅 멈춤 | 원본은 Legacy BIOS(MBR)인데 대상 VM은 UEFI 전용(예: AWS Nitro UEFI / GCP Shielded VM) | 이미지 생성 전 부팅 모드(`BIOS` vs `UEFI`)와 ESP 파티션 유무 일치 |
| **커널·드라이버 설치 후 부팅 실패** | Secure Boot 환경에서 서명 없는 커널 모듈 로드 거부 | `mokutil`로 등록되지 않은 서드파티 드라이버(NVIDIA, VirtualBox 등) | MOK 키 서명·등록 또는 테스트 환경에서 Secure Boot 정책 점검 |
| **`grub>` 또는 `grub rescue>` 프롬프트** | 재부팅 직후 OS 진입 불가 | `/boot` 파티션 UUID 변경, ESP 삭제, 또는 `grub.cfg` 손상 | 라이브 USB로 부팅 후 `/boot/efi` 마운트 → `grub-install` & `update-grub` 복구 |
| **디스크 복제(`dd`) 후 부팅 순서 꼬임** | 새 디스크를 꽂았는데 UEFI가 부트 항목을 못 찾음 | NVRAM `BootXXXX` 항목이 이전 디스크의 파티션 GUID를 가리킴 | `efibootmgr`로 항목 재등록 또는 기본 폴백 경로(`/EFI/BOOT/BOOTX64.EFI`) 확인 |

> **디스크 파티션을 정리할 때 `/boot/efi`(FAT32 ESP)를 실수로 포맷하지 마세요.** 루트(`/`) 데이터가 멀쩡해도 ESP 안의 `shimx64.efi`와 `grubx64.efi`가 사라지면 다음 재부팅에서 서버가 곧바로 펌웨어 화면으로 떨어집니다. 또한 `/etc/fstab`에 `/boot/efi`가 `UUID=`로 연결되어 있으므로 포맷 시 UUID까지 바뀌어 부팅이 지연될 수 있습니다.
{: .prompt-warning }

- [ ] **부팅 모드 확인**: 서버·VM 구축 시 `[ -d /sys/firmware/efi ]`와 `lsblk -o NAME,PTTYPE`로 `UEFI + GPT` 일관성을 확인했는가?
- [ ] **ESP 용량과 마운트 점검**: `/boot/efi`가 `vfat`(FAT32)로 정상 마운트되어 있고 커널 업데이트 시 여유 공간이 충분한가?
- [ ] **클라우드 이미지 호환성 검증**: 온프레미스 VM을 클라우드로 마이그레이션할 때 BIOS/UEFI 부트 모드와 Secure Boot 요구 사항을 맞췄는가?
- [ ] **폴백 부트 경로 확인**: NVRAM이 초기화되어도 부팅될 수 있도록 `/boot/efi/EFI/BOOT/BOOTX64.EFI` 존재 여부를 점검했는가?

### 참고 자료

{% linkpreview "https://uefi.org/specs/UEFI/2.10/02_Overview.html" %}

{% linkpreview "https://docs.kernel.org/admin-guide/efi-stub.html" %}

{% linkpreview "https://www.gnu.org/software/grub/manual/grub/html_node/Images.html" %}
