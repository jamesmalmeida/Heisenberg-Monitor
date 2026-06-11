# SLURM Cluster Monitor

**Version:** 1.8.0  
**Cluster:** Heisenberg — Ilum School of Sciences / CNPEM  
**Head node:** work0  
**Compute nodes:** work0–work8 (GPU nodes: work1, work4, work5, work6, work8)

Monitors all compute nodes for policy violations and enforces them automatically after a configurable number of consecutive detections.

---

## What it detects

### 1. Queue bypass
Users running compute processes on a node without a SLURM allocation. The script distinguishes:
- **Login session only** — only standard SSH session processes (`sshd`, `bash`, `systemd` user services, `pipewire`, editors, etc.). Printed to stdout only, no email.
- **Possible queue bypass** — non-session processes using ≥25% of a CPU core detected (e.g. `python`, `node`, VS Code server). Admin is emailed with the process list and flag count.

### 2. GPU idle
A job submitted to the `gpu` partition is running on a GPU node but has no processes registered in `nvidia-smi`. Admin is emailed. Only jobs in the `gpu` partition are checked — CPU-partition jobs running on mixed nodes (e.g. work1) are not flagged.

---

## Enforcement threshold

Both violations are tracked across consecutive runs using state files in `/root/monitoring/state/`.

```
KILL_THRESHOLD=3   # change to 2 to tighten enforcement
```

| Flag count | Without `--kill` | With `--kill` |
|---|---|---|
| 1 or 2 of 3 | Admin warning email `[1/3]`, `[2/3]` | Same |
| 3 of 3 | Admin warning email `[3/3]` | Processes killed / job cancelled; user notified (PT-BR) + Cc admin |

State files are reset when the violation clears (user gets an allocation, processes stop, GPU is used). Stale GPU idle files for finished jobs are purged at the start of each run.

---

## Email flow

All email is delivered via `/usr/sbin/sendmail`, which is a symlink to `graph_mailer.py`. That Perl script sends through the **Microsoft Graph API** using OAuth2 client credentials configured in `graph_mailer.conf` (see `graph_mailer.conf.example`). There is no local MTA involved.

User email addresses are resolved from LDAP (`ldapsearch -x -b "dc=work0"`). If a user has no `mail` attribute, the notification falls back to the admin address so it is never silently lost.

`graph_mailer.py` was patched (v1.8) to honour the `Cc:` header via the `ccRecipients` field in the Graph API payload. All user notifications include `Cc: james.almeida@ilum.cnpem.br`.

| Event | Recipients |
|---|---|
| Admin summary (end of run) | To: admin |
| Queue bypass — threshold reached + `--kill` | To: user, Cc: admin |
| GPU idle — threshold reached + `--kill` | To: user, Cc: admin |
| User email unresolvable in LDAP | To: admin only |

User notification emails are written in Brazilian Portuguese.

A delivery log is written to `/root/monitoring/notify.log` — each line records the recipient, subject, and `sendmail` exit code.

---

## Dependencies

| Tool | Purpose |
|---|---|
| `pdsh` | Parallel remote `ps` and `nvidia-smi` on compute nodes |
| `sinfo` | Enumerate all nodes and GPU-partition nodes |
| `squeue` | List running jobs per node with partition |
| `scontrol` | Get allocated CPUs per job |
| `scancel` | Cancel GPU-idle jobs (enforcement mode) |
| `nvidia-smi` | Detect GPU processes on GPU nodes |
| `ldapsearch` | Resolve user email from LDAP (`dc=work0`) |
| `sendmail` | Symlink to `graph_mailer.py` — sends via MS Graph API |

---

## Usage

```bash
# Report only — tracks state, sends admin warnings, never kills
/root/monitoring/monitor.sh

# Enforce — kills at threshold, emails user + admin
/root/monitoring/monitor.sh --kill
# or
/root/monitoring/monitor.sh -k
```

### Cron (currently active)

```
*/10 * * * * /root/monitoring/monitor.sh --kill >/dev/null 2>&1
```

---

## Configuration

All tunables are at the top of `monitor.sh`.

### `RECIPIENT`
Admin email for summary reports and Cc on user notifications.

### `KILL_THRESHOLD`
Number of consecutive detections before enforcement is triggered. Default `3` (~30 min). Set to `2` for ~20 min.

### `nocheck`
System and service accounts silently ignored. Numeric UIDs can be included (e.g. `167` for the Ceph service account, which is not resolvable in LDAP or `/etc/passwd`).

### `session_procs`
Process names excluded from bypass detection. These are processes automatically spawned on SSH login by the Linux session manager and are not evidence of compute activity. Includes:
- Shell/session: `bash`, `sh`, `sshd`, `ssh`, `systemd`, `(sd-pam)`, `dbus-daemon`
- Desktop services: `pipewire`, `pipewire-pulse`, `wireplumber`, `xdg-document-portal`, `xdg-permission-store`, `snapd-desktop-integration`
- Text editors: `vim`, `nvim`, `nano`, `emacs`, `micro`, `hx`, `joe`, `kate`, `gedit`, `vi`, `pico`, `ne`
- Monitoring tools: `top`, `htop`, `btop`, `atop`, `iotop`, `glances`, `nmon`, `watch`
- Build tools: `make`, `gmake`, `cmake`, `ninja`, `meson`, `gcc`, `g++`, `cc`, `c++`, `gfortran`, `icc`, `icx`, `ifort`, `ifx`, `ld`, `as`, `ar`
- Package managers: `pip`, `pip3`, `conda`

**Note:** `code` (VS Code remote server) is intentionally **not** in this list — VS Code without a SLURM allocation is flagged as queue bypass.

Only processes using **≥25% of a CPU core** are counted. Low-CPU processes (e.g. idle terminals, background daemons) are not reported.

---

## How it works

For each compute node the script issues minimal remote calls:

1. `pdsh ps ax -o uname:32=,pcpu=` — per-user CPU% totals (aggregated in awk)
2. `pdsh ps ax -o uname:32=,pid=,pcpu=,comm=` — per-process detail (user, PID, CPU%, command)
3. `pdsh nvidia-smi` — GPU process table (GPU nodes only)
4. `squeue -w <node>` — running SLURM jobs with partition

All four results are cached and reused within the node iteration.

**Phase 1 — queue bypass detection (process-centric):**
Iterates over all users with processes. Skips `nocheck` accounts. For users without a SLURM allocation, builds a list of non-session processes using ≥25% CPU. If any such processes exist, increments the state counter and warns/kills based on threshold.

**Phase 2 — GPU idle detection (job-centric):**
Iterates over all running jobs on the node. For jobs in the `gpu` partition on a GPU node, checks whether any of the user's PIDs appear in `nvidia-smi` output. If none do, increments the state counter and warns/cancels based on threshold.

---

## Related scripts

| File | Purpose |
|---|---|
| `/root/monitoring/monitor.sh` | Main monitoring and enforcement script |
| `/root/monitoring/state/` | Per-violation state files (bypass_USER_NODE, gpuidle_JOBID) |
| `/root/monitoring/notify.log` | Delivery log for user notification emails |
| `/root/ldap-password-reset/graph_mailer.py` | Sendmail replacement — delivers via MS Graph API; patched to support Cc: |
| `/root/HPC-Utils/Monitoring-System/nodes-health.py` | Separate script: checks mount points, GPU driver health, SLURM node status |
| `/usr/local/bin/kill-vscode-server.sh` | Legacy one-liner (kept on disk, removed from crontab — superseded by monitor.sh) |

---

## Changelog

### v1.8.0 — 2026-06-11
- Fixed `graph_mailer.py` to honour `Cc:` header via `ccRecipients` in Graph API payload — admin now receives copy of all user notifications
- Fixed `get_user_email` LDAP base DN (`-b "dc=work0"`) — previously all user email lookups returned empty, causing silent notification drops
- Added `notify_user` fallback: if LDAP returns no email, notification is sent directly to admin instead of being silently dropped
- Added `/root/monitoring/notify.log` for delivery auditing
- Deleted 38 malformed LDAP entries (`uid=name@ilum.cnpem.br`) — ghost duplicates of 2025 cohort accounts
- Added `mail` attribute to ~158 `NameNumber` users missing it in LDAP

### v1.7.0 — 2026-06-11
- Added consecutive-violation threshold enforcement (`KILL_THRESHOLD=3`)
- State directory `/root/monitoring/state/` tracks per-(user,node) and per-job flag counts across runs
- Violations flagged `[1/3]`, `[2/3]`, `[3/3]` in admin emails for visibility
- Killing/cancellation only triggers at threshold — eliminates false positives from transient processes
- Stale GPU idle state files auto-purged for jobs no longer in the queue

### v1.6.0 — 2026-06-11
- Added 25% CPU core threshold — processes below this are ignored (eliminates false positives from `top`, `htop`, `watch`, idle terminals)
- Added monitoring tools to `session_procs`: `top`, `htop`, `btop`, `atop`, `iotop`, `glances`, `nmon`, `watch`
- Added build tools to `session_procs`: `make`, `gmake`, `cmake`, `ninja`, `meson`, `gcc`, `g++`, `cc`, `c++`, `gfortran`, `icc`, `icx`, `ifort`, `ifx`, `ld`, `as`, `ar`
- Added package managers to `session_procs`: `pip`, `pip3`, `conda`

### v1.5.0 — 2026-06-11
- Added `--kill` / `-k` flag to toggle enforcement mode
- Kill mode: kills unauthorized processes (`pkill -u`), cancels GPU-idle jobs (`scancel`), emails affected users in Brazilian Portuguese with admin Cc
- Script added to crontab: `*/10 * * * *`; `kill-vscode-server.sh` removed from crontab

### v1.4.0 — 2026-06-11
- Added `session_procs` filter list — SSH login session processes excluded from bypass detection
- Users with only session processes logged as `login session only`, no email sent
- Added `ssh` to `session_procs` (outbound SSH connections from admin were being flagged)
- Fixed GPU idle false positive: only `gpu`-partition jobs on GPU nodes are checked (mixed nodes like work1 run both CPU and GPU partition jobs)
- Process list included in admin warning emails (indented under each warning)

### v1.3.0 — 2026-06-11
- Admin summary email switched to HTML with `<ul>/<li>` structure and CRLF line endings via `printf '\r\n'` — fixes all-in-one-block rendering
- Replaced Unicode em dashes (`—`) with ASCII ` - ` — fixes encoding display issues
- `nocheck` list expanded: added `167` (Ceph service account UID), `sshd` processes

### v1.2.0 — 2026-06-11
- Added email notifications to admin on violation detection (HTML email via `sendmail -t`)
- Added `get_user_email` via `ldapsearch` and `notify_user` function

### v1.1.0 — 2026-06-11
- Merged `cpu-usage.sh` (job-centric, head node) and `node-monitoring.bash` (process-centric, per-node) into single node-centric script
- Minimised pdsh calls: 2 per node (ps_summary + ps_detail) + 1 nvidia-smi for GPU nodes
- Fixed username truncation: `uname:32=` prevents 8-char `+` suffix in `ps` output
- Added GPU idle detection: Phase 2 checks `nvidia-smi` PIDs against user's running processes

### v1.0.0 — 2026-06-11
- Initial monitoring system: queue bypass detection (`cpu-usage.sh` + `node-monitoring.bash`)
- Per-node process enumeration via `pdsh`
- SLURM allocation cross-reference via `squeue` / `scontrol`
