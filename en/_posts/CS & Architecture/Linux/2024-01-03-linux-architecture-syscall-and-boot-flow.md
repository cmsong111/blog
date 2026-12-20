---
title: "Linux user space, kernel space, system calls, and boot flow"
description: "How Linux separates user and kernel space, routes glibc calls through syscalls, boots to systemd PID 1, and what strace shows."
date: 2024-01-03 12:00:00 +0900
tags: [linux, architecture, backend, troubleshooting]
alt_url: /posts/linux-architecture-syscall-and-boot-flow/
mermaid: true
---

> Every time your application reads a file or opens a socket, it delegates the work to the Linux kernel through a C standard library wrapper and a system call. This post covers the user/kernel privilege boundary, the boot sequence from UEFI to `systemd` PID 1, and how to inspect both with `strace` and `systemd-analyze`.

> Based on Linux Kernel 6.x (`x86-64`, `systemd`-based Debian 12 / Ubuntu 24.04 LTS) and GNU C Library (`glibc`) behavior.
{: .prompt-info }

## 1. Why applications can't talk directly to hardware

When a backend service pins CPU with unusually high `sys` (system) time, or fails file and socket calls with `EACCES`, `ENOENT`, or `EMFILE` despite clean application code, the cause sits below the language runtime. Even inside a JVM or a Docker container, your service is still an ordinary Linux user-space process.

Linux isolates hardware access through **privilege separation**. On x86-64 CPUs, hardware enforces privilege levels known as protection rings, and Linux uses two of them:

- **User space (Ring 3)**: Runs applications (JVM, Node.js, NGINX, `bash`) and shared libraries. Executing privileged instructions—modifying page tables, disabling interrupts, or touching I/O ports—triggers a hardware General Protection Fault and terminates the process.
- **Kernel space (Ring 0)**: Runs the Linux kernel and device drivers. It holds exclusive control over physical memory mapping, CPU scheduling, storage and network hardware, and process isolation.

Without this boundary, a single bug or stray pointer in one web service could overwrite another process's memory or corrupt disk metadata. With it, each process stays inside its own virtual address space and must ask the kernel for any operation that touches hardware or shared state.

| Aspect | User space | Kernel space |
| :--- | :--- | :--- |
| **x86-64 privilege ring** | Ring 3 (unprivileged) | Ring 0 (privileged) |
| **What runs here** | Applications, shells, `glibc`/`musl` | Linux kernel, VFS, network stack, drivers |
| **Memory visibility** | Own virtual address space only | Full physical memory and kernel structures |
| **Crash blast radius** | Single process terminates (`SIGSEGV`, etc.) | Kernel panic or full host instability |
| **Hardware access** | Indirect, via system calls | Direct, through device drivers |

## 2. Standard libraries and the system call path

A **system call (`syscall`)** is the formal boundary between user space and the kernel. Application code rarely loads syscall numbers into CPU registers directly; instead, it calls wrapper functions in **`glibc` or `musl`**.

```mermaid
flowchart TD
    A["Application (JVM / NGINX / CLI)"] -->|"Standard library call"| B["C library (glibc / musl)"]
    B -->|"syscall instruction (Ring 3 to Ring 0)"| C["Kernel syscall table"]
    C -->|"VFS, network, scheduler"| D["Device drivers and hardware"]
    D -->|"Return value and errno (Ring 0 to Ring 3)"| A
```

1. **Wrapper call**: Your application or runtime calls a library wrapper such as `openat()`, `read()`, `write()`, or `clone()`.
2. **Register setup and trap**: `glibc` places the syscall number and arguments into the x86-64 ABI registers (`rax`, `rdi`, `rsi`, `rdx`) and executes the `syscall` instruction, switching the CPU from Ring 3 to Ring 0.
3. **Validation and execution**: The kernel dispatches the handler, checks the caller's `UID`/`GID` permissions and pointers, and performs the operation via VFS, the network stack, or a driver.
4. **Return and `errno`**: On failure, the kernel returns a negative error code. `glibc` translates that into `-1` and sets the thread-local `errno` variable (`ENOENT`, `EACCES`, `EAGAIN`).

On Debian 12 (Linux Kernel 6.12, `glibc 2.36`), calling `os.open()` on a missing path returns `errno=2 (ENOENT): No such file or directory`. Higher-level exceptions such as `java.io.FileNotFoundException` are thin wrappers around that kernel return value.

Crossing the user/kernel boundary costs CPU cycles for register saves and security mitigations such as KPTI. That's why buffered I/O (`stdio` or application buffers) batches small writes into fewer syscalls. For hot read-only calls like `clock_gettime()`, Linux maps a kernel-provided **vDSO (virtual Dynamic Shared Object)** into user space so processes can read the clock without a mode switch.

## 3. Boot flow from power-on to PID 1 services

The same kernel-to-user-space handoff defines how a Linux host boots into a running server.

```mermaid
flowchart TD
    A["Firmware (UEFI / BIOS)"] -->|"Load bootloader"| B["Bootloader (GRUB2)"]
    B -->|"Load kernel + initramfs"| C["Linux kernel initialization"]
    C -->|"Mount rootfs and hand off"| D["Init process (systemd, PID 1)"]
    D -->|"Start targets and units in parallel"| E["User services (sshd / dockerd / apps)"]
```

- **Firmware (`UEFI` / `BIOS`)**: Initializes hardware (POST) and loads the bootloader binary from the EFI System Partition (`/boot/efi`). For the full hardware and firmware sequence—Reset Vector, MBR vs. GPT, Secure Boot, and `ExitBootServices()`—see [How a computer boots from BIOS and UEFI to the OS kernel](/en/posts/computer-boot-process-bios-uefi-mbr-gpt/).
- **Bootloader (`GRUB2`)**: Loads the compressed kernel (`vmlinuz-*`) and initial RAM filesystem (`initramfs` / `initrd.img-*`) into memory with kernel parameters (`root=UUID=...`, `ro`).
- **Kernel initialization and `initramfs`**: The kernel initializes scheduling, memory management, and core drivers. If the real root filesystem (`/`) lives on LVM, RAID, LUKS encryption, or NVMe, the kernel uses **`initramfs`** as a temporary in-memory root to load storage drivers, mount the real `/`, and execute `switch_root`.
- **PID 1 (`systemd`)**: Once `/` is mounted, the kernel launches `/sbin/init` (a symlink to `systemd` on modern distributions) as **PID 1**. `systemd` then starts mounts, networking, `sshd`, and `dockerd` according to unit dependencies.

Containers skip steps 1 through 3 because they share the host kernel. Inside an isolated PID namespace, the container's `ENTRYPOINT` becomes PID 1 directly—which is why signal handling on PID 1 matters so much in Docker. See [Handling PID 1 and graceful shutdown in Docker containers](/en/posts/docker-pid1-graceful-shutdown-tini/) for container-specific setup.

## 4. Inspecting syscalls and boot time with `strace` and `systemd-analyze`

When application logs don't explain why a file open or connection failed, `strace` prints every syscall, argument, return value, and `errno` using `ptrace()`.

```bash
# 1. Check kernel and glibc versions
uname -srm
ldd --version | head -n 2

# 2. Summarize syscall counts and time for a command
strace -c ls /tmp

# 3. Trace file-related syscalls to catch ENOENT or EACCES
strace -e trace=file cat /nonexistent-path-for-test
```

```text
openat(AT_FDCWD, "/nonexistent-path-for-test", O_RDONLY) = -1 ENOENT (No such file or directory)
```

To diagnose slow reboots on a `systemd`-booted VM or bare-metal host, split kernel time from user-space unit startup with `systemd-analyze`:

```bash
# 1. Total kernel vs. user-space boot time
systemd-analyze

# 2. Top 10 slowest service units during boot
systemd-analyze blame | head -n 10

# 3. Critical dependency chain delaying boot completion
systemd-analyze critical-chain
```

> Inside containers or minimal sandboxes where PID 1 isn't `systemd`, `systemd-analyze` fails to connect to D-Bus. Run it on a `systemd`-booted VM or bare-metal host.
{: .prompt-info }

## 5. Choosing kernel tracing tools and when not to use `strace`

`strace` stops the target process twice per syscall (entry and exit) via `ptrace()`, adding two context switches on every call. Attaching `strace -f -p <PID>` to a busy production database or JVM serving tens of thousands of I/O operations per second can multiply latency and trigger health-check failures.

| Scenario | Recommended tool | Overhead | Best use |
| :--- | :--- | :--- | :--- |
| **CLI or staging troubleshooting** | `strace` | High (`ptrace` stops) | Catching missing config paths (`ENOENT`) or permission errors (`EACCES`) |
| **Production syscall/CPU profiling** | `perf stat` / `perf trace` | Low (kernel counters) | Measuring syscall rates and kernel bottlenecks on live services |
| **Targeted production tracing** | `bpftrace` / eBPF | Very low (in-kernel filter) | Capturing only slow or failing syscalls under heavy traffic |
| **Boot and startup delays** | `systemd-analyze`, `journalctl -b` | None (log inspection) | Pinpointing slow units and boot-time errors |

Reserve `strace` for staging reproductions and short-lived CLI commands. On live JVMs, use `pidstat` and `perf stat` as covered in [JVM process isolation, thread switching, and Linux memory](/en/posts/process-thread-context-switching-and-virtual-memory/).

Another common blind spot is assuming high `sy` (kernel) CPU always means a kernel bug. In practice, elevated kernel CPU in backend services usually comes from user-space code making excessive fine-grained syscalls: unbuffered byte-by-byte file writes, tight polling loops without backoff, rapid short-lived TCP connections that constantly allocate and tear down sockets, or excessive `futex` lock contention across hundreds of threads. Profiling syscall rates with `perf stat` or `strace -c` in staging quickly reveals which single syscall accounts for the majority of kernel time so you can batch I/O, reuse connections, or shrink lock scope at the application layer.

## 6. Production pitfalls and checklist

> **Don't attach `strace -f -p <PID>` blindly to a high-traffic production service.** Pausing every worker thread on every syscall can stall liveness probes and cause cascading timeouts. Many container runtimes also drop `CAP_SYS_PTRACE` by default, so `strace` won't attach without extra capabilities.
{: .prompt-warning }

- [ ] **Split user vs. kernel CPU**: When CPU spikes, check `us` vs. `sy` in `top` or `vmstat` before tuning application code.
- [ ] **Check exact `errno` values**: Reproduce ambiguous failures in staging with `strace -e trace=file,network` to separate `ENOENT`, `EACCES`, and `ECONNREFUSED`.
- [ ] **Measure boot phases separately**: Use `systemd-analyze` to distinguish kernel/`initramfs` delays from slow user services.
- [ ] **Account for container PID 1**: Remember that containers skip host boot and make your entrypoint PID 1, so wire signal handling accordingly.

### References

{% linkpreview "https://man7.org/linux/man-pages/man2/syscall.2.html" %}

{% linkpreview "https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd-analyze.html" %}
