---
title: "Designing systemd service units and operating journald logs"
description: "Why systemd replaces nohup on servers, After vs. Wants dependencies, a backend .service template, and journald retention limits."
date: 2024-02-19 12:00:00 +0900
tags: [linux, configuration, logging, backend]
alt_url: /posts/linux-systemd-unit-lifecycle-journald-logging/
mermaid: true
---

> Launching a backend service with `nohup java -jar app.jar &` leaves you without crash restarts, boot recovery, consistent file descriptor limits, or log rotation. This guide covers `systemd` `.service` unit structure (`After=` vs. `Wants=`, `Restart=`, `TimeoutStopSec=`, `LimitNOFILE=`), validation commands, and `journald` retention limits.

> Based on Linux Kernel 6.x and `systemd` v252+ (Debian 12 Bookworm / Ubuntu 24.04 LTS).
{: .prompt-info }

## 1. Why `systemd` beats `nohup` on servers

Running `nohup java -jar app.jar > app.log 2>&1 &` is fine for a five-minute benchmark, but it breaks down fast on a real server. If the JVM hits an OOM or uncaught exception at 3 a.m., nothing restarts it. When the host reboots after a kernel patch, the service stays dark until someone SSHes in. Worse, environment variables and `ulimit -n` silently inherit whatever shell started the process, and `app.log` grows unbounded until it fills the root filesystem.

As PID 1 on modern Linux distributions—as traced in [Linux kernel architecture, syscalls, and the boot flow](/en/posts/linux-architecture-syscall-and-boot-flow/)—`systemd` replaces fragile shell scripts with declarative supervision. Every service runs inside its own dedicated cgroup slice, which means `systemd` tracks the entire process tree (including forked workers) reliably without brittle PID files, enforces consistent memory and file descriptor caps, restarts crashed processes automatically, and streams `stdout`/`stderr` straight into `systemd-journald` with structured metadata.

## 2. Unit anatomy: `[Unit]`, `[Service]`, `[Install]` and dependencies

Always place your custom service definitions in **`/etc/systemd/system/<name>.service`**. Never edit vendor files under `/usr/lib/systemd/system/`, because routine `apt` or `dnf` package upgrades overwrite that directory silently.

A `.service` unit splits cleanly into three sections: `[Unit]` describes metadata and startup dependencies, `[Service]` defines how to launch, supervise, harden, and stop the process, and `[Install]` controls which target enables the service at boot. The single most common mistake in `[Unit]` is treating ordering directives (`After=`) as if they also pulled in dependencies (`Wants=` or `Requires=`):

```mermaid
flowchart TD
    A["[Unit] ordering & dependencies"] -->|"After= & Wants=network-online.target"| B["[Service] process & restart policy"]
    B -->|"ExecStart inside cgroup slice"| C["Active (running)"]
    C -->|"Crash (Restart=on-failure)"| B
    C -->|"systemctl stop (SIGTERM -> TimeoutStopSec)"| D["Clean stop or SIGKILL"]
    E["[Install] WantedBy=multi-user.target"] -.->|"Symlink created on enable"| A
```

| Directive | Category | Behavior | Watch out |
| :--- | :--- | :--- | :--- |
| **`After=` / `Before=`** | Start **ordering** | Waits for target unit to start first | Alone, doesn't pull in or start the target unit |
| **`Wants=`** | Soft **dependency** | Starts target unit alongside; continues if target fails | Default choice for most app services |
| **`Requires=`** | Hard **dependency** | Fails this unit if the target unit fails | Use sparingly (e.g., co-located mandatory DB) |
| **`Restart=on-failure`** | Restart policy | Restarts on non-zero exit or uncaught signal | Recommended for web apps and workers |
| **`Restart=always`** | Restart policy | Restarts even on clean `exit 0` | Reserve for always-on daemons |

Writing `After=network-online.target` without pairing it with `Wants=network-online.target` is a classic boot bug. If nothing else on the host pulls `network-online.target` into the boot transaction, `After=` becomes a no-op, your backend starts before DHCP or cloud metadata finishes initializing, and its initial DB connection fails immediately. Also note that `Restart=on-failure` pairs with `StartLimitIntervalSec=` and `StartLimitBurst=` (defaulting to 5 restarts within 10 seconds) so a broken config doesn't spin in an infinite crash loop burning CPU.

## 3. Production `.service` template for backend apps

Below is a practical baseline template for a JVM, Go, Node.js, or Python API service running on a Linux VM:

```ini
# /etc/systemd/system/order-api.service
[Unit]
Description=Order API Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=appuser
Group=appuser
WorkingDirectory=/srv/order-api
EnvironmentFile=-/etc/order-api/env

ExecStart=/usr/bin/java -Xms512m -Xmx512m -jar /srv/order-api/app.jar

Restart=on-failure
RestartSec=5s

# Graceful shutdown: send SIGTERM, wait 35s before SIGKILL
KillSignal=SIGTERM
TimeoutStopSec=35s

# Set FD limit directly (systemd services bypass PAM limits.conf)
LimitNOFILE=65536

# Least-privilege hardening
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/log/order-api /tmp

[Install]
WantedBy=multi-user.target
```

Four settings in this template prevent the majority of real-world `systemd` surprises:

- **`EnvironmentFile=-/etc/order-api/env`**: The leading dash (`-`) tells `systemd` not to fail startup if the optional env file is absent, while keeping secrets (`chmod 600`) outside the world-readable unit file.
- **`KillSignal=SIGTERM` and `TimeoutStopSec=35s`**: `systemd` defaults to `90s`, which can delay rolling restarts unnecessarily, whereas setting it shorter than your app's drain window triggers `SIGKILL (137)`. Align `TimeoutStopSec=` 5–10 seconds above your application shutdown timeout, following the signal rules in [Linux signals (SIGTERM, SIGKILL) and PID 1 graceful shutdown](/en/posts/linux-signals-sigterm-sigkill-pid1-shutdown/).
- **`LimitNOFILE=65536`**: Services started by `systemd` do **not** run through PAM login sessions, so edits to `/etc/security/limits.conf` are completely ignored. Always declare file descriptor caps right inside the unit—see [Linux file descriptors, pipes, redirection, and ulimit tuning](/en/posts/linux-file-descriptors-pipes-and-ulimit-tuning/) for how to verify the live cap in `/proc/<PID>/limits`.
- **`NoNewPrivileges=true` and `ProtectSystem=strict`**: Mounting the filesystem read-only except for explicit `ReadWritePaths=` limits blast radius dramatically if an application vulnerability is ever exploited.

## 4. Validation workflow and choosing `Type=`

Before restarting a production unit, validate syntax and dependency wiring, reload the manager state, and confirm the service enters `active (running)` cleanly:

```bash
# 1. Catch syntax, path, and option errors before starting
sudo systemd-analyze verify /etc/systemd/system/order-api.service

# 2. Reload unit definitions into systemd
sudo systemctl daemon-reload

# 3. Enable on boot and start immediately
sudo systemctl enable --now order-api.service

# 4. Inspect status, PID, cgroup tree, and recent log lines
sudo systemctl status order-api.service
```

Picking the right `Type=` controls when `systemd` considers a service started and unblocks dependent units:

| `Type=` | Considered ready when | Best fit | When not to use |
| :--- | :--- | :--- | :--- |
| **`simple`** (default) | `ExecStart` process spawns | Foreground JVM, Go, Node.js, Python apps | Legacy daemons that double-fork themselves |
| **`notify`** | App calls `sd_notify("READY=1")` | Core daemons needing strict readiness signaling | Apps without `sd_notify` support (hangs until timeout) |
| **`oneshot`** | Process exits `0` | Setup scripts, `systemd.timer` batch jobs | Long-running HTTP servers |
| **`forking`** | Parent exits leaving child daemon | Legacy `PIDFile=` daemons | Modern foreground apps |

Notice a subtle edge case with `Type=simple`: `systemd` marks the unit active as soon as `fork()` succeeds, even if the binary path is missing or fails 100 ms later. On `systemd` v240+, `Type=exec` waits until `execve()` itself succeeds, catching bad binary paths or permission errors right inside `systemctl start`.

## 5. Querying `journald` and capping log disk usage

Because `systemd` captures `stdout` and `stderr` automatically, applications can log plain structured lines to standard output without managing local logrotate scripts. `journalctl` then lets you slice logs by unit, time window, priority level, or boot session:

```bash
# 1. Follow live logs for one service
journalctl -u order-api.service -f

# 2. Filter warnings and errors from the past hour
journalctl -u order-api.service --since "1 hour ago" -p warning

# 3. Inspect errors from the previous boot (-1) after a crash
journalctl -b -1 -p err

# 4. Check current journal disk footprint and trim to 500 MB
journalctl --disk-usage
sudo journalctl --vacuum-size=500M
```

Left unchecked on chatty servers, persistent journals under `/var/log/journal/` can silently consume up to 10% of the filesystem (capped at 4 GB by default). Always set explicit retention bounds in a drop-in file under `/etc/systemd/journald.conf.d/` and restart `systemd-journald`:

```ini
# /etc/systemd/journald.conf.d/limits.conf
[Journal]
Storage=persistent
SystemMaxUse=1G
MaxRetentionSec=14day
```

Setting `Storage=persistent` also ensures logs survive a sudden power loss or kernel panic so `journalctl -b -1` actually has data to show you when the machine comes back up.

One operational detail teams often overlook is `RateLimitIntervalSec=` and `RateLimitBurst=` in `journald.conf` (defaulting to 10,000 messages per 30 seconds per service). During an exception storm, `journald` intentionally drops excess log lines from a noisy unit and records `Suppressed N messages` so one crashing service cannot starve disk I/O for the rest of the host. Rather than disabling rate limiting globally, fix tight retry loops in application code or override `LogRateLimitBurst=` on the specific `.service` unit when structured JSON logging genuinely needs higher throughput.

Similarly, avoid leaving `StandardOutput=append:/var/log/app.log` in unit files unless an external log agent strictly requires flat files—routing through `journald` gives you automatic boot correlation, priority filtering (`-p err`), and atomic disk caps without maintaining separate `logrotate` `copytruncate` jobs that risk dropping lines mid-rotation.

## 6. Production pitfalls and checklist

> **Never edit vendor unit files in `/usr/lib/systemd/system/` directly.** Package updates overwrite them silently. Use `sudo systemctl edit <unit>` to create a drop-in override in `/etc/systemd/system/<unit>.service.d/override.conf` instead, and verify the merged result with `systemctl cat <unit>`.
{: .prompt-warning }

- [ ] **Run `daemon-reload` after edits**: Reload unit metadata and confirm the final merged config with `systemctl cat <unit>`.
- [ ] **Drop root**: Set explicit `User=`, `Group=`, and `ProtectSystem=strict` on every application unit.
- [ ] **Declare `LimitNOFILE=` and `TimeoutStopSec=`**: Don't rely on PAM `limits.conf` or default timeouts that clash with your app's drain window.
- [ ] **Cap `journald` storage**: Set `Storage=persistent`, `SystemMaxUse=`, and `MaxRetentionSec=` under `/etc/systemd/journald.conf.d/`.

### References

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html" %}

{% linkpreview "https://www.freedesktop.org/software/systemd/man/latest/journalctl.html" %}
