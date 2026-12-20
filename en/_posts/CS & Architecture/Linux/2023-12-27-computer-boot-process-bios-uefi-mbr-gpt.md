---
title: "How a computer boots from BIOS and UEFI to the OS kernel"
description: "How x86 computers boot from CPU Reset Vector and POST through Legacy BIOS/MBR vs. UEFI/GPT, Secure Boot, and ExitBootServices to Linux."
date: 2023-12-27 12:00:00 +0900
tags: [linux, architecture, storage, troubleshooting]
alt_url: /posts/computer-boot-process-bios-uefi-mbr-gpt/
mermaid: true
---

> When you press the power button, RAM is completely empty and the CPU knows nothing about filesystems or disk drivers—yet seconds later Linux or Windows is running. This post traces the full boot chain from the CPU Reset Vector and POST through Legacy BIOS + MBR versus UEFI + GPT, Secure Boot verification, and `ExitBootServices()` handing control to the OS kernel.

> Based on x86-64 architecture, UEFI Specification 2.10, GNU GRUB2, and Linux Kernel 6.x.
{: .prompt-info }

## 1. Right after power-on: CPU Reset Vector and POST

When a machine is powered off, volatile RAM holds nothing. Your operating system lives on an SSD or NVMe drive as files inside a filesystem such as `ext4`, `XFS`, or `NTFS`, yet a freshly powered CPU has neither storage drivers nor filesystem parsers in memory.

Motherboard firmware bridges that gap in three deterministic steps:

1. **Power stabilization and the Reset Vector**: Once the power supply stabilizes voltage rails and raises the `Power Good` signal, an x86 CPU jumps straight to a hardware-fixed initial instruction address called the **Reset Vector**. The motherboard chipset maps that address directly to non-volatile SPI Flash ROM holding the firmware image.
2. **POST (Power-On Self-Test)**: Firmware running out of flash initializes CPU registers, brings up the memory controller and DRAM, enumerates PCIe buses, and probes basic display, keyboard, and storage controllers. Before main RAM is trained and usable, firmware temporarily uses the CPU's own L1/L2 cache as scratch RAM (Cache-as-RAM).
3. **Boot device discovery**: With hardware initialized, firmware consults its configured boot order to locate and execute an operating system bootloader. This is the exact fork where **Legacy BIOS + MBR** and **UEFI + GPT** diverge completely.

```mermaid
flowchart TD
    A["Power-on · CPU Reset Vector"] --> B["Firmware POST (RAM & PCIe init)"]
    B -->|"Legacy BIOS"| C["MBR (LBA 0, 512B) → multi-stage loader"]
    B -->|"UEFI"| D["GPT + ESP (FAT32) → .efi bootloader"]
    C --> E["Load OS kernel (vmlinuz + initramfs)"]
    D -->|"ExitBootServices()"| E
```

## 2. Legacy BIOS + MBR booting: the 512-byte constraint

For decades, **Legacy BIOS** preserved 1980s 16-bit Real Mode compatibility. BIOS has zero awareness of filesystems or partitions—it simply reads the very first 512-byte sector of the boot disk (**LBA 0**) into memory at physical address `0x7C00`, verifies that the final two bytes equal the boot signature **`0x55AA`**, and jumps straight into it.

That single 512-byte sector is the **Master Boot Record (MBR)**:

| Offset | Size | Role | Built-in limit |
| :--- | :---: | :--- | :--- |
| `0x000`–`0x1BD` | **446 bytes** | Bootstrap code (`boot.img`) | Far too small to hold a filesystem driver |
| `0x1BE`–`0x1FD` | **64 bytes** | Partition table (4 × 16-byte entries) | Max 4 primary partitions; 32-bit LBA caps disks at **2 TiB** |
| `0x1FE`–`0x1FF` | **2 bytes** | Boot signature (`0x55AA`) | Missing signature causes BIOS to skip the disk |

That 32-bit LBA ceiling is hard math: with 512-byte sectors, `(2^32 - 1) × 512 B ≈ 2.00 TiB`. Initialize a 4 TB or 8 TB NVMe drive as MBR, and everything past the 2 TiB mark is unreachable by the partition table.

The **446-byte code budget** creates an equally awkward engineering hack. You cannot fit an `ext4`, `XFS`, or LVM driver inside 446 bytes to read `/boot/vmlinuz`. Consequently, Legacy BIOS GRUB2 splits its boot images across multiple stages (replacing GRUB Legacy's older Stage 1 → Stage 1.5 → Stage 2 design):

- **`boot.img` (446 B, formerly Stage 1)**: Lives inside the MBR and does nothing more than read the first sector of the next image (`diskboot.img`) via BIOS disk interrupts.
- **`core.img` (formerly Stage 1.5's role)**: Squeezed into the unallocated gap between LBA 0 and the first partition (the MBR Gap, typically under 1 MiB). This image finally provides minimal filesystem drivers (`ext4`, `XFS`, `LVM`).
- **`/boot/grub/` runtime modules (replacing Stage 2)**: Once the filesystem is readable, GRUB2 loads dynamic `.mod` files and `grub.cfg`, displays the boot menu, and reads the Linux kernel and `initramfs` into RAM.

Because MBR stores only one copy of the partition table at LBA 0 with no checksum, a corrupted sector can wipe out partition visibility entirely. Worse, dual-booting Windows and Linux under MBR constantly broke because a Windows installer or upgrade would overwrite those 446 bytes with its own loader, hiding GRUB until you repaired it from a live USB.

## 3. UEFI + GPT booting: ESP, NVRAM, and Secure Boot

Modern servers, cloud VMs (such as AWS Nitro and GCP Shielded VMs), and desktops use **UEFI (Unified Extensible Firmware Interface)**. Instead of clinging to 16-bit Real Mode, UEFI boots straight into 32- or 64-bit mode and ships built-in drivers for **GPT (GUID Partition Table)** and **FAT32** filesystems. That means firmware loads ordinary executable files (`.efi` binaries in PE/COFF format) directly from a normal partition—no hidden sector gaps required.

### GPT and the EFI System Partition (ESP)

| Dimension | Legacy BIOS + MBR | UEFI + GPT |
| :--- | :--- | :--- |
| **Max addressable disk** | 2 TiB (32-bit LBA) | Virtually unlimited (64-bit LBA, ~8 ZiB) |
| **Max partitions** | 4 primary (extended partition workaround) | **128 by default** (128 B × 128 = 16 KiB) |
| **Integrity & backup** | No checksum, single copy at LBA 0 | **CRC32 checksums** + backup GPT header at disk end |
| **Bootloader location** | 446 B MBR + unallocated MBR Gap | Normal files inside **FAT32 ESP** (`/EFI/.../*.efi`) |
| **Verified boot** | Not supported | **Secure Boot** cryptographic signature checks |

Even a GPT disk keeps a **Protective MBR** at LBA 0 containing a single partition entry of type `0xEE` spanning the entire drive. That prevents legacy MBR-only partitioning tools from mistaking a GPT disk for empty space and overwriting it. The real GPT header (`EFI PART` signature) starts at LBA 1, followed by 128 partition entries across LBA 2–33, with a redundant backup header written at the very end of the disk.

### NVRAM `BootOrder` and the Secure Boot chain of trust

UEFI firmware stores boot entries (`Boot0001`, `Boot0002`, ...) and their priority (`BootOrder`) inside motherboard **NVRAM**. At power-on, UEFI mounts the FAT32 **EFI System Partition (ESP)**—typically mounted at `/boot/efi` in Linux—and executes the `.efi` file referenced by the top NVRAM entry.

When **Secure Boot** is enabled, firmware refuses to execute unsigned `.efi` binaries. Major Linux distributions (Debian, Ubuntu, RHEL, Fedora) satisfy Secure Boot through a three-step **Chain of Trust**:

1. **UEFI firmware**: Verifies **`shimx64.efi`** against the platform's trusted keys (`PK`, `KEK`, `db`—typically including the Microsoft UEFI CA key pre-installed on x86 hardware).
2. **`shimx64.efi`**: Verifies **`grubx64.efi`** using the Linux distribution's own embedded certificate (plus any Machine Owner Keys, or MOKs, enrolled by the administrator).
3. **`grubx64.efi`**: Verifies the signature on the Linux kernel image (`vmlinuz`) before handing off execution.

This cryptographic chain blocks rootkits and tampered kernels from loading before the operating system even starts.

## 4. From bootloader to OS kernel: `ExitBootServices()`

Executing `grubx64.efi` does not mean Linux is running yet. At this stage, the bootloader is still just a UEFI application relying on **UEFI Boot Services**—firmware APIs for reading files, allocating temporary memory, and printing boot menus to the screen.

The exact boundary where firmware steps aside and the operating system takes full ownership of the machine is the **`ExitBootServices()`** call:

1. **Loading kernel and `initramfs`**: **GRUB2** uses its own filesystem drivers to read the compressed Linux kernel (`vmlinuz-*`) and initial RAM filesystem (`initrd.img-*`) from `/boot` (`ext4`, `XFS`, etc.) into RAM. By contrast, **`systemd-boot`** is a lightweight boot manager that relies strictly on UEFI's built-in FAT32 driver, so it loads kernels and `initramfs` images stored directly on the FAT32 ESP (or an XBOOTLDR partition) alongside the kernel command line (`root=UUID=... ro quiet`). Notice that Linux kernels compiled with `CONFIG_EFI_STUB` embed a PE/COFF `.efi` header right inside the kernel binary, letting UEFI boot Linux directly without GRUB when you want a minimal chain.
2. **Fetching the memory map and calling `ExitBootServices()`**: The loader (or Linux's EFI boot stub) retrieves the final physical memory map from UEFI and calls `ExitBootServices()`. Firmware immediately terminates all Boot Services and hands over control of memory and hardware to the OS, keeping only minimal **UEFI Runtime Services** (such as reading the hardware clock or updating NVRAM boot variables) mapped in memory.
3. **Kernel entry**: Execution jumps to the OS kernel entry point. Linux builds its own page tables, interrupt descriptor tables, and scheduler, unpacks `initramfs` to mount the real root filesystem (`/`), and spawns **`PID 1` (`systemd`)**.

Because every operating system drops its own `.efi` loader into a separate subdirectory inside the shared ESP, multi-booting becomes clean and non-destructive:

- **Ubuntu / Debian**: `/boot/efi/EFI/ubuntu/shimx64.efi` → `grubx64.efi` → Linux `vmlinuz`
- **Windows**: `/boot/efi/EFI/Microsoft/Boot/bootmgfw.efi` → `winload.efi` → `ntoskrnl.exe`

Neither OS overwrites the other's boot sector; switching default operating systems is just a matter of reordering `BootOrder` in NVRAM.

To follow what happens right after `ExitBootServices()`—how Linux enforces the Ring 3 / Ring 0 privilege boundary, unpacks `initramfs`, and launches services under `systemd` PID 1—continue directly to [Linux kernel architecture, syscalls, and the boot flow](/en/posts/linux-architecture-syscall-and-boot-flow/).

## 5. Inspecting boot mode and partition layout on a running Linux host

On any live Linux VM or bare-metal server, four read-only commands confirm whether you booted via UEFI, where the ESP sits, and whether Secure Boot is active:

```bash
# 1. Check boot mode (directory exists under UEFI, absent under Legacy BIOS)
[ -d /sys/firmware/efi ] && echo "UEFI" || echo "Legacy BIOS"

# 2. Inspect partition table type (gpt vs. dos) and ESP mount (/boot/efi)
lsblk -o NAME,SIZE,PTTYPE,FSTYPE,MOUNTPOINT

# 3. View UEFI NVRAM BootOrder and exact .efi binary paths
efibootmgr -v

# 4. Check Secure Boot status
mokutil --sb-state
```

On a standard UEFI-booted Ubuntu or Debian server, the output follows this layout (illustrative output):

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

> Inside a Docker container or unprivileged sandbox, the host's `/sys/firmware/efi` directory and physical block devices aren't exposed, so `[ -d /sys/firmware/efi ]` prints `Legacy BIOS` and `efibootmgr` won't find EFI variables. Always run these checks on the host VM or bare-metal machine itself.
{: .prompt-info }

## 6. Cloud VMs, dual-booting, and recovery pitfalls

| Scenario | Symptom | Root cause | Resolution |
| :--- | :--- | :--- | :--- |
| **Cloud VM image migration** | Imported VM image hangs with no bootable disk | Source image used Legacy BIOS (MBR), target instance expects UEFI (e.g., AWS Nitro UEFI or GCP Shielded VM) | Match boot mode (`BIOS` vs. `UEFI`) and include a valid FAT32 ESP before exporting |
| **Unsigned kernel module on Secure Boot** | Third-party driver (NVIDIA, DKMS) refuses to load | Module lacks a signature trusted by Secure Boot / MOK | Sign the module and enroll the key with `mokutil`, or adjust Secure Boot policy in test environments |
| **Dropped into `grub>` or `grub rescue>`** | Server fails to reach the kernel after reboot | Changed `/boot` UUID, damaged `grub.cfg`, or wiped ESP | Boot a rescue ISO, mount `/` and `/boot/efi`, and re-run `grub-install` + `update-grub` |
| **Cloned disk won't boot in a new host** | Firmware skips a cloned SSD | NVRAM `BootXXXX` entries point to the old disk's partition GUID | Recreate the NVRAM entry via `efibootmgr` or install the fallback binary at `/EFI/BOOT/BOOTX64.EFI` |

> **Never reformat `/boot/efi` (the FAT32 ESP) casually while cleaning up partitions.** Even if your root `/` filesystem is untouched, wiping `shimx64.efi` and `grubx64.efi` drops the host straight to the firmware setup screen on the next reboot—and reformatting changes the partition's UUID referenced in `/etc/fstab`, causing mount stalls during boot.
{: .prompt-warning }

- [ ] **Verify boot mode early**: Confirm `[ -d /sys/firmware/efi ]` and `lsblk -o NAME,PTTYPE` report `UEFI` + `gpt` consistently across your VM templates.
- [ ] **Check ESP headroom and mount health**: Verify `/boot/efi` mounts cleanly as `vfat` with free space for bootloader and firmware updates.
- [ ] **Match cloud boot settings**: Align `BIOS` vs. `UEFI` and Secure Boot settings when moving custom images between on-prem hypervisors and cloud providers.
- [ ] **Keep the fallback loader intact**: Confirm `/boot/efi/EFI/BOOT/BOOTX64.EFI` exists so disk clones and NVRAM resets still boot automatically.

### References

{% linkpreview "https://uefi.org/specs/UEFI/2.10/02_Overview.html" %}

{% linkpreview "https://docs.kernel.org/admin-guide/efi-stub.html" %}

{% linkpreview "https://www.gnu.org/software/grub/manual/grub/html_node/Images.html" %}
